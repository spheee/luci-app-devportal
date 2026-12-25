#!/usr/bin/env lua
-- Tests for rules.lua: pool/alias validation, allocation, nft rendering.
local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")) or "."
local LIBDIR = os.getenv("DEVPORTAL_LIB_DIR") or error("DEVPORTAL_LIB_DIR not set")
package.path = LIBDIR .. "/?.lua;" .. package.path

local T = dofile(HERE .. "/tests.lua")
local rules = require "rules"
local util = require "util"

local START = "10.10.10.128"
local END = "10.10.10.251"
local POOL_OPTS = { lan_iface = "br-lan", uplink_iface = "eth0", snat_ip = "192.168.1.252", pool_start = START, pool_end = END }

local function state(devices)
	return { version = 1, updated_at = "", devices = devices or {} }
end

T.section("validate_pool")
local s, e = rules.validate_pool(START, END)
T.eq(s, util.ip_to_int(START), "pool start int")
T.eq(e, util.ip_to_int(END), "pool end int")
T.eq(e - s + 1, 124, "default pool has 124 addresses")
local _, perr = rules.validate_pool(END, START)
T.contains(perr, "小于等于", "reversed pool rejected")
_, perr = rules.validate_pool("10.10.10.127", END)
T.contains(perr, "128", "pool below 128 rejected")
_, perr = rules.validate_pool(START, "10.10.10.252")
T.contains(perr, "252", "pool into fixed .252 rejected")
_, perr = rules.validate_pool("10.10.11.1", "10.10.11.20")
T.contains(perr, "10.10.10.0/24", "wrong /24 rejected")
_, perr = rules.validate_pool("10.10.10.010", END)
T.contains(perr, "合法 IPv4", "leading zero rejected")
T.eq(rules.validate_pool("10.10.10.200", "10.10.10.200"), util.ip_to_int("10.10.10.200"), "single-address pool allowed")

T.section("validate_alias")
T.eq(rules.validate_alias("10.10.10.128", START, END), true, ".128 valid")
T.eq(rules.validate_alias("10.10.10.251", START, END), true, ".251 valid")
local _, aerr = rules.validate_alias("10.10.10.252", START, END)
T.contains(aerr, "固定系统地址", ".252 fixed rejected")
_, aerr = rules.validate_alias("10.10.10.127", START, END)
T.contains(aerr, "不在可用池", ".127 out of pool")
_, aerr = rules.validate_alias("10.10.10.253", START, END)
T.contains(aerr, "固定系统地址", ".253 fixed rejected")
_, aerr = rules.validate_alias("10.10.10.0", START, END)
T.truthy(aerr, ".0 invalid alias")
_, aerr = rules.validate_alias("not-an-ip", START, END)
T.contains(aerr, "合法 IPv4", "non-ip rejected")
T.eq(rules.validate_alias("10.10.10.140", "10.10.10.130", "10.10.10.150"), true, "inside custom pool")
_, aerr = rules.validate_alias("10.10.10.129", "10.10.10.130", "10.10.10.150")
T.contains(aerr, "不在可用池", "outside custom pool")

T.section("validate_target")
T.eq(rules.validate_target("192.168.1.161"), true, "normal target")
T.eq(rules.validate_target("192.168.1.1"), true, ".1 target")
T.eq(rules.validate_target("192.168.1.254"), true, ".254 target")
local _, terr = rules.validate_target("192.168.1.252")
T.contains(terr, "iStoreOS", "self .252 rejected")
_, terr = rules.validate_target("192.168.1.10", { ["192.168.1.10"] = true })
T.contains(terr, "iStoreOS", "local interface address rejected")
_, terr = rules.validate_target("192.168.2.10")
T.contains(terr, "192.168.1.1–254", "other subnet rejected")
_, terr = rules.validate_target("10.10.10.128")
T.contains(terr, "192.168.1.1–254", "10.x target rejected")
_, terr = rules.validate_target("bad")
T.contains(terr, "不合法", "bad ip rejected")

T.section("allocate_alias")
local a = rules.allocate_alias(state(), {}, START, END)
T.eq(a, "10.10.10.128", "empty state -> first pool address")
local st1 = state({ ["192.168.1.161"] = { alias = "10.10.10.128", enabled = true } })
T.eq(rules.allocate_alias(st1, {}, START, END), "10.10.10.129", "skips used .128")
local st_disabled = state({ ["192.168.1.161"] = { alias = "10.10.10.128", enabled = false } })
T.eq(rules.allocate_alias(st_disabled, {}, START, END), "10.10.10.129", "disabled/retained alias still reserved")
local host_addrs = {
	{ iface = "eth0", ip = "10.10.10.130", prefix = 32 },
	{ iface = "eth0", ip = "10.10.10.131", prefix = 24 },
	{ iface = "eth0", ip = "10.10.10.252", prefix = 24 },
	{ iface = "eth0", ip = "10.10.10.127", prefix = 32 },
}
T.eq(rules.allocate_alias(state(), host_addrs, START, END), "10.10.10.128", "host .130/.131 in pool skipped -> .128 free")
local st_host = state({ ["192.168.1.161"] = { alias = "10.10.10.128", enabled = true } })
T.eq(rules.allocate_alias(st_host, host_addrs, START, END), "10.10.10.129", "host /32 .130 and /24 .131 both skipped")
T.eq(rules.allocate_alias(st_host, host_addrs, START, END, "192.168.1.161"), "10.10.10.128", "own alias excluded from reservations")
local st_full = state({
	["192.168.1.161"] = { alias = "10.10.10.250", enabled = true },
	["192.168.1.173"] = { alias = "10.10.10.251", enabled = false },
})
local full_alias, full_err = rules.allocate_alias(st_full, {}, "10.10.10.250", "10.10.10.251")
T.eq(full_alias, nil, "exhausted pool returns nil")
T.contains(full_err, "耗尽", "exhausted error readable")
T.contains(full_err, "10.10.10.250", "exhausted error mentions pool range")
local full_host = { { iface = "eth0", ip = "10.10.10.251", prefix = 32 } }
local fa, fe = rules.allocate_alias(state({ ["192.168.1.161"] = { alias = "10.10.10.250", enabled = true } }), full_host, "10.10.10.250", "10.10.10.251")
T.eq(fa, nil, "host /32 exhaustion")
T.contains(fe, "耗尽", "host exhaustion error")

T.section("reserved_aliases / used_aliases / host_pool_aliases")
local st_r = state({
	["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
	["192.168.1.173"] = { alias = "10.10.10.129", enabled = false },
})
local addrs_r = {
	{ iface = "eth0", ip = "10.10.10.128", prefix = 32 }, -- duplicate of state .128
	{ iface = "eth0", ip = "10.10.10.130", prefix = 32 },
	{ iface = "eth0", ip = "10.10.10.131", prefix = 24 },
	{ iface = "eth0", ip = "10.10.10.252", prefix = 24 },
	{ iface = "eth0", ip = "10.10.10.127", prefix = 32 },
}
local used = rules.used_aliases(st_r, addrs_r, START, END)
T.eq(#used, 4, "used aliases deduped + host pool addrs included")
T.eq(used[1], "10.10.10.128", "used sorted 1")
T.eq(used[2], "10.10.10.129", "used sorted 2")
T.eq(used[3], "10.10.10.130", "used sorted 3")
T.eq(used[4], "10.10.10.131", "used sorted 4")
local host32 = rules.host_pool_aliases(addrs_r, START, END)
T.eq(#host32, 2, "host_pool_aliases only /32 in pool")
T.eq(host32[1], "10.10.10.128", "host /32 .128")
T.eq(host32[2], "10.10.10.130", "host /32 .130")
local res = rules.reserved_aliases(st_r, addrs_r, START, END, "192.168.1.161")
T.eq(res["10.10.10.128"], nil, "own alias excluded from reserved")
T.eq(res["10.10.10.129"], true, "other device alias reserved")
T.eq(res["10.10.10.130"], true, "host alias reserved")
T.eq(res["10.10.10.131"], true, "host /24 in pool reserved")
T.eq(res["10.10.10.252"], nil, "fixed .252 not in pool state")

T.section("enabled_entries")
local st_e = state({
	["192.168.1.173"] = { alias = "10.10.10.129", enabled = false },
	["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
	["192.168.1.78"] = { alias = "10.10.10.130", enabled = true },
})
local entries = rules.enabled_entries(st_e)
T.eq(#entries, 2, "only enabled entries")
T.eq(entries[1].alias, "10.10.10.128", "entries sorted by alias")
T.eq(entries[1].ip, "192.168.1.161", "entry ip")
T.eq(entries[2].alias, "10.10.10.130", "second entry")
T.eq(entries[2].ip, "192.168.1.78", "second ip")

T.section("render: enabled only + SNAT target set")
local script, rendered = rules.render(st_e, POOL_OPTS)
T.truthy(script, "render returns script: " .. tostring(rendered))
T.eq(#rendered, 2, "render returns enabled entries")
T.contains(script, "table inet devportal\n", "declares devportal table")
T.contains(script, "delete table inet devportal\n", "atomic replace preamble")
T.contains(script, "type nat hook prerouting priority -105; policy accept;", "prerouting chain type")
T.contains(script, "type nat hook postrouting priority 110; policy accept;", "postrouting chain type")
T.contains(script, "ip saddr 10.10.10.0/24 ip daddr 10.10.10.128 dnat ip to 192.168.1.161", "DNAT .128 -> .161")
T.contains(script, "ip saddr 10.10.10.0/24 ip daddr 10.10.10.130 dnat ip to 192.168.1.78", "DNAT .130 -> .78")
T.not_contains(script, "192.168.1.173", "disabled target not in nft")
T.not_contains(script, "10.10.10.129", "disabled alias not in nft")
T.contains(script, 'oifname "br-lan" ip saddr 10.10.10.0/24 ip daddr { 192.168.1.161, 192.168.1.78 } snat ip to 192.168.1.252', "single SNAT rule with enabled target set")
local _, snat_count = script:gsub("snat", "")
T.eq(snat_count, 1, "exactly one snat occurrence")
local _, dnat_count = script:gsub("dnat", "")
T.eq(dnat_count, 2, "one dnat per enabled device")
T.not_contains(script, "fw4", "never touches fw4")

T.section("render: zero enabled -> empty chains, no NAT rules")
local script0, entries0 = rules.render(state({ ["192.168.1.161"] = { alias = "10.10.10.128", enabled = false } }), POOL_OPTS)
T.truthy(script0, "render zero enabled returns table script")
T.eq(#entries0, 0, "zero entries")
T.contains(script0, "table inet devportal {", "table block kept for syntax")
T.not_contains(script0, "dnat", "no dnat when none enabled")
T.not_contains(script0, "snat", "no snat when none enabled")
T.not_contains(script0, "192.168.1.", "no targets when none enabled")

T.section("render: validation failures")
local bad, berr = rules.render(st_e, {
	lan_iface = "br-lan", uplink_iface = "eth0", pool_start = START, pool_end = END,
})
T.eq(bad, nil, "missing snat_ip rejected")
T.contains(berr, "SNAT", "SNAT error")
bad, berr = rules.render(st_e, {
	lan_iface = "br-lan", uplink_iface = "eth0", snat_ip = "10.10.10.252", pool_start = START, pool_end = END,
})
T.contains(berr, "SNAT", "non-LAN snat target rejected")
bad, berr = rules.render(st_e, {
	lan_iface = "br lan", uplink_iface = "eth0", snat_ip = "192.168.1.252", pool_start = START, pool_end = END,
})
T.contains(berr, "LAN 接口名", "bad lan iface rejected")
local st_out = state({ ["192.168.1.161"] = { alias = "10.10.10.200", enabled = true } })
bad, berr = rules.render(st_out, {
	lan_iface = "br-lan", uplink_iface = "eth0", snat_ip = "192.168.1.252", pool_start = "10.10.10.128", pool_end = "10.10.10.190",
})
T.eq(bad, nil, "enabled alias outside configured pool rejected")
T.contains(berr, "不在可用池", "pool mismatch error")
-- Disabled alias outside the configured pool does not block rendering.
local st_dis_out = state({ ["192.168.1.161"] = { alias = "10.10.10.200", enabled = false } })
local sdis, edis = rules.render(st_dis_out, {
	lan_iface = "br-lan", uplink_iface = "eth0", snat_ip = "192.168.1.252", pool_start = "10.10.10.128", pool_end = "10.10.10.190",
})
T.truthy(sdis, "disabled out-of-pool alias ignored: " .. tostring(edis))
local st_bad_target = state({ ["192.168.1.252"] = { alias = "10.10.10.128", enabled = true } })
bad, berr = rules.render(st_bad_target, POOL_OPTS)
T.eq(bad, nil, "self target rejected")
T.contains(berr, "iStoreOS", "self target error")
local st_dup = state({
	["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
	["192.168.1.173"] = { alias = "10.10.10.128", enabled = true },
})
bad, berr = rules.render(st_dup, POOL_OPTS)
T.eq(bad, nil, "duplicate enabled alias rejected")
T.contains(berr, "别名冲突", "duplicate alias error")

T.section("render: custom pool / custom interfaces / snat detection")
local custom = state({ ["192.168.1.161"] = { alias = "10.10.10.140", enabled = true } })
local cscript, centries = rules.render(custom, {
	lan_iface = "br-home", uplink_iface = "eth1", snat_ip = "192.168.1.1",
	pool_start = "10.10.10.130", pool_end = "10.10.10.150",
})
T.truthy(cscript, "custom render ok: " .. tostring(centries))
T.contains(cscript, 'oifname "br-home"', "custom lan iface in SNAT")
T.contains(cscript, "snat ip to 192.168.1.1", "detected SNAT target used")
T.contains(cscript, "dnat ip to 192.168.1.161", "DNAT target unchanged")

T.finish("test_rules")
