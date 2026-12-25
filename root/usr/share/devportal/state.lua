-- luci-app-devportal: runtime state /etc/devportal/state.json.
--
-- Schema (version 1):
--   {
--     "version": 1,
--     "updated_at": "2026-12-25T14:00:00+08:00",
--     "devices": {
--       "192.168.1.161": { "alias": "10.10.10.128", "enabled": true }
--     }
--   }
--
-- Invariants:
--   * directory /etc/devportal is 0700, state.json is 0600;
--   * writes go to a same-directory temporary file, fsync, chmod, rename;
--   * all state mutations happen under an exclusive advisory lock
--     (/var/lock/devportal.lock, nixio fcntl lock; re-entrant per process);
--   * a corrupt file is never silently replaced: load() returns a readable
--     error and callers must refuse to apply half a ruleset.

local function ensure_path()
	local src = debug.getinfo(1, "S").source
	if src and src:sub(1, 1) == "@" then
		local dir = src:sub(2):match("^(.*)/[^/]+$")
		if dir and not package.path:find(dir .. "/?.lua", 1, true) then
			package.path = dir .. "/?.lua;" .. package.path
		end
	end
end
ensure_path()

local util = require "util"

local M = {}

M.DEFAULT_STATE_PATH = "/etc/devportal/state.json"
M.DEFAULT_STATE_DIR = "/etc/devportal"
M.DEFAULT_LOCK_PATH = "/var/lock/devportal.lock"
M.SCHEMA_VERSION = 1

local ok_nixio, nixio = pcall(require, "nixio")
if ok_nixio then
	pcall(require, "nixio.fs") -- populates nixio.fs table on iStoreOS
end
local ok_jsonc, jsonc = pcall(require, "luci.jsonc")

local function fs()
	if not ok_nixio then
		return nil
	end
	return nixio.fs or require("nixio.fs")
end

function M.state_path()
	return util.env("DEVPORTAL_STATE", M.DEFAULT_STATE_PATH)
end

function M.lock_path()
	return util.env("DEVPORTAL_LOCK", M.DEFAULT_LOCK_PATH)
end

function M.dir_of(path)
	path = path or M.state_path()
	return path:match("^(.*)/[^/]+$") or "."
end

function M.exists(path)
	path = path or M.state_path()
	if util.file_exists(path) then
		return true
	end
	local f = fs()
	if f then
		local ok, st = pcall(f.stat, path)
		if ok and st then
			return true
		end
	end
	return false
end

-- ---------------------------------------------------------------------------
-- Locking: nixio file:lock("tlock") uses POSIX fcntl locks, which are
-- per-process. Keep one open fd per process and a depth counter so nested
-- state operations (core.toggle -> state.save) are re-entrant and closing a
-- nested fd can never drop the outer lock.
-- ---------------------------------------------------------------------------

local lock_holder = { path = nil, file = nil, depth = 0 }

function M.lock(timeout)
	local f = fs()
	if not ok_nixio or not f then
		return nil, "缺少 nixio 模块，无法加锁保护状态文件"
	end
	local path = M.lock_path()
	if lock_holder.depth > 0 then
		if lock_holder.path ~= path then
			return nil, "内部错误：当前进程已持有另一把状态锁"
		end
		lock_holder.depth = lock_holder.depth + 1
		return true
	end

	local dir = path:match("^(.*)/[^/]+$") or "."
	local exists = f.stat(dir)
	if not exists then
		local mk, mkerr = f.mkdirr(dir, "0700")
		if not mk then
			return nil, "无法创建锁目录 " .. dir .. "：" .. tostring(mkerr)
		end
	end

	local file, oerr = nixio.open(path, "a+", "0600")
	if not file then
		return nil, "无法打开锁文件 " .. path .. "：" .. tostring(oerr)
	end

	timeout = tonumber(timeout) or 15
	local deadline = os.time() + timeout
	local acquired = false
	local last_err = nil
	while true do
		local ok, lerr = file:lock("tlock")
		if ok then
			acquired = true
			break
		end
		last_err = lerr
		-- EAGAIN (11) / EWOULDBLOCK means another process holds the lock.
		local es = tostring(lerr or ""):lower()
		if lerr ~= nil and tostring(lerr) ~= "11" and not es:find("block") and not es:find("again") then
			break
		end
		if os.time() >= deadline then
			break
		end
		if nixio.nanosleep then
			-- nixio.nanosleep(seconds, nanoseconds): integer args only.
			nixio.nanosleep(0, 50000000)
		else
			os.execute("sleep 1")
		end
	end

	if not acquired then
		file:close()
		if last_err ~= nil and tostring(last_err) ~= "11"
			and not tostring(last_err):lower():find("block")
			and not tostring(last_err):lower():find("again") then
			return nil, "无法获取状态锁（" .. path .. "）：" .. tostring(last_err)
		end
		return nil, "等待状态锁超时（" .. path .. "），可能有其他操作正在进行，请稍后重试"
	end

	lock_holder.path = path
	lock_holder.file = file
	lock_holder.depth = 1
	return true
end

function M.unlock()
	if lock_holder.depth <= 0 then
		return true
	end
	lock_holder.depth = lock_holder.depth - 1
	if lock_holder.depth > 0 then
		return true
	end
	local file = lock_holder.file
	lock_holder.file = nil
	lock_holder.path = nil
	if file then
		pcall(function()
			file:lock("ulock")
		end)
		pcall(function()
			file:close()
		end)
	end
	return true
end

-- Run fn while holding the state lock; returns fn's return values (errors are
-- re-raised after releasing the lock).
function M.with_lock(fn, timeout)
	local ok, err = M.lock(timeout)
	if not ok then
		return nil, err
	end
	local packed = util.pack(pcall(fn))
	M.unlock()
	if not packed[1] then
		error(packed[2], 0)
	end
	return util.unpack(packed, 2, packed.n)
end

-- ---------------------------------------------------------------------------
-- Defaults / validation / JSON encoding
-- ---------------------------------------------------------------------------

function M.default_state()
	return { version = M.SCHEMA_VERSION, updated_at = "", devices = {} }
end

local function is_valid_alias(alias)
	if not util.is_ipv4(alias) then
		return false
	end
	if util.ip_prefix24(alias) ~= "10.10.10" then
		return false
	end
	local last = tonumber(alias:match("^10%.10%.10%.(%d+)$") or "")
	-- .0/.255 and fixed .252-.254 are never valid aliases.
	return last ~= nil and last >= 1 and last <= 251
end

-- Validate a parsed state table. Returns the normalised state or nil, err.
function M.validate_state(data)
	if type(data) ~= "table" then
		return nil, "顶层不是 JSON 对象"
	end
	if data.version ~= M.SCHEMA_VERSION then
		return nil, "不支持的 version=" .. tostring(data.version) .. "（应为 " .. tostring(M.SCHEMA_VERSION) .. "）"
	end
	if data.updated_at ~= nil and type(data.updated_at) ~= "string" then
		return nil, "updated_at 不是字符串"
	end
	if data.devices ~= nil and type(data.devices) ~= "table" then
		return nil, "devices 不是对象"
	end
	local devices = data.devices or {}
	local seen_alias = {}
	for ip, entry in pairs(devices) do
		if type(ip) ~= "string" or not util.is_ipv4(ip) then
			return nil, "devices 含非法 IP 键：" .. tostring(ip)
		end
		if not util.is_lan_host(ip) then
			return nil, "设备地址 " .. ip .. " 不在 192.168.1.1–254 范围内"
		end
		if ip == "192.168.1.252" then
			return nil, "设备地址 192.168.1.252 是 iStoreOS 自身，不能出现在绑定状态中"
		end
		if type(entry) ~= "table" then
			return nil, "设备 " .. ip .. " 的条目不是对象"
		end
		if type(entry.alias) ~= "string" or not is_valid_alias(entry.alias) then
			return nil, "设备 " .. ip .. " 的 alias 非法：" .. tostring(entry.alias)
		end
		if type(entry.enabled) ~= "boolean" then
			return nil, "设备 " .. ip .. " 的 enabled 不是布尔值"
		end
		if seen_alias[entry.alias] then
			return nil, "别名 " .. entry.alias .. " 同时被 " .. seen_alias[entry.alias] .. " 与 " .. ip .. " 占用"
		end
		seen_alias[entry.alias] = ip
	end
	return {
		version = M.SCHEMA_VERSION,
		updated_at = data.updated_at or "",
		devices = devices,
	}
end

local function json_escape(s)
	s = tostring(s or "")
	return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
		if c == '"' then
			return '\\"'
		elseif c == "\\" then
			return "\\\\"
		elseif c == "\n" then
			return "\\n"
		elseif c == "\r" then
			return "\\r"
		elseif c == "\t" then
			return "\\t"
		end
		return string.format("\\u%04x", c:byte())
	end) .. '"'
end

-- Deterministic JSON encoder used for state.json. luci.jsonc encodes an empty
-- Lua table as `[]`, but `"devices": {}` must stay a JSON object even when no
-- device has ever been bound, so state.json does not go through jsonc.
function M.encode_state(st)
	st = st or M.default_state()
	local ips = {}
	for ip in pairs(st.devices or {}) do
		ips[#ips + 1] = ip
	end
	table.sort(ips, function(a, b)
		return (util.ip_to_int(a) or 0) < (util.ip_to_int(b) or 0)
	end)
	local parts = {
		'{"version":' .. tostring(M.SCHEMA_VERSION),
		',"updated_at":' .. json_escape(st.updated_at or ""),
		',"devices":{',
	}
	for i, ip in ipairs(ips) do
		local e = st.devices[ip] or {}
		if i > 1 then
			parts[#parts + 1] = ","
		end
		parts[#parts + 1] = json_escape(ip) .. ':{"alias":' .. json_escape(e.alias or "")
			.. ',"enabled":' .. (e.enabled and "true" or "false") .. "}"
	end
	parts[#parts + 1] = "}}"
	return table.concat(parts)
end

-- ---------------------------------------------------------------------------
-- Load / save
-- ---------------------------------------------------------------------------

-- Returns state table on success (an absent file yields an empty state, not an
-- error) or nil, readable_err, "state".
function M.load(path)
	path = path or M.state_path()
	local raw, rerr = util.read_file(path)
	if raw == nil then
		if not M.exists(path) then
			return M.default_state(), nil, "missing"
		end
		return nil, "无法读取状态文件 " .. path .. "：" .. tostring(rerr), "state"
	end
	if util.trim(raw) == "" then
		return nil, "状态文件损坏（" .. path .. "）：文件为空", "state"
	end
	if not ok_jsonc or type(jsonc.parse) ~= "function" then
		return nil, "缺少 luci.jsonc 模块，无法解析状态文件 " .. path, "state"
	end
	local ok, data, perr = pcall(jsonc.parse, raw)
	if not ok then
		return nil, "状态文件损坏（" .. path .. "）：" .. tostring(data), "state"
	end
	if data == nil then
		return nil, "状态文件损坏（" .. path .. "）：JSON 解析失败：" .. tostring(perr), "state"
	end
	local st, verr = M.validate_state(data)
	if not st then
		return nil, "状态文件损坏（" .. path .. "）：" .. tostring(verr), "state"
	end
	return st, nil
end

local function ensure_state_dir(path)
	local f = fs()
	if not f then
		return nil, "缺少 nixio 模块，无法创建状态目录"
	end
	local dir = M.dir_of(path)
	local st = f.stat(dir)
	if not st then
		local ok, err = f.mkdirr(dir, "0700")
		if not ok then
			return nil, "无法创建状态目录 " .. dir .. "：" .. tostring(err)
		end
		pcall(f.chmod, dir, "0700")
	else
		-- Tighten the directory that actually holds state.json. Never chmod an
		-- arbitrary parent such as /tmp (tests override DEVPORTAL_STATE).
		if dir == M.DEFAULT_STATE_DIR then
			pcall(f.chmod, dir, "0700")
		end
	end
	return dir
end

-- Atomically write state.json. Takes the state lock (re-entrant if the caller
-- already holds it). Returns true or nil, readable_err.
function M.save(st, opts)
	opts = opts or {}
	if type(st) ~= "table" then
		return nil, "内部错误：状态不是 table"
	end
	local ok, lerr = M.lock(opts.timeout)
	if not ok then
		return nil, lerr
	end
	local res_ok, res_err = M.save_locked(st, opts)
	M.unlock()
	return res_ok, res_err
end

-- Same as save(), caller must already hold the lock (still safe because the
-- lock is re-entrant; kept separate for clarity).
function M.save_locked(st, opts)
	opts = opts or {}
	local f = fs()
	if not ok_nixio or not f then
		return nil, "缺少 nixio 模块，无法安全写入状态文件"
	end
	local path = opts.path or M.state_path()
	local dir, derr = ensure_state_dir(path)
	if not dir then
		return nil, derr
	end

	local normalised, verr = M.validate_state(st)
	if not normalised then
		return nil, "内部错误：拒绝写入非法状态：" .. tostring(verr)
	end
	if normalised.updated_at == "" then
		normalised.updated_at = util.iso8601(os.time())
	end
	local payload = M.encode_state(normalised) .. "\n"

	local pid = (nixio.getpid and nixio.getpid()) or 0
	local tmp = string.format("%s.tmp.%s.%d.%d", path, tostring(pid), os.time(),
		math.random(100000, 999999))
	local file, oerr = nixio.open(tmp, "w", "0600")
	if not file then
		return nil, "无法创建状态临时文件 " .. tmp .. "：" .. tostring(oerr)
	end
	local ok_write, werr = file:write(payload)
	if ok_write == nil or ok_write == false then
		file:close()
		os.remove(tmp)
		return nil, "写入状态临时文件失败：" .. tostring(werr)
	end
	pcall(function()
		file:sync()
	end)
	file:close()

	local cok, cerr = f.chmod(tmp, "0600")
	if not cok then
		os.remove(tmp)
		return nil, "无法设置状态文件权限：" .. tostring(cerr)
	end
	local rok, rerr = f.rename(tmp, path)
	if not rok then
		os.remove(tmp)
		return nil, "无法替换状态文件 " .. path .. "：" .. tostring(rerr)
	end
	pcall(f.chmod, path, "0600")
	return true
end

-- Remove the state file (used when rolling back a toggle that created it).
function M.remove(path)
	path = path or M.state_path()
	if util.file_exists(path) then
		local ok, err = os.remove(path)
		if not ok then
			return nil, "无法删除状态文件 " .. path .. "：" .. tostring(err)
		end
	end
	return true
end

return M
