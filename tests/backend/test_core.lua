#!/usr/bin/env lua
-- Integration tests for core.lua against mock `ip`/`nft`/`uci` commands and
-- real modules/state/apply.sh in a /tmp work directory. Never touches live
-- nftables or network configuration.
local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")) or "."
local LIBDIR = os.getenv("DEVPORTAL_LIB_DIR") or error("DEVPORTAL_LIB_DIR not set")
local WORK = os.getenv("DEVPORTAL_WORK") or error("DEVPORTAL_WORK not set")
package.path = LIBDIR .. "/?.lua;" .. package.path

local T = dofile(HERE .. "/tests.lua")
local core = require "core"
local util = require "util"
local state_mod = require "state"
local jsonc = require "luci.jsonc"
local config_mod = require "config"

local MOCK = WORK .. "/mock"
local CONF = os.getenv("DEVPORTAL_CONFIG") or error("DEVPORTAL_CONFIG not set")
local STATE_PATH = os.getenv("DEVPORTAL_STATE") or error("DEVPORTAL_STATE not set")
local LEASES = os.getenv("DEVPORTAL_DHCP_LEASES") or error("DEVPORTAL_DHCP_LEASES not set")
local NFT_BACKUP = os.getenv("DEVPORTAL_NFT_FILE") or error("DEVPORTAL_NFT_FILE not set")
local STATE_DIR = STATE_PATH:match("^(.*)/[^/]+$")

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function fixture(name)
	local f = assert(io.open(HERE .. "/fixtures/" .. name, "rb"))
	local d = f:read("*a")
	f:close()
	return d
end

local function read_file(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local d = f:read("*a")
	f:close()
	return d
end

local function write_file(path, data)
	local f = assert(io.open(path, "wb"))
	f:write(data)
	f:close()
end

local function write_state_raw(data)
	os.execute("mkdir -p " .. shq(STATE_DIR))
	write_file(STATE_PATH, data)
end

local function stat_mode(path)
	local p = io.popen("stat -c '%a' " .. shq(path) .. " 2>/dev/null")
	local out = p:read("*a") or ""
	p:close()
	return util.trim(out)
end

local DEFAULT_CONFIG = [[
config devportal 'main'
	option enabled '1'
	option pool_start '10.10.10.2'
	option pool_end '10.10.10.239'
	option lan_iface 'br-lan'
	option uplink_iface 'eth0'

config system 'custom-ha'
	option ip '10.10.10.253'
	option name 'HomeAssistant-Custom'
]]

local function reset_all()
	os.execute("rm -rf " .. shq(WORK))
	os.execute("mkdir -p " .. shq(MOCK))
	write_file(MOCK .. "/addresses", fixture("addresses.txt"))
	write_file(MOCK .. "/neighbors", fixture("neighbors.txt"))
	write_file(MOCK .. "/uci_dhcp", fixture("uci_dhcp.txt"))
	write_file(LEASES, fixture("dhcp.leases"))
	write_file(CONF, DEFAULT_CONFIG)
end

local function mock_addr()
	return read_file(MOCK .. "/addresses") or ""
end
local function mock_table()
	return read_file(MOCK .. "/nft_table")
end
local function mock_order()
	return read_file(MOCK .. "/order.log") or ""
end
local function order_mark()
	return #mock_order()
end
local function order_since(mark)
	return mock_order():sub(mark + 1)
end
local function addr_has(sub)
	return mock_addr():find(sub, 1, true) ~= nil
end
local function order_index(s, needle)
	return s:find(needle, 1, true)
end
local function assert_order(s, needles, msg)
	local last = 0
	local ok = true
	for _, n in ipairs(needles) do
		local idx = s:find(n, last + 1, true)
		if not idx or idx <= last then
			ok = false
			break
		end
		last = idx
	end
	T.ok(ok, msg .. " [order: " .. s:gsub("\n", " | ") .. "]")
end

local function sorted_lines(s)
	local t = {}
	for line in tostring(s or ""):gmatch("[^\r\n]+") do
		t[#t + 1] = line
	end
	table.sort(t)
	return table.concat(t, "\n")
end

local function find_dev(snap, ip)
	for _, d in ipairs(snap.devices) do
		if d.ip == ip then
			return d
		end
	end
	return nil
end

local function find_sys(snap, ip)
	for _, s in ipairs(snap.system) do
		if s.ip == ip then
			return s
		end
	end
	return nil
end

local function toggle(ip, enabled, alias)
	return core.toggle(ip, enabled, alias)
end

local function snapshot()
	return core.snapshot()
end

-- ===========================================================================
T.eq(config_mod.DEFAULT_LABELS["10.10.10.251"], "go2rtc", "go2rtc default label")

T.section("snapshot: initial state / discovered devices / read-only system")
reset_all()
local snap, serr, scode = snapshot()
T.truthy(snap, "initial snapshot ok: " .. tostring(serr) .. " / " .. tostring(scode))
T.eq(scode, nil, "no error code")
T.eq(snap.ok, true, "snap.ok")
T.eq(snap.updated_at, "", "updated_at empty without state file")
T.eq(util.file_exists(STATE_PATH), false, "snapshot does not create state file")
T.eq(util.file_exists(STATE_DIR), false, "snapshot does not create state dir")

T.eq(#snap.devices, 12, "12 discovered devices (ghosts/expired/outside excluded)")
local d161 = find_dev(snap, "192.168.1.161")
T.truthy(d161, ".161 present")
T.eq(d161.alias, "", "unbound alias is empty string")
T.eq(d161.enabled, false, "unbound enabled false")
T.eq(d161.bound, false, "unbound bound false")
T.eq(d161.managed, false, "unbound managed false")
T.eq(d161.bindable, true, ".161 bindable")
T.eq(d161.online, true, ".161 online")
T.eq(d161.leased, true, ".161 leased")
T.ok(type(d161.expires_in) == "number" and d161.expires_in > 0, ".161 expires_in positive number")
T.eq(type(d161.name), "string", "name is string")
T.eq(type(d161.mac), "string", "mac is string")
T.eq(type(d161.neighbor), "string", "neighbor is string")

-- Every device has the required fields and types.
local required = { "ip", "name", "mac", "online", "leased", "neighbor", "expires_in", "alias", "enabled", "bindable" }
local fields_ok = true
for _, d in ipairs(snap.devices) do
	for _, k in ipairs(required) do
		if d[k] == nil then
			fields_ok = false
			io.write("missing field " .. k .. " on " .. tostring(d.ip) .. "\n")
		end
	end
	if type(d.expires_in) ~= "number" or type(d.alias) ~= "string" or type(d.enabled) ~= "boolean" then
		fields_ok = false
	end
end
T.ok(fields_ok, "all devices have required fields/types")

local selfdev = find_dev(snap, "192.168.1.252")
T.truthy(selfdev, ".252 self row present")
T.eq(selfdev.bindable, false, ".252 self row not bindable")
T.eq(selfdev.name, "iStoreOS", ".252 name from hostname")
T.eq(find_dev(snap, "192.168.1.107"), nil, "FAILED ghost .107 absent")
T.eq(find_dev(snap, "192.168.1.8"), nil, "INCOMPLETE ghost .8 absent")
T.eq(find_dev(snap, "192.168.1.250"), nil, "expired lease .250 absent")
T.eq(find_dev(snap, "192.168.1.61"), nil, "disabled static .61 absent")
T.eq(find_dev(snap, "192.168.1.60").name, "ipc-camera", ".60 static name")
T.eq(find_dev(snap, "192.168.1.62").leased, true, ".62 offline static present")
T.eq(find_dev(snap, "192.168.1.100").online, true, ".100 router neighbor online")

T.eq(#snap.system, 5, "5 read-only system addresses (.240,.251,.252,.253,.254)")
local s251 = find_sys(snap, "10.10.10.251")
local s252 = find_sys(snap, "10.10.10.252")
local s253 = find_sys(snap, "10.10.10.253")
local s254 = find_sys(snap, "10.10.10.254")
local s20 = find_sys(snap, "10.10.10.240")
T.truthy(s251 and s252 and s253 and s254 and s20, "system entries present")
T.eq(s251.name, "go2rtc", ".251 go2rtc default label")
T.eq(s252.name, "iStoreOS 管理口", ".252 label")
T.eq(s252.source, "interface:eth0", ".252 source interface")
T.eq(s252.read_only, true, ".252 read_only")
T.eq(s253.name, "HomeAssistant-Custom", ".253 config label override")
T.eq(s253.source, "neighbor", ".253 source neighbor")
T.eq(s254.name, "PVE", ".254 builtin label")
T.eq(s254.source, "neighbor", ".254 source neighbor")
T.eq(s20.source, "neighbor", ".20 arbitrary 10-neighbor read only")
for _, s in ipairs(snap.system) do
	T.eq(s.read_only, true, "system " .. s.ip .. " read_only")
	T.eq(s.bindable, false, "system " .. s.ip .. " not bindable")
	T.eq(type(s.name), "string", "system name string")
end

T.eq(snap.pool.start, "10.10.10.2", "pool.start")
T.eq(snap.pool["end"], "10.10.10.239", "pool.end")
T.eq(snap.pool.total, 238, "pool.total 238")
T.eq(snap.pool.used, 0, "pool.used 0")
T.eq(snap.pool.free, 238, "pool.free 238")
T.eq(snap.pool.next_free, "10.10.10.2", "pool.next_free .128")
T.eq(#snap.pool.used_aliases, 0, "pool.used_aliases empty")

T.eq(snap.config.enabled, true, "config.enabled true")
T.eq(snap.config.pool_start, "10.10.10.2", "config.pool_start")
T.eq(snap.config.pool_end, "10.10.10.239", "config.pool_end")
T.eq(snap.config.lan_iface, "br-lan", "config.lan_iface")
T.eq(snap.config.uplink_iface, "eth0", "config.uplink_iface")
T.eq(snap.config.lan_ip, "192.168.1.252", "detected lan_ip / SNAT target")
T.eq(snap.config.uplink_ip, "10.10.10.252", "detected uplink_ip")
T.eq(snap.config.snat_ip, "192.168.1.252", "snat_ip")
T.eq(snap.counts.bound, 0, "initial bound count 0")
T.eq(snap.counts.devices, 12, "counts.devices")

T.section("toggle: bind first device -> allocate .128, write state, apply nft then /32")
local mark = order_mark()
local res, err, code = toggle("192.168.1.161", true)
T.truthy(res, "bind .161 succeeds: " .. tostring(err) .. " / " .. tostring(code))
T.eq(res.ok, true, "result.ok")
T.eq(res.ip, "192.168.1.161", "result.ip")
T.eq(res.alias, "10.10.10.2", "allocated first pool alias")
T.eq(res.enabled, true, "result.enabled")
T.eq(res.bound, true, "result.bound")
T.eq(res.changed, true, "result.changed")
T.contains(res.message, "已绑定", "bind message")
T.contains(res.message, "10.10.10.2", "bind message alias")
T.contains(res.message, "192.168.1.161", "bind message ip")
T.truthy(res.snapshot, "result.snapshot present")
T.eq(res.snapshot.ok, true, "result.snapshot ok")
T.eq(res.pool.used, 1, "pool.used 1")
T.eq(res.pool.free, 237, "pool.free 237")
T.eq(res.pool.next_free, "10.10.10.3", "next_free .129")
T.eq(res.pool.used_aliases[1], "10.10.10.2", "used_aliases .128")
T.eq(#res.devices, #res.snapshot.devices, "top-level devices matches snapshot")
local rd = find_dev(res, "192.168.1.161")
T.eq(rd.alias, "10.10.10.2", "device row alias updated")
T.eq(rd.bound, true, "device row bound")
T.eq(rd.managed, true, "device row managed")

T.eq(stat_mode(STATE_PATH), "600", "state.json mode 0600")
T.eq(stat_mode(STATE_DIR), "700", "state dir mode 0700")
T.eq(util.file_exists(NFT_BACKUP), true, "last-applied nft backup exists")
T.eq(stat_mode(NFT_BACKUP), "600", "nft backup mode 0600")
local st1 = state_mod.load()
T.truthy(st1, "state loads after bind")
T.eq(st1.version, 1, "state version 1")
T.match(st1.updated_at, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$", "updated_at ISO8601")
T.eq(st1.updated_at, res.updated_at, "result updated_at matches state")
T.eq(st1.devices["192.168.1.161"].alias, "10.10.10.2", "state alias")
T.eq(st1.devices["192.168.1.161"].enabled, true, "state enabled")

local table1 = mock_table()
T.truthy(table1, "nft table applied")
T.contains(table1, "ip saddr 10.10.10.0/24 ip daddr 10.10.10.2 dnat ip to 192.168.1.161", "DNAT .128 -> .161 in live table")
T.contains(table1, 'oifname "br-lan" ip saddr 10.10.10.0/24 ip daddr { 192.168.1.161 } snat ip to 192.168.1.252', "SNAT only .161")
T.eq(table1, read_file(NFT_BACKUP), "nft backup equals applied table")
if addr_has("eth0 10.10.10.2/32 eth0:devportal") then T.ok(true, "/32 added") else T.ok(false, "/32 added") end
T.not_contains(mock_addr(), "10.10.10.3/32", "no unrelated /32")
local o1 = order_since(mark)
assert_order(o1, { "nft -c -f ", "nft -f ", "ip addr add 10.10.10.2/32" }, "order: check -> apply -> /32 add")
T.not_contains(o1, "fw4", "fw4 untouched")

T.section("toggle: bind second device -> .129; SNAT covers both targets")
mark = order_mark()
local res2, err2 = toggle("192.168.1.173", true)
T.truthy(res2, "bind .173 succeeds: " .. tostring(err2))
T.eq(res2.alias, "10.10.10.3", "second device gets .129")
T.eq(res2.pool.used, 2, "pool.used 2")
T.eq(res2.pool.next_free, "10.10.10.4", "next_free .130")
T.eq(res2.pool.used_aliases[1], "10.10.10.2", "used sorted 1")
T.eq(res2.pool.used_aliases[2], "10.10.10.3", "used sorted 2")
local table2 = mock_table()
T.contains(table2, "ip saddr 10.10.10.0/24 ip daddr 10.10.10.3 dnat ip to 192.168.1.173", "DNAT .129 -> .173")
T.contains(table2, "oifname \"br-lan\" ip saddr 10.10.10.0/24 ip daddr { 192.168.1.161, 192.168.1.173 } snat ip to 192.168.1.252", "SNAT target set covers both enabled")
T.contains(mock_addr(), "eth0 10.10.10.3/32 eth0:devportal", ".129 /32 added")
T.eq(find_dev(res2, "192.168.1.173").online, false, "state-only .173 present offline")
T.eq(find_dev(res2, "192.168.1.173").bindable, true, "state-only .173 bindable")
local o2 = order_since(mark)
assert_order(o2, { "nft -c -f ", "nft -f ", "ip addr add 10.10.10.3/32" }, "second bind order")
T.not_contains(o2, "ip addr del", "second bind does not delete")

T.section("toggle: disable .161 keeps alias and removes its /32 before rules")
mark = order_mark()
local res3, err3 = toggle("192.168.1.161", false)
T.truthy(res3, "disable .161 succeeds: " .. tostring(err3))
T.eq(res3.alias, "10.10.10.2", "disabled result keeps alias")
T.eq(res3.enabled, false, "disabled result enabled false")
T.eq(res3.bound, false, "disabled result bound false")
T.eq(res3.changed, true, "disable changed")
T.contains(res3.message, "已解除绑定", "disable message")
T.eq(res3.pool.used, 2, "retained alias still occupies pool")
T.eq(res3.pool.free, 236, "free 236")
T.eq(res3.pool.next_free, "10.10.10.4", "next_free still .130 (retained .128 not reusable)")
local d161b = find_dev(res3, "192.168.1.161")
T.eq(d161b.alias, "10.10.10.2", "device row retains alias")
T.eq(d161b.enabled, false, "device row disabled")
T.eq(d161b.bound, false, "device row not bound")
T.eq(d161b.managed, true, "device row managed (alias retained)")
local st_dis = state_mod.load()
T.eq(st_dis.devices["192.168.1.161"].alias, "10.10.10.2", "state retains alias")
T.eq(st_dis.devices["192.168.1.161"].enabled, false, "state disabled")
T.not_contains(mock_addr(), "eth0 10.10.10.2/32", ".128 /32 removed")
T.contains(mock_addr(), "eth0 10.10.10.3/32", ".129 /32 kept")
local table_dis = mock_table()
T.not_contains(table_dis, "10.10.10.2", "disabled DNAT removed")
T.not_contains(table_dis, "192.168.1.161", "disabled target absent")
T.contains(table_dis, "ip saddr 10.10.10.0/24 ip daddr 10.10.10.3 dnat ip to 192.168.1.173", "remaining DNAT kept")
T.contains(table_dis, "ip daddr { 192.168.1.173 } snat", "SNAT only remaining target")
local o3 = order_since(mark)
assert_order(o3, { "nft -c -f ", "ip addr del 10.10.10.2/32", "nft -f " }, "disable order: check -> /32 del -> rules")
T.not_contains(o3, "ip addr add", "disable does not add /32")

T.section("toggle: re-enable .161 reuses retained .128 (no new allocation)")
mark = order_mark()
local res4, err4 = toggle("192.168.1.161", true)
T.truthy(res4, "re-enable .161 succeeds: " .. tostring(err4))
T.eq(res4.alias, "10.10.10.2", "reuses retained alias")
T.eq(res4.changed, true, "re-enable changed")
T.contains(res4.message, "已启用", "re-enable message")
T.eq(res4.pool.used, 2, "used remains 2")
T.eq(res4.pool.next_free, "10.10.10.4", "next_free remains .130")
T.contains(mock_addr(), "eth0 10.10.10.2/32 eth0:devportal", ".128 /32 re-added")
T.contains(mock_table(), "ip saddr 10.10.10.0/24 ip daddr 10.10.10.2 dnat ip to 192.168.1.161", ".128 DNAT restored")
T.contains(mock_table(), "ip daddr { 192.168.1.161, 192.168.1.173 } snat ip to 192.168.1.252", "SNAT covers both again")
local o4 = order_since(mark)
assert_order(o4, { "nft -c -f ", "nft -f ", "ip addr add 10.10.10.2/32" }, "re-enable order: rules before /32")

T.section("toggle: explicit alias selection / rebind")
reset_all()
local q1, q1e = toggle("192.168.1.161", true, "10.10.10.4")
T.truthy(q1, "bind with requested alias .130: " .. tostring(q1e))
T.eq(q1.alias, "10.10.10.4", "requested alias used")
T.eq(q1.pool.used_aliases[1], "10.10.10.4", "used_aliases only .130")
T.eq(q1.pool.next_free, "10.10.10.2", "next_free .128 (first free, not after requested)")
T.not_contains(mock_table(), "10.10.10.2", "no rule for unused .128")

local q2, q2e = toggle("192.168.1.173", true)
T.truthy(q2, "auto allocate skips requested .130: " .. tostring(q2e))
T.eq(q2.alias, "10.10.10.2", "auto allocation picks .128")

local q3, q3err, q3code = toggle("192.168.1.78", true, "10.10.10.2")
T.eq(q3, nil, "requested occupied alias rejected")
T.contains(q3err, "已被占用", "occupied alias error")
T.eq(q3code, "conflict", "occupied alias code conflict")
T.eq(state_mod.load().devices["192.168.1.78"], nil, "failed requested bind leaves no state entry")
T.not_contains(mock_addr(), "eth0 10.10.10.3/32", "no /32 for failed bind")

local q4, q4err, q4code = toggle("192.168.1.78", true, "10.10.10.252")
T.eq(q4, nil, "fixed alias rejected")
T.eq(q4code, "invalid", "fixed alias code invalid")
T.contains(q4err, "固定系统地址", "fixed alias message")

local q5, q5err, q5code = toggle("192.168.1.78", true, "10.10.10.1")
T.eq(q5, nil, "alias below pool rejected")
T.eq(q5code, "invalid", "below-pool code invalid")

local q6, q6err, q6code = toggle("192.168.1.78", true, "10.10.10.254")
T.eq(q6, nil, ".254 fixed rejected")
T.eq(q6code, "invalid", ".254 code invalid")
T.contains(q6err, "固定系统地址", ".254 message")

local q7, q7e = toggle("192.168.1.78", true, "10.10.10.3")
T.truthy(q7, "manual bind for undiscovered device .78: " .. tostring(q7e))
T.eq(q7.alias, "10.10.10.3", "manual alias .129")
T.eq(find_dev(q7, "192.168.1.78").alias, "10.10.10.3", "manual .78 appears in snapshot")
T.eq(q7.pool.used, 3, "used 3")
T.eq(q7.pool.next_free, "10.10.10.5", "next_free .131")

-- Rebind .78 from .129 to .131 while enabled.
mark = order_mark()
local q8, q8e = toggle("192.168.1.78", true, "10.10.10.5")
T.truthy(q8, "rebind .78 .129 -> .131: " .. tostring(q8e))
T.eq(q8.alias, "10.10.10.5", "rebind result alias")
T.eq(q8.changed, true, "rebind changed")
T.eq(q8.pool.used, 3, "used stays 3 after rebind")
T.eq(q8.pool.used_aliases[1], "10.10.10.2", "used .128")
T.eq(q8.pool.used_aliases[2], "10.10.10.4", "used .130")
T.eq(q8.pool.used_aliases[3], "10.10.10.5", "used .131")
T.eq(q8.pool.next_free, "10.10.10.3", "released .129 becomes next_free")
T.not_contains(mock_addr(), "eth0 10.10.10.3/32", "old .129 /32 removed")
T.contains(mock_addr(), "eth0 10.10.10.5/32 eth0:devportal", "new .131 /32 added")
T.contains(mock_table(), "ip saddr 10.10.10.0/24 ip daddr 10.10.10.5 dnat ip to 192.168.1.78", "rebind DNAT")
T.not_contains(mock_table(), "10.10.10.3", "old .129 rule gone")
T.eq(state_mod.load().devices["192.168.1.78"].alias, "10.10.10.5", "state rebind alias")
local o8 = order_since(mark)
assert_order(o8, { "nft -c -f ", "ip addr del 10.10.10.3/32", "nft -f ", "ip addr add 10.10.10.5/32" }, "rebind ordering")

-- Disable .78 retains .131; re-enable without alias reuses .131.
local q9, q9e = toggle("192.168.1.78", false)
T.truthy(q9, "disable .78: " .. tostring(q9e))
T.eq(q9.alias, "10.10.10.5", "disabled .78 keeps .131")
T.eq(q9.pool.used, 3, "used still 3")
local q10, q10e = toggle("192.168.1.78", true)
T.truthy(q10, "re-enable .78: " .. tostring(q10e))
T.eq(q10.alias, "10.10.10.5", "re-enable reuses .131")

T.section("toggle: invalid parameters are rejected with no state/live change")
local pre_state = read_file(STATE_PATH)
local pre_addr = mock_addr()
local pre_table = mock_table()
local function bad_toggle(label, ip, enabled, alias, want_code, want_substr)
	local r, e, c = toggle(ip, enabled, alias)
	T.eq(r, nil, label .. ": nil result")
	T.eq(c, want_code, label .. ": code")
	if want_substr then
		T.contains(tostring(e), want_substr, label .. ": message")
	end
end
bad_toggle("self .252 target", "192.168.1.252", true, nil, "invalid", "iStoreOS")
bad_toggle("other subnet target", "192.168.2.5", true, nil, "invalid", "192.168.1.1–254")
bad_toggle("10.x target", "10.10.10.5", true, nil, "invalid", "192.168.1.1–254")
bad_toggle("malformed ip", "not-an-ip", true, nil, "invalid", "不合法")
bad_toggle("empty ip", "", true, nil, "invalid")
bad_toggle("garbage enabled", "192.168.1.161", "maybe", nil, "invalid", "enabled")
bad_toggle("nil enabled", "192.168.1.161", nil, nil, "invalid", "enabled")
bad_toggle("non-ip alias", "192.168.1.161", true, "oops", "invalid", "alias")
bad_toggle("alias in another /24", "192.168.1.161", true, "10.10.11.128", "invalid", "不在可用池")
T.eq(read_file(STATE_PATH), pre_state, "invalid params leave state file untouched")
T.eq(mock_addr(), pre_addr, "invalid params leave addresses untouched")
T.eq(mock_table(), pre_table, "invalid params leave nft table untouched")

T.section("toggle: disable unbound device is an idempotent no-op")
mark = order_mark()
local n1, n1e = toggle("192.168.1.100", false)
T.truthy(n1, "disable unbound .100 ok: " .. tostring(n1e))
T.eq(n1.enabled, false, "no-op enabled false")
T.eq(n1.alias, "", "no-op alias empty")
T.eq(n1.changed, false, "no-op changed false")
T.eq(n1.bound, false, "no-op bound false")
T.contains(n1.message, "未绑定", "no-op message")
T.eq(read_file(STATE_PATH), pre_state, "no-op leaves state file byte-identical")
T.eq(mock_addr(), pre_addr, "no-op leaves addresses")
T.not_contains(order_since(mark), "ip addr del", "no-op does not delete any /32")
T.not_contains(order_since(mark), "ip addr add", "no-op does not add any /32")

T.section("pool exhaustion: explicit error, no overwrite, no live change")
reset_all()
write_file(CONF, [[
config devportal 'main'
	option enabled '1'
	option pool_start '10.10.10.124'
	option pool_end '10.10.10.125'
	option lan_iface 'br-lan'
	option uplink_iface 'eth0'
]])
local e1, e1e = toggle("192.168.1.161", true)
T.truthy(e1, "bind .250: " .. tostring(e1e))
T.eq(e1.alias, "10.10.10.124", "pool custom first .250")
local e2, e2e = toggle("192.168.1.173", true)
T.truthy(e2, "bind .251: " .. tostring(e2e))
T.eq(e2.alias, "10.10.10.125", "pool custom second .251")
T.eq(e2.pool.free, 0, "pool free 0")
T.eq(e2.pool.total, 2, "pool total 2")
T.eq(e2.pool.next_free, "", "next_free empty when full")
local e_pre_state = read_file(STATE_PATH)
local e_pre_addr = mock_addr()
local e_pre_table = mock_table()
local e3, e3err, e3code = toggle("192.168.1.78", true)
T.eq(e3, nil, "third bind fails on exhaustion")
T.eq(e3code, "conflict", "exhaustion code conflict")
T.contains(e3err, "耗尽", "exhaustion message")
T.contains(e3err, "10.10.10.124", "exhaustion message range")
T.eq(read_file(STATE_PATH), e_pre_state, "exhaustion leaves state untouched")
T.eq(mock_addr(), e_pre_addr, "exhaustion leaves addresses untouched")
T.eq(mock_table(), e_pre_table, "exhaustion leaves table untouched")
local e4, e4err, e4code = toggle("192.168.1.78", true, "10.10.10.124")
T.eq(e4, nil, "requested full-pool alias rejected")
T.eq(e4code, "conflict", "requested full-pool code conflict")
T.contains(e4err, "已被占用", "requested full-pool message")

T.section("apply failure rollback: nft -c failure on enable")
reset_all()
local b1, b1e = toggle("192.168.1.161", true)
T.truthy(b1, "setup bind .161: " .. tostring(b1e))
local pre_st = state_mod.load()
local pre_state_raw = read_file(STATE_PATH)
local pre_addr_raw = mock_addr()
local pre_table_raw = mock_table()
write_file(MOCK .. "/nft_check_fail_once", "1")
mark = order_mark()
local f1, f1err, f1code = toggle("192.168.1.173", true)
T.eq(f1, nil, "enable with nft check failure returns nil")
T.eq(f1code, "apply_failed", "check failure code apply_failed")
T.contains(tostring(f1err), "应用 nft/ip 规则失败", "check failure message")
T.contains(tostring(f1err), "已回滚状态并恢复上一次规则", "rollback reported")
local post_st = state_mod.load()
T.truthy(post_st, "state still valid after rollback")
T.eq(post_st.devices["192.168.1.173"], nil, "failed device not in state")
T.eq(post_st.devices["192.168.1.161"].alias, "10.10.10.2", "previous binding kept")
T.eq(post_st.devices["192.168.1.161"].enabled, true, "previous binding still enabled")
T.eq(post_st.updated_at, pre_st.updated_at, "updated_at rolled back")
T.eq(read_file(STATE_PATH), pre_state_raw, "state file byte-identical after rollback")
T.eq(mock_addr(), pre_addr_raw, "addresses unchanged after check failure")
T.eq(mock_table(), pre_table_raw, "table unchanged after check failure")
T.not_contains(mock_addr(), "10.10.10.3/32", "no new alias after failed enable")
local of1 = order_since(mark)
T.contains(of1, "nft -c -f ", "check attempted")
T.contains(of1, "nft -f ", "rollback re-applied previous rules")
T.not_contains(of1, "ip addr add", "no /32 added after failed enable")

T.section("apply failure rollback: nft -f failure on enable")
write_file(MOCK .. "/nft_apply_fail_once", "1")
mark = order_mark()
local f2, f2err, f2code = toggle("192.168.1.173", true)
T.eq(f2, nil, "enable with nft apply failure returns nil")
T.eq(f2code, "apply_failed", "apply failure code")
T.contains(tostring(f2err), "已回滚状态并恢复上一次规则", "apply failure rollback reported")
T.contains(tostring(f2err), "退出码 1", "apply failure mentions exit code")
T.eq(state_mod.load().devices["192.168.1.173"], nil, "failed device absent after rollback")
T.eq(state_mod.load().devices["192.168.1.161"].enabled, true, "previous binding enabled after rollback")
T.eq(read_file(STATE_PATH), pre_state_raw, "state byte-identical after apply failure rollback")
T.eq(mock_table(), pre_table_raw, "previous table restored")
T.eq(mock_addr(), pre_addr_raw, "addresses unchanged after apply failure rollback")
local of2 = order_since(mark)
T.not_contains(of2, "ip addr add", "no /32 added on failed enable")
T.ok((select(2, of2:gsub("nft %-f ", ""))) >= 2, "nft -f attempted then rollback re-applied")

T.section("apply failure rollback: nft -f failure on disable")
local b2, b2e = toggle("192.168.1.173", true)
T.truthy(b2, "bind .173 for disable rollback setup: " .. tostring(b2e))
local pre2_st = state_mod.load()
local pre2_state_raw = read_file(STATE_PATH)
local pre2_addr_raw = mock_addr()
local pre2_table_raw = mock_table()
write_file(MOCK .. "/nft_apply_fail_once", "1")
mark = order_mark()
local f3, f3err, f3code = toggle("192.168.1.161", false)
T.eq(f3, nil, "disable with nft apply failure returns nil")
T.eq(f3code, "apply_failed", "disable apply failure code")
T.contains(tostring(f3err), "已回滚状态并恢复上一次规则", "disable rollback reported")
local post3 = state_mod.load()
T.eq(post3.devices["192.168.1.161"].enabled, true, "disable rolled back: .161 still enabled")
T.eq(post3.devices["192.168.1.161"].alias, "10.10.10.2", "disable rollback alias kept")
T.eq(post3.devices["192.168.1.173"].enabled, true, ".173 still enabled")
T.eq(post3.updated_at, pre2_st.updated_at, "disable rollback updated_at restored")
T.eq(read_file(STATE_PATH), pre2_state_raw, "state byte-identical after disable rollback")
T.eq(sorted_lines(mock_addr()), sorted_lines(pre2_addr_raw), ".128 /32 re-added by rollback")
T.eq(mock_table(), pre2_table_raw, "rules restored after disable rollback")
local of3 = order_since(mark)
assert_order(of3, { "ip addr del 10.10.10.2/32", "nft -f ", "nft -f ", "ip addr add 10.10.10.2/32" }, "disable failure: del -> failed apply -> rollback rules -> re-add /32")

T.section("apply failure rollback: persistent nft -c failure (rollback also fails)")
write_file(MOCK .. "/nft_check_fail", "1")
local pre4_state_raw = read_file(STATE_PATH)
local pre4_addr_raw = mock_addr()
local pre4_table_raw = mock_table()
local f4, f4err, f4code = toggle("192.168.1.161", false)
T.eq(f4, nil, "disable with persistent check failure returns nil")
T.eq(f4code, "apply_failed", "persistent failure code")
T.contains(tostring(f4err), "回滚失败", "rollback failure reported")
T.eq(read_file(STATE_PATH), pre4_state_raw, "state restored even when rollback apply fails")
T.eq(mock_addr(), pre4_addr_raw, "live addresses unchanged (check failed before changes)")
T.eq(mock_table(), pre4_table_raw, "live table unchanged (check failed before changes)")
os.remove(MOCK .. "/nft_check_fail")

T.section("corrupt state: readable error, no half rules, file not overwritten")
local good_state_raw = read_file(STATE_PATH)
local good_table = mock_table()
local good_addr = mock_addr()
write_state_raw('{"version":1,"devices":{"192.168.1.161":{"alias":"10.10.10.2",')
local csnap, cerr, ccode = snapshot()
T.eq(csnap, nil, "snapshot nil on corrupt state")
T.eq(ccode, "state", "snapshot corrupt code")
T.contains(tostring(cerr), "状态文件损坏", "snapshot corrupt message")
local ctog, cterr, ctcode = toggle("192.168.1.173", true)
T.eq(ctog, nil, "toggle nil on corrupt state")
T.eq(ctcode, "state", "toggle corrupt code")
T.contains(tostring(cterr), "状态文件损坏", "toggle corrupt message")
T.contains(read_file(STATE_PATH), '"alias":"10.10.10.2"', "corrupt state not silently overwritten")
T.eq(mock_table(), good_table, "corrupt state leaves table untouched")
T.eq(mock_addr(), good_addr, "corrupt state leaves addresses untouched")
write_file(STATE_PATH, good_state_raw) -- restore

T.section("global disabled: snapshot shows flag, toggle rejected, apply-current cleans up")
write_file(CONF, (DEFAULT_CONFIG:gsub("option enabled '1'", "option enabled '0'")))
local ds = snapshot()
T.truthy(ds, "snapshot works while globally disabled")
T.eq(ds.config.enabled, false, "snapshot config.enabled false")
T.eq(ds.counts.bound, 2, "state bindings still reported in snapshot while disabled")
local dt, dterr, dtcode = toggle("192.168.1.173", true)
T.eq(dt, nil, "toggle rejected while globally disabled")
T.eq(dtcode, "disabled", "disabled code")
T.contains(tostring(dterr), "总开关", "disabled message")
local ds_pre_state = read_file(STATE_PATH)
local ds_pre_table = mock_table()
local okac, acerr = core.apply_current()
T.eq(okac, true, "apply-current when disabled cleans up: " .. tostring(acerr))
T.eq(mock_table(), nil, "table removed when globally disabled")
T.not_contains(mock_addr(), "10.10.10.2/32", "pool /32 removed when globally disabled")
T.eq(read_file(STATE_PATH), ds_pre_state, "state preserved when globally disabled")
-- restore enabled config and re-apply from state
write_file(CONF, DEFAULT_CONFIG)
local okac2, acerr2 = core.apply_current()
T.eq(okac2, true, "apply-current re-applies saved state: " .. tostring(acerr2))
T.contains(mock_table() or "", "dnat ip to 192.168.1.161", "table rebuilt from saved enabled state")
T.contains(mock_addr(), "eth0 10.10.10.2/32 eth0:devportal", "/32 rebuilt from saved state")
T.eq(ds_pre_table ~= nil, true, "prior table existed before disabled cleanup")

T.section("apply-current: rebuild, clean stale /32, keep state; zero-enabled cleanup")
reset_all()
T.eq(state_mod.save({
	version = 1,
	updated_at = "2026-12-25T16:00:00+08:00",
	devices = {
		["192.168.1.161"] = { alias = "10.10.10.2", enabled = true },
		["192.168.1.173"] = { alias = "10.10.10.3", enabled = false },
	},
}), true, "seed state for apply-current")
write_file(MOCK .. "/addresses", fixture("addresses.txt")
	.. "eth0 10.10.10.24/32 eth0:devportal\neth0 10.10.10.3/32 eth0:devportal\n")
local ac2, ac2err = core.apply_current()
T.eq(ac2, true, "apply-current rebuilds live state: " .. tostring(ac2err))
T.contains(mock_table() or "", "ip saddr 10.10.10.0/24 ip daddr 10.10.10.2 dnat ip to 192.168.1.161", "apply-current DNAT from state")
T.not_contains(mock_table() or "", "10.10.10.3", "disabled alias not in rebuilt rules")
T.not_contains(mock_addr(), "eth0 10.10.10.24/32", "stale .150 /32 cleaned on apply-current")
T.not_contains(mock_addr(), "eth0 10.10.10.3/32", "stale /32 for disabled alias cleaned")
T.contains(mock_addr(), "eth0 10.10.10.2/32 eth0:devportal", "enabled /32 present after apply-current")
T.eq(state_mod.load().updated_at, "2026-12-25T16:00:00+08:00", "apply-current does not rewrite state")
local ac2_order = mock_order()
assert_order(ac2_order, { "nft -c -f ", "ip addr del 10.10.10.24/32", "ip addr del 10.10.10.3/32", "nft -f ", "ip addr add 10.10.10.2/32" }, "apply-current reconciliation order")

-- zero enabled: clean table and pool /32
reset_all()
T.eq(state_mod.save({
	version = 1,
	updated_at = "2026-12-25T16:05:00+08:00",
	devices = { ["192.168.1.161"] = { alias = "10.10.10.2", enabled = false } },
}), true, "seed disabled-only state")
write_file(MOCK .. "/nft_table", "old table\n")
write_file(MOCK .. "/addresses", fixture("addresses.txt") .. "eth0 10.10.10.2/32 eth0:devportal\n")
local ac3, ac3err = core.apply_current()
T.eq(ac3, true, "apply-current zero-enabled cleanup: " .. tostring(ac3err))
T.eq(mock_table(), nil, "zero-enabled boot removes table")
T.not_contains(mock_addr(), "10.10.10.2/32", "zero-enabled boot removes pool /32")
T.eq(state_mod.load().devices["192.168.1.161"].alias, "10.10.10.2", "zero-enabled cleanup keeps state alias")

T.section("apply-current/stop on corrupt state or invalid config")
reset_all()
write_state_raw("{corrupt")
write_file(MOCK .. "/nft_table", "keep-me\n")
write_file(MOCK .. "/addresses", fixture("addresses.txt") .. "eth0 10.10.10.2/32 eth0:devportal\n")
local ac4, ac4err, ac4code = core.apply_current()
T.eq(ac4, nil, "apply-current refuses corrupt state")
T.eq(ac4code, "state", "apply-current corrupt code")
T.contains(tostring(ac4err), "状态文件损坏", "apply-current corrupt message")
T.eq(mock_table(), "keep-me\n", "corrupt state preserves previous table for diagnosis")
T.contains(mock_addr(), "eth0 10.10.10.2/32", "corrupt state preserves addresses")
T.eq(read_file(STATE_PATH), "{corrupt", "corrupt state file untouched by apply-current")

-- disabled config + corrupt state: cleanup still happens
write_file(CONF, (DEFAULT_CONFIG:gsub("option enabled '1'", "option enabled '0'")))
local ac5, ac5err = core.apply_current()
T.eq(ac5, true, "disabled config cleans up even with corrupt state: " .. tostring(ac5err))
T.eq(mock_table(), nil, "table removed despite corrupt state")
T.not_contains(mock_addr(), "10.10.10.2/32", "pool /32 removed despite corrupt state")
T.eq(read_file(STATE_PATH), "{corrupt", "cleanup leaves corrupt state untouched")

-- stop with invalid config falls back to safe defaults and still cleans up
reset_all()
write_file(CONF, "config devportal 'main'\n\toption pool_start '10.10.10.252'\n\toption pool_end '10.10.10.253'\n")
write_state_raw("{corrupt")
write_file(MOCK .. "/nft_table", "old-table\n")
write_file(MOCK .. "/addresses", fixture("addresses.txt") .. "eth0 10.10.10.2/32 eth0:devportal\neth0 10.10.10.24/32 eth0:devportal\n")
local stp, stperr = core.stop()
T.eq(stp, true, "stop with invalid config: " .. tostring(stperr))
T.eq(mock_table(), nil, "stop removes table")
T.not_contains(mock_addr(), "10.10.10.2/32", "stop removes pool /32 .128")
T.not_contains(mock_addr(), "10.10.10.24/32", "stop removes pool /32 .150")
T.contains(mock_addr(), "eth0 10.10.10.252/24", "stop keeps management /24")
T.eq(read_file(STATE_PATH), "{corrupt", "stop does not touch state")

T.section("apply-current refuses state alias outside current pool (no live change)")
reset_all()
T.eq(state_mod.save({
	version = 1,
	updated_at = "2026-12-25T16:10:00+08:00",
	devices = { ["192.168.1.161"] = { alias = "10.10.10.2", enabled = true } },
}), true, "seed state .128")
write_file(CONF, [[
config devportal 'main'
	option enabled '1'
	option pool_start '10.10.10.4'
	option pool_end '10.10.10.24'
	option lan_iface 'br-lan'
	option uplink_iface 'eth0'
]])
write_file(MOCK .. "/addresses", fixture("addresses.txt") .. "eth0 10.10.10.74/32 eth0:devportal\n")
local ac6, ac6err, ac6code = core.apply_current()
T.eq(ac6, nil, "apply-current rejects out-of-pool enabled alias")
T.eq(ac6code, "config", "out-of-pool code config")
T.contains(tostring(ac6err), "不在可用池", "out-of-pool message")
T.eq(mock_table(), nil, "no table applied when render fails")
T.contains(mock_addr(), "eth0 10.10.10.74/32", "no live change when render fails")

T.section("pool shrink: explicit alias can recover a retained out-of-pool alias")
reset_all()
T.eq(state_mod.save({
	version = 1,
	updated_at = "2026-12-25T16:15:00+08:00",
	devices = { ["192.168.1.161"] = { alias = "10.10.10.2", enabled = true } },
}), true, "seed retained out-of-pool alias")
write_file(CONF, [[
config devportal 'main'
	option enabled '1'
	option pool_start '10.10.10.4'
	option pool_end '10.10.10.24'
	option lan_iface 'br-lan'
	option uplink_iface 'eth0'
]])
local shr1, shrerr1, shrcode1 = toggle("192.168.1.161", true)
T.eq(shr1, nil, "no silent rebind without explicit alias")
T.eq(shrcode1, "conflict", "out-of-pool without requested alias is conflict")
T.contains(tostring(shrerr1), "请显式选择", "conflict asks for explicit alias")
T.eq(state_mod.load().devices["192.168.1.161"].alias, "10.10.10.2", "failed toggle keeps old state")
local shr2, shrerr2 = toggle("192.168.1.161", true, "10.10.10.4")
T.truthy(shr2, "explicit alias recovers out-of-pool retained alias: " .. tostring(shrerr2))
T.eq(shr2.alias, "10.10.10.4", "result reports new alias")
T.eq(state_mod.load().devices["192.168.1.161"].alias, "10.10.10.4", "state uses explicit alias")
T.contains(mock_table() or "", "10.10.10.4 dnat ip to 192.168.1.161", "new DNAT applied")
T.not_contains(mock_table() or "", "10.10.10.2", "old out-of-pool alias removed from rules")
T.contains(mock_addr(), "eth0 10.10.10.4/32 eth0:devportal", "new /32 applied")

T.section("topology errors: no live change")
reset_all()
write_file(MOCK .. "/addresses", "lo 127.0.0.1/8 lo\n")
write_file(MOCK .. "/nft_table", "keep\n")
local ts, terr, tcode = snapshot()
T.eq(ts, nil, "snapshot fails without LAN address")
T.eq(tcode, "config", "topology error code config")
T.contains(tostring(terr), "拓扑", "topology error message")
local tt, tterr, ttcode = toggle("192.168.1.161", true)
T.eq(tt, nil, "toggle fails without LAN address")
T.eq(ttcode, "config", "toggle topology code")
T.eq(mock_table(), "keep\n", "topology failure leaves table untouched")
if not util.file_exists(STATE_PATH) then T.ok(true, "topology failure leaves no state") else T.ok(false, "topology failure leaves no state") end

T.finish("test_core")
