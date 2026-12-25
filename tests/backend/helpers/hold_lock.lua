#!/usr/bin/env lua
-- Test helper: acquire the devportal state lock, announce readiness, hold it for
-- N seconds, then release. Used by test_state.lua to prove cross-process
-- exclusion / timeout behaviour without touching any live config.
-- Usage: lua hold_lock.lua <libdir> <ready-file> <seconds>
local libdir = arg[1] or error("libdir missing")
local ready = arg[2] or error("ready file missing")
local hold = tonumber(arg[3]) or 1.5
package.path = libdir .. "/?.lua;" .. package.path

local state = require "state"
local ok, err = state.lock(5)
if not ok then
	io.stderr:write("hold_lock: " .. tostring(err) .. "\n")
	os.exit(1)
end
local f = io.open(ready, "w")
if f then
	f:write("ready\n")
	f:close()
end
local nixio = require "nixio"
nixio.nanosleep(math.floor(hold), 0)
state.unlock()
os.exit(0)
