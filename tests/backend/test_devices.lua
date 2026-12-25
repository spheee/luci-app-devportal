#!/usr/bin/env lua
-- Tests for devices.lua: parsers, merge rules, ghost exclusion, state merge,
-- bindability and the 192.168.1.252 self row.
local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")) or "."
local LIBDIR = os.getenv("DEVPORTAL_LIB_DIR") or error("DEVPORTAL_LIB_DIR not set")
package.path = LIBDIR .. "/?.lua;" .. package.path

local T = dofile(HERE .. "/tests.lua")
local devices = require "devices"

local function fixture(name)
	local f = assert(io.open(HERE .. "/fixtures/" .. name, "rb"))
	local d = f:read("*a")
	f:close()
	return d
end

local NOW = 1798220000
local FUTURE = 4102444800

T.section("parse_leases")
local leases = devices.parse_leases(fixture("dhcp.leases"), NOW)
T.eq(#leases, 4, "4 active in-LAN leases (expired/outside excluded)")
local lease_by_ip = {}
for _, l in ipairs(leases) do lease_by_ip[l.ip] = l end
T.truthy(lease_by_ip["192.168.1.161"], "lease .161")
T.eq(lease_by_ip["192.168.1.161"].name, "xiaomi-gw", "lease hostname")
T.eq(lease_by_ip["192.168.1.161"].mac, "02:DA:7A:00:00:16", "MAC uppercased")
T.eq(lease_by_ip["192.168.1.161"].expires, FUTURE, "absolute expiry kept")
T.eq(lease_by_ip["192.168.1.178"].name, "", "'*' hostname becomes empty")
T.eq(lease_by_ip["192.168.1.233"].name, "85Q9M-Art-TV", "TV hostname")
T.eq(lease_by_ip["192.168.1.250"], nil, "expired lease excluded")
T.eq(lease_by_ip["192.168.1.0"], nil, ".0 excluded")
T.eq(lease_by_ip["192.168.1.255"], nil, ".255 excluded")
T.eq(lease_by_ip["10.10.10.99"], nil, "10.x lease excluded")
local inf = devices.parse_leases("0 02:da:7a:00:00:13 192.168.1.99 inf *\n", NOW)
T.eq(#inf, 1, "infinite lease (expiry 0) kept")
T.eq(inf[1].expires, 0, "infinite expiry 0")
local q = devices.parse_leases("4102444800 02:da:7a:00:00:14 192.168.1.98 ? *\n", NOW)
T.eq(q[1].name, "", "'?' hostname becomes empty")

T.section("parse_uci_hosts")
local statics = devices.parse_uci_hosts(fixture("uci_dhcp.txt"))
local static_by_ip = {}
for _, s in ipairs(statics) do static_by_ip[s.ip] = s end
T.eq(#statics, 4, "4 enabled static hosts in LAN (disabled/outside skipped)")
T.truthy(static_by_ip["192.168.1.161"], "static .161")
T.eq(static_by_ip["192.168.1.161"].name, "xiaomi-gw", "static name")
T.eq(static_by_ip["192.168.1.161"].mac, "02:DA:7A:00:00:16", "static MAC normalized")
T.eq(static_by_ip["192.168.1.60"].name, "ipc-camera", "ipc-camera static")
T.eq(static_by_ip["192.168.1.61"], nil, "enabled=0 static skipped")
T.eq(static_by_ip["192.168.1.62"].name, "offline-printer", "static-only offline device")
T.eq(static_by_ip["192.168.1.63"].name, "named-static", "named uci section parsed")
T.eq(static_by_ip["192.168.2.10"], nil, "outside LAN static skipped")

T.section("parse_neighbors")
local neigh = devices.parse_neighbors(fixture("neighbors.txt"))
local neigh_by_ip = {}
for _, n in ipairs(neigh) do neigh_by_ip[n.ip] = n end
T.eq(neigh_by_ip["192.168.1.161"].state, "REACHABLE", "reachable state")
T.eq(neigh_by_ip["192.168.1.161"].online, true, "REACHABLE online")
T.eq(neigh_by_ip["192.168.1.6"].state, "STALE", "stale state")
T.eq(neigh_by_ip["192.168.1.6"].online, false, "STALE not online")
T.eq(neigh_by_ip["192.168.1.107"].state, "FAILED", "failed state")
T.eq(neigh_by_ip["192.168.1.8"].state, "INCOMPLETE", "incomplete state")
T.eq(neigh_by_ip["192.168.1.9"].online, true, "PROBE online")
T.eq(neigh_by_ip["192.168.1.11"].online, true, "PERMANENT online")
T.eq(neigh_by_ip["192.168.1.233"].online, true, "DELAY online")
T.eq(neigh_by_ip["192.168.1.100"].state, "REACHABLE", "router flag does not hide state")
T.eq(neigh_by_ip["192.168.1.100"].online, true, "router REACHABLE online")
T.eq(neigh_by_ip["192.168.1.6"].mac, "02:DA:7A:00:00:06", "neighbour MAC uppercased")

T.section("parse_addresses (real `ip -4 -o addr` output)")
local addrs = devices.parse_addresses(fixture("ip_addr_output.txt"))
T.eq(#addrs, 4, "4 addresses parsed")
local by_cidr = {}
for _, a in ipairs(addrs) do by_cidr[a.ip .. "/" .. a.prefix] = a end
T.eq(by_cidr["10.10.10.252/24"].iface, "eth0", "eth0 addr iface")
T.eq(by_cidr["10.10.10.252/24"].label, "eth0", "eth0 label")
T.eq(by_cidr["192.168.1.252/24"].iface, "br-lan", "br-lan addr")
T.eq(by_cidr["10.10.10.128/32"].prefix, 32, "alias /32 parsed")
T.eq(by_cidr["10.10.10.128/32"].label, "eth0:devportal", "alias label parsed")

T.section("merge: full fixture set")
local state = {
	version = 1,
	updated_at = "2026-12-25T15:00:00+08:00",
	devices = {
		["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
		["192.168.1.173"] = { alias = "10.10.10.129", enabled = false },
	},
}
local list = devices.merge({
	leases = leases,
	static_hosts = statics,
	neighbors = neigh,
	addresses = addrs,
	state = state,
	now = NOW,
	hostname = "iStoreOS",
})
local by_ip = {}
for _, d in ipairs(list) do by_ip[d.ip] = d end

local d161 = by_ip["192.168.1.161"]
T.truthy(d161, ".161 present")
T.eq(d161.name, "xiaomi-gw", ".161 name")
T.eq(d161.mac, "02:DA:7A:00:00:16", ".161 MAC")
T.eq(d161.online, true, ".161 online")
T.eq(d161.leased, true, ".161 leased")
T.eq(d161.neighbor, "REACHABLE", ".161 neighbor")
T.eq(d161.expires, FUTURE, ".161 expires")
T.eq(d161.expires_in, FUTURE - NOW, ".161 expires_in")
T.eq(d161.alias, "10.10.10.128", ".161 alias")
T.eq(d161.enabled, true, ".161 enabled")
T.eq(d161.bound, true, ".161 bound")
T.eq(d161.managed, true, ".161 managed")
T.eq(d161.bindable, true, ".161 bindable")

local d6 = by_ip["192.168.1.6"]
T.truthy(d6, ".6 present")
T.eq(d6.name, "midea_ca_0043", ".6 lease name")
T.eq(d6.online, false, ".6 STALE not online")
T.eq(d6.neighbor, "STALE", ".6 neighbor")
T.eq(d6.leased, true, ".6 leased")
T.eq(d6.alias, "", ".6 no alias")
T.eq(d6.enabled, false, ".6 not enabled")
T.eq(d6.managed, false, ".6 not managed")
T.eq(d6.bound, false, ".6 not bound")

local d60 = by_ip["192.168.1.60"]
T.truthy(d60, ".60 present (static only)")
T.eq(d60.name, "ipc-camera", ".60 static name fills unnamed lease gap")
T.eq(d60.mac, "02:DA:7A:00:00:09", ".60 MAC from static/neighbor")
T.eq(d60.leased, true, ".60 static reservation counts as leased")
T.eq(d60.static, true, ".60 static flag")
T.eq(d60.online, false, ".60 STALE offline")
T.eq(d60.expires_in, 0, ".60 no finite lease expiry -> 0")
T.eq(d60.bindable, true, ".60 bindable")

local d62 = by_ip["192.168.1.62"]
T.truthy(d62, ".62 static-only offline appears")
T.eq(d62.name, "offline-printer", ".62 name")
T.eq(d62.online, false, ".62 offline")
T.eq(d62.leased, true, ".62 static reservation")
T.eq(d62.neighbor, "", ".62 no neighbor")
T.eq(d62.mac, "02:00:00:00:00:03", ".62 MAC")

local d63 = by_ip["192.168.1.63"]
T.truthy(d63, ".63 named static appears")
T.eq(d63.name, "named-static", ".63 name")

T.eq(by_ip["192.168.1.61"], nil, ".61 disabled static not shown")
T.eq(by_ip["192.168.1.250"], nil, ".250 expired lease not shown")
T.eq(by_ip["192.168.1.107"], nil, ".107 FAILED ghost excluded")
T.eq(by_ip["192.168.1.8"], nil, ".8 INCOMPLETE ghost excluded")
T.eq(by_ip["192.168.1.12"], nil, ".12 FAILED with lladdr but no lease excluded")

local d9 = by_ip["192.168.1.9"]
T.truthy(d9, ".9 PROBE included")
T.eq(d9.online, true, ".9 online")
T.eq(d9.leased, false, ".9 no lease")
local d10 = by_ip["192.168.1.10"]
T.truthy(d10, ".10 STALE-only included")
T.eq(d10.online, false, ".10 STALE offline")
T.eq(d10.neighbor, "STALE", ".10 neighbor")
local d11 = by_ip["192.168.1.11"]
T.eq(d11.online, true, ".11 PERMANENT online")
local d100 = by_ip["192.168.1.100"]
T.eq(d100.online, true, ".100 router REACHABLE online")

local d178 = by_ip["192.168.1.178"]
T.eq(d178.name, "", ".178 star hostname -> empty")
T.eq(d178.online, true, ".178 REACHABLE")
T.eq(d178.leased, true, ".178 leased")
local d233 = by_ip["192.168.1.233"]
T.eq(d233.name, "85Q9M-Art-TV", ".233 name")
T.eq(d233.online, true, ".233 DELAY online")

local d252 = by_ip["192.168.1.252"]
T.truthy(d252, ".252 self row present")
T.eq(d252.name, "iStoreOS", ".252 self name = hostname")
T.eq(d252.bindable, false, ".252 not bindable")
T.eq(d252.local_addr, true, ".252 marked local")
T.eq(d252.online, true, ".252 online")
T.eq(d252.mac, "02:DA:7A:00:00:01", ".252 MAC from neighbour")

local d173 = by_ip["192.168.1.173"]
T.truthy(d173, "state-only manual binding appears")
T.eq(d173.alias, "10.10.10.129", "state-only alias")
T.eq(d173.enabled, false, "state-only disabled")
T.eq(d173.managed, true, "retained alias -> managed")
T.eq(d173.bound, false, "disabled -> not bound")
T.eq(d173.online, false, "state-only offline")
T.eq(d173.leased, false, "state-only not leased")
T.eq(d173.bindable, true, "state-only bindable")
T.eq(d173.name, "", "state-only unnamed")

-- Sorted ascending by IP.
local sorted = true
for i = 2, #list do
	if require("util").ip_to_int(list[i - 1].ip) >= require("util").ip_to_int(list[i].ip) then
		sorted = false
	end
end
T.eq(sorted, true, "devices sorted by IP ascending")

T.section("ghost rules: FAILED/INCOMPLETE with lease or static stays visible")
local ghost_lease = devices.merge({
	leases = { { ip = "192.168.1.50", mac = "02:00:00:00:00:50", name = "flaky", expires = FUTURE } },
	neighbors = { { ip = "192.168.1.50", mac = "", state = "FAILED", online = false } },
	now = NOW,
})
T.eq(#ghost_lease, 1, "failed + lease stays")
T.eq(ghost_lease[1].online, false, "failed + lease offline")
T.eq(ghost_lease[1].neighbor, "FAILED", "failed + lease neighbor state")
local ghost_static = devices.merge({
	static_hosts = { { ip = "192.168.1.51", mac = "02:00:00:00:00:51", name = "cam" } },
	neighbors = { { ip = "192.168.1.51", mac = "", state = "INCOMPLETE", online = false } },
	now = NOW,
})
T.eq(#ghost_static, 1, "incomplete + static stays")
T.eq(ghost_static[1].leased, true, "static ghost leased")
T.eq(ghost_static[1].online, false, "static ghost offline")

T.section("name priority / MAC fallback")
local named = devices.merge({
	leases = { { ip = "192.168.1.70", mac = "", name = "lease-name", expires = 0 } },
	static_hosts = { { ip = "192.168.1.70", mac = "02:00:00:00:00:70", name = "static-name" } },
	neighbors = { { ip = "192.168.1.70", mac = "02:00:00:00:00:71", state = "REACHABLE", online = true } },
	now = NOW,
})
T.eq(named[1].name, "static-name", "static name preferred over lease name")
T.eq(named[1].mac, "02:00:00:00:00:70", "static MAC used if lease MAC missing")
local named2 = devices.merge({
	leases = { { ip = "192.168.1.71", mac = "02:00:00:00:00:72", name = "lease-name", expires = 0 } },
	static_hosts = { { ip = "192.168.1.71", mac = "", name = "" } },
	now = NOW,
})
T.eq(named2[1].name, "lease-name", "lease name used when static name empty")

T.section("empty inputs")
local empty = devices.merge({ now = NOW })
T.eq(#empty, 0, "no inputs -> empty list")
local only_other = devices.merge({
	leases = { { ip = "10.0.0.1", mac = "", name = "x", expires = 0 } },
	neighbors = { { ip = "192.168.2.5", mac = "", state = "REACHABLE", online = true } },
	addresses = { { iface = "lo", ip = "127.0.0.1", prefix = 8 } },
	now = NOW,
})
T.eq(#only_other, 0, "non-192.168.1.x sources ignored")

T.section("scan() plumbing with injected text")
local scanned = devices.scan({
	state = state,
	lan_iface = "br-lan",
	leases_text = fixture("dhcp.leases"),
	uci_text = fixture("uci_dhcp.txt"),
	neigh_text = fixture("neighbors.txt"),
	addr_text = fixture("ip_addr_output.txt"),
	hostname = "iStoreOS",
	now = NOW,
})
T.eq(#scanned, #list, "injected scan matches merge count")
local scanned_ips = {}
for _, d in ipairs(scanned) do scanned_ips[d.ip] = true end
T.truthy(scanned_ips["192.168.1.161"], "scan includes .161")
T.truthy(scanned_ips["192.168.1.252"], "scan includes self .252")
T.truthy(not scanned_ips["192.168.1.107"], "scan excludes ghost")

T.finish("test_devices")
