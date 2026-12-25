#!/usr/bin/env lua
-- Tests for state.lua: load/save schema, permissions, atomic write, corrupt
-- file errors, alias retention, and cross-process lock behaviour.
local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")) or "."
local LIBDIR = os.getenv("DEVPORTAL_LIB_DIR") or error("DEVPORTAL_LIB_DIR not set")
local WORK = os.getenv("DEVPORTAL_WORK") or error("DEVPORTAL_WORK not set")
package.path = LIBDIR .. "/?.lua;" .. package.path

local T = dofile(HERE .. "/tests.lua")
local util = require "util"
local state = require "state"
local nixio = require "nixio"
local jsonc = require "luci.jsonc"

local STATE_PATH = os.getenv("DEVPORTAL_STATE")
local LOCK_PATH = os.getenv("DEVPORTAL_LOCK")
assert(STATE_PATH and LOCK_PATH, "DEVPORTAL_STATE / DEVPORTAL_LOCK must be set by run-tests.sh")

local function read(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local d = f:read("*a")
	f:close()
	return d
end

local function write(path, data)
	local f = assert(io.open(path, "wb"))
	f:write(data)
	f:close()
end

local function stat_mode(path)
	local p = io.popen("stat -c '%a' " .. util.sh_quote(path) .. " 2>/dev/null")
	local out = p:read("*a") or ""
	p:close()
	return util.trim(out)
end

local function count_tmp_files(dir)
	local p = io.popen("ls -1 " .. util.sh_quote(dir) .. " 2>/dev/null")
	local out = p:read("*a") or ""
	p:close()
	local n = 0
	for line in out:gmatch("[^\r\n]+") do
		if line:find(".tmp.") then
			n = n + 1
		end
	end
	return n
end

T.section("missing state -> empty default, no file created")
os.remove(STATE_PATH)
local st, err = state.load()
T.truthy(st, "load missing returns table")
T.eq(err, nil, "no error for missing file")
T.eq(st.version, 1, "default version")
T.eq(st.updated_at, "", "default updated_at empty")
T.eq(next(st.devices), nil, "default devices empty")
T.eq(util.file_exists(STATE_PATH), false, "load does not create state file")

T.section("save/load roundtrip + permissions")
local now = 1798220000
local input = {
	version = 1,
	updated_at = util.iso8601(now),
	devices = {
		["192.168.1.161"] = { alias = "10.10.10.128", enabled = true },
		["192.168.1.173"] = { alias = "10.10.10.129", enabled = false },
	},
}
local ok, serr = state.save(input)
T.eq(ok, true, "save ok: " .. tostring(serr))
T.eq(util.file_exists(STATE_PATH), true, "state file exists")
T.eq(stat_mode(STATE_PATH), "600", "state file mode 0600")
T.eq(stat_mode(state.dir_of(STATE_PATH)), "700", "state dir mode 0700")
local raw = read(STATE_PATH)
T.contains(raw, '"version":1', "raw has version")
T.contains(raw, '"devices":{', "raw devices object")
T.contains(raw, '"192.168.1.161":{"alias":"10.10.10.128","enabled":true}', "raw entry shape")
T.eq(count_tmp_files(state.dir_of(STATE_PATH)), 0, "no temp files left")

local st2, err2 = state.load()
T.eq(err2, nil, "reload no error")
T.eq(st2.version, 1, "reloaded version")
T.eq(st2.updated_at, input.updated_at, "updated_at roundtrip")
T.eq(st2.devices["192.168.1.161"].alias, "10.10.10.128", "alias roundtrip")
T.eq(st2.devices["192.168.1.161"].enabled, true, "enabled true roundtrip")
T.eq(st2.devices["192.168.1.173"].alias, "10.10.10.129", "disabled alias retained")
T.eq(st2.devices["192.168.1.173"].enabled, false, "disabled false roundtrip")

T.section("empty devices encoded as JSON object")
local fresh = { version = 1, updated_at = util.iso8601(now), devices = {} }
T.eq(state.save(fresh), true, "save empty state")
local raw_empty = read(STATE_PATH)
T.contains(raw_empty, '"devices":{}', "empty devices must be {} not []")
local parsed_empty = jsonc.parse(raw_empty)
T.eq(type(parsed_empty), "table", "empty state remains valid JSON")
T.eq(next(parsed_empty.devices), nil, "parsed empty devices")
local reloaded_empty = state.load()
T.eq(next(reloaded_empty.devices), nil, "reload empty state")

T.section("alias retained when toggled off")
T.eq(state.save(input), true, "restore input before retention test")
local s3 = state.load()
s3.devices["192.168.1.161"].enabled = false
T.eq(state.save(s3), true, "save disabled")
local s4 = state.load()
T.eq(s4.devices["192.168.1.161"].alias, "10.10.10.128", "alias kept after disable")
T.eq(s4.devices["192.168.1.161"].enabled, false, "enabled false after disable")
s4.devices["192.168.1.161"].enabled = true
T.eq(state.save(s4), true, "re-enable save")
T.eq(state.load().devices["192.168.1.161"].alias, "10.10.10.128", "same alias reused on re-enable")

T.section("corrupt state -> readable error, file untouched")
local corrupt = '{"version":1,"devices":{"192.168.1.1":{"alias":'
write(STATE_PATH, corrupt)
local cst, cerr = state.load()
T.eq(cst, nil, "corrupt load returns nil")
T.truthy(cerr, "corrupt load has error")
T.contains(cerr, "状态文件损坏", "corrupt error readable")
T.eq(read(STATE_PATH), corrupt, "corrupt state file not modified by load")
T.eq(util.file_exists(STATE_PATH), true, "corrupt state file kept")

write(STATE_PATH, "")
local est, eerr = state.load()
T.eq(est, nil, "empty file nil")
T.contains(eerr, "状态文件损坏", "empty file error")

T.section("schema validation errors")
write(STATE_PATH, '{"version":2,"devices":{}}')
local vst, verr = state.load()
T.eq(vst, nil, "wrong version nil")
T.contains(verr, "version", "wrong version error")

write(STATE_PATH, '{"version":1,"devices":{"192.168.1.1":{"alias":"10.10.10.252","enabled":true}}}')
local rst, rerr = state.load()
T.eq(rst, nil, "fixed alias rejected")
T.contains(rerr, "alias", "fixed alias error mentions alias")

write(STATE_PATH, '{"version":1,"devices":{"192.168.1.1":{"alias":"10.10.10.128","enabled":true},"192.168.1.2":{"alias":"10.10.10.128","enabled":false}}}')
local dst, derr = state.load()
T.eq(dst, nil, "duplicate alias rejected")
T.contains(derr, "同时被", "duplicate alias error")

write(STATE_PATH, '{"version":1,"devices":{"192.168.1.252":{"alias":"10.10.10.128","enabled":true}}}')
local selfst, selferr = state.load()
T.eq(selfst, nil, "self ip state rejected")
T.contains(selferr, "iStoreOS", "self ip error")

write(STATE_PATH, '{"version":1,"devices":{"192.168.1.5":{"alias":"10.10.10.128","enabled":"yes"}}}')
local bst, berr = state.load()
T.eq(bst, nil, "non-boolean enabled rejected")
T.contains(berr, "enabled", "enabled error")

write(STATE_PATH, '{"version":1,"devices":{"192.168.1.5":{"alias":"10.10.10.128","enabled":true},"192.168.2.5":{"alias":"10.10.10.129","enabled":true}}}')
local ost, oerr = state.load()
T.eq(ost, nil, "out-of-lan state rejected")
T.contains(oerr, "192.168.2.5", "out-of-lan error mentions ip")

-- restore a clean state for the lock tests
T.eq(state.save(input), true, "restore clean state")

T.section("re-entrant lock inside this process")
T.eq(state.lock(2), true, "outer lock")
T.eq(state.lock(2), true, "nested lock")
local sok = state.save(input) -- save() takes the lock again (re-entrant)
T.eq(sok, true, "save inside lock")
state.unlock()
state.unlock()
T.eq(state.lock(2), true, "lock free after nested unlocks")
state.unlock()

T.section("cross-process lock timeout + release")
local ready = WORK .. "/hold_lock.ready"
os.remove(ready)
local helper = HERE .. "/helpers/hold_lock.lua"
local cmd = string.format("lua %s %s %s 2.0 >/dev/null 2>&1 &",
	util.sh_quote(helper), util.sh_quote(LIBDIR), util.sh_quote(ready))
local ret = os.execute(cmd)
T.truthy(ret == 0 or ret == true, "spawn lock holder")
local waited = 0
while not util.file_exists(ready) and waited < 40 do
	nixio.nanosleep(0, 50000000)
	waited = waited + 1
end
T.eq(util.file_exists(ready), true, "lock holder acquired lock")
local t0 = os.time()
local lok, lerr = state.lock(0.4)
local elapsed = os.time() - t0
T.eq(lok, nil, "second process cannot acquire held lock")
T.contains(tostring(lerr), "超时", "lock timeout error readable")
T.truthy(elapsed >= 1, "lock waiting actually blocked")
-- wait for holder to release (2s) then acquire
nixio.nanosleep(2, 400000000)
local lok2, lerr2 = state.lock(3)
T.eq(lok2, true, "lock acquirable after holder releases: " .. tostring(lerr2))
state.unlock()
os.remove(ready)

T.section("remove state file")
T.eq(state.save(input), true, "save before remove")
T.eq(state.remove(), true, "remove ok")
T.eq(util.file_exists(STATE_PATH), false, "state file removed")
T.eq(util.file_exists(state.dir_of(STATE_PATH)), true, "state dir kept")

T.finish("test_state")
