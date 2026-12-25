#!/usr/bin/env lua
-- Render deterministic nft fixtures for shell tests.
-- Usage: lua render_fixture.lua <libdir> <outfile> <one|two>
local libdir = arg[1] or error("libdir missing")
local outfile = arg[2] or error("outfile missing")
local mode = arg[3] or "one"
package.path = libdir .. "/?.lua;" .. package.path

local rules = require "rules"

local state
if mode == "one" then
	state = {
		version = 1,
		updated_at = "2026-12-25T15:00:00+08:00",
		devices = {
			["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
		},
	}
elseif mode == "zero" then
	state = {
		version = 1,
		updated_at = "2026-12-25T15:00:00+08:00",
		devices = {
			["192.168.1.161"] = { alias = "10.10.10.128", enabled = false },
		},
	}
else
	state = {
		version = 1,
		updated_at = "2026-12-25T15:00:00+08:00",
		devices = {
			["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
			["192.168.1.78"] = { alias = "10.10.10.130", enabled = true },
			["192.168.1.173"] = { alias = "10.10.10.129", enabled = false },
		},
	}
end

local script, entries = rules.render(state, {
	lan_iface = "br-lan",
	uplink_iface = "eth0",
	snat_ip = "192.168.1.252",
	pool_start = "10.10.10.128",
	pool_end = "10.10.10.251",
})
if not script then
	io.stderr:write("render failed: " .. tostring(entries) .. "\n")
	os.exit(1)
end
local f = assert(io.open(outfile, "wb"))
f:write(script)
f:close()
local aliases = {}
for _, e in ipairs(entries) do
	aliases[#aliases + 1] = e.alias
end
io.write(table.concat(aliases, " "), "\n")
os.exit(0)
