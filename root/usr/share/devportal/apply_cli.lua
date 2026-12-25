#!/usr/bin/lua
-- luci-app-devportal: command-line entry point used by /etc/init.d/devportal
-- and useful for manual M1 verification over SSH.
--
--   apply_cli.lua apply-current            # boot: rebuild table + /32 from state
--   apply_cli.lua stop                     # stop/uninstall: remove table + pool /32
--   apply_cli.lua snapshot                 # print current snapshot as JSON
--   apply_cli.lua toggle <ip> <1|0> [alias] # bind/unbind a device (same as API)
--
-- Exit codes: 0 ok, 1 operation failed, 2 usage error, 3 JSON unavailable.
-- The script never bypasses core.lua: locking, validation and rollback are the
-- same code paths as the LuCI API.

local function script_dir()
	local src = debug.getinfo(1, "S").source
	if src and src:sub(1, 1) == "@" then
		return src:sub(2):match("^(.*)/[^/]+$")
	end
	return nil
end

local dir = script_dir()
if dir and not package.path:find(dir .. "/?.lua", 1, true) then
	package.path = dir .. "/?.lua;" .. package.path
end

local core = require "core"
local util = require "util"

local function usage()
	io.stderr:write(table.concat({
		"usage: apply_cli.lua <command> [args]",
		"  apply-current",
		"  stop",
		"  snapshot",
		"  toggle <ip> <1|0> [alias]",
		"",
	}, "\n"))
end

local function fail(msg)
	io.stderr:write("devportal: " .. tostring(msg) .. "\n")
	os.exit(1)
end

local function print_json(value)
	local ok, jsonc = pcall(require, "luci.jsonc")
	if not ok or type(jsonc) ~= "table" or type(jsonc.stringify) ~= "function" then
		io.stderr:write("devportal: luci.jsonc 不可用，无法输出 JSON\n")
		os.exit(3)
	end
	io.write(jsonc.stringify(value), "\n")
end

local cmd = arg[1]
if cmd == nil or cmd == "" or cmd == "-h" or cmd == "--help" then
	usage()
	os.exit(cmd == nil and 2 or 0)
end

if cmd == "apply-current" or cmd == "apply" then
	local ok, err, code = core.apply_current()
	if not ok then
		fail((err or "apply-current failed") .. (code and (" [" .. tostring(code) .. "]") or ""))
	end
	print("devportal: apply-current ok")
	os.exit(0)
elseif cmd == "stop" then
	local ok, err, code = core.stop()
	if not ok then
		fail((err or "stop failed") .. (code and (" [" .. tostring(code) .. "]") or ""))
	end
	print("devportal: stop ok")
	os.exit(0)
elseif cmd == "snapshot" or cmd == "status" then
	local snap, err, code = core.snapshot()
	if not snap then
		fail((err or "snapshot failed") .. (code and (" [" .. tostring(code) .. "]") or ""))
	end
	print_json(snap)
	os.exit(0)
elseif cmd == "toggle" then
	local ip = arg[2]
	local raw_enabled = arg[3]
	local alias = arg[4]
	if ip == nil or raw_enabled == nil then
		usage()
		os.exit(2)
	end
	local enabled = util.to_bool(raw_enabled)
	if enabled == nil then
		fail("enabled 参数应为 1/0（或 true/false）")
	end
	local result, err, code = core.toggle(ip, enabled, alias)
	if not result then
		fail((err or "toggle failed") .. (code and (" [" .. tostring(code) .. "]") or ""))
	end
	print_json(result)
	os.exit(0)
else
	usage()
	os.exit(2)
end
