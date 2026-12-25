-- luci-app-devportal: small shared helpers (Lua 5.1 / OpenWrt, no external deps).
--
-- Every devportal module calls ensure_path() before requiring its siblings so
-- the code works both when LuCI requires "core" after adding
-- /usr/share/devportal/?.lua to package.path and when the CLI script is run
-- directly as `lua /usr/share/devportal/apply_cli.lua ...`.

local M = {}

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

-- ---------------------------------------------------------------------------
-- Strings / environment / files
-- ---------------------------------------------------------------------------

function M.trim(s)
	if type(s) ~= "string" then
		return ""
	end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Environment override used by tests and by `apply_cli.lua`; production LuCI
-- requests simply see the defaults.
function M.env(name, default)
	local v = os.getenv(name)
	if v == nil or v == "" then
		return default
	end
	return v
end

function M.read_file(path)
	if type(path) ~= "string" or path == "" then
		return nil, "路径为空"
	end
	local f, err = io.open(path, "rb")
	if not f then
		return nil, tostring(err or ("无法打开 " .. path))
	end
	local data = f:read("*a")
	f:close()
	if data == nil then
		return nil, "读取失败：" .. path
	end
	return data
end

function M.file_exists(path)
	if type(path) ~= "string" or path == "" then
		return false
	end
	local f = io.open(path, "rb")
	if f then
		f:close()
		return true
	end
	return false
end

-- Quote a value for /bin/sh (single quotes, embedded quotes escaped).
function M.sh_quote(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- Run a command and return only stdout (stderr discarded). Used for read-only
-- discovery calls: `uci show dhcp`, `ip -4 neigh ...`, `ip -4 -o addr show`.
function M.run(cmd)
	local p = io.popen(cmd .. " 2>/dev/null", "r")
	if not p then
		return ""
	end
	local out = p:read("*a") or ""
	p:close()
	return out
end

-- Run a command, capture combined stdout+stderr and its exit code.
-- Lua 5.1 / OpenWrt's io.popen close() does not report the child status, so the
-- status is smuggled through a trailing marker printed by the shell.
function M.run_capture(cmd)
	-- Run in a subshell so an `exit` inside the command only exits the
	-- subshell and the status marker is still printed.
	local wrapped = "( " .. cmd .. " ) 2>&1; echo \"__DEVPORTAL_RC__=$?\""
	local p = io.popen(wrapped, "r")
	if not p then
		return "", -1
	end
	local out = p:read("*a") or ""
	p:close()
	local code = out:match("__DEVPORTAL_RC__=(%d+)%s*$")
	if code then
		out = out:gsub("\n?__DEVPORTAL_RC__=%d+%s*$", "")
		return out, tonumber(code) or -1
	end
	return out, -1
end

function M.hostname()
	local raw = M.read_file("/proc/sys/kernel/hostname")
	if raw then
		raw = M.trim(raw)
		if raw ~= "" then
			return raw
		end
	end
	return "iStoreOS"
end

-- ---------------------------------------------------------------------------
-- IPv4 helpers (strict dotted quad, no leading zeros)
-- ---------------------------------------------------------------------------

function M.is_ipv4(s)
	if type(s) ~= "string" then
		return false
	end
	local a, b, c, d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	if not a then
		return false
	end
	for _, part in ipairs({ a, b, c, d }) do
		if #part > 3 or (#part > 1 and part:sub(1, 1) == "0") then
			return false
		end
		local n = tonumber(part)
		if not n or n < 0 or n > 255 then
			return false
		end
	end
	return true
end

function M.ip_to_int(s)
	if not M.is_ipv4(s) then
		return nil
	end
	local a, b, c, d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	return tonumber(a) * 16777216 + tonumber(b) * 65536 + tonumber(c) * 256 + tonumber(d)
end

function M.int_to_ip(n)
	n = tonumber(n)
	if not n then
		return nil
	end
	n = math.floor(n)
	local a = math.floor(n / 16777216) % 256
	local b = math.floor(n / 65536) % 256
	local c = math.floor(n / 256) % 256
	local d = n % 256
	return string.format("%d.%d.%d.%d", a, b, c, d)
end

function M.ip_prefix24(ip)
	if not M.is_ipv4(ip) then
		return nil
	end
	return ip:match("^(%d+%.%d+%.%d+)%.")
end

local LAN_FIRST = M.ip_to_int("192.168.1.1")
local LAN_LAST = M.ip_to_int("192.168.1.254")
local MGMT_FIRST = M.ip_to_int("10.10.10.1")
local MGMT_LAST = M.ip_to_int("10.10.10.254")

-- A bindable-target candidate: 192.168.1.1-254 (.0/.255 excluded).
-- This only checks the range; core additionally rejects iStoreOS itself.
function M.is_lan_host(ip)
	local n = M.ip_to_int(ip)
	return n ~= nil and n >= LAN_FIRST and n <= LAN_LAST
end

-- An address in 10.10.10.0/24 (excluding network/broadcast).
function M.is_mgmt_host(ip)
	local n = M.ip_to_int(ip)
	return n ~= nil and n >= MGMT_FIRST and n <= MGMT_LAST
end

-- ---------------------------------------------------------------------------
-- Time
-- ---------------------------------------------------------------------------

function M.now()
	return os.time()
end

-- ISO-8601 local time with numeric offset, e.g. 2026-12-25T14:00:00+08:00.
function M.iso8601(t)
	t = t or os.time()
	local d = os.date("%Y-%m-%dT%H:%M:%S%z", t)
	local base, sign, hh, mm = d:match("^(.-)([+-])(%d%d):?(%d%d)$")
	if base then
		return base .. sign .. hh .. ":" .. mm
	end
	-- Fallback for libc builds where %z expands to nothing.
	local lt = os.date("*t", t)
	local ut = os.date("!*t", t)
	local off = os.difftime(os.time(lt), os.time(ut))
	local abs = off
	if abs < 0 then
		abs = -abs
	end
	return string.format("%s%s%02d:%02d", os.date("%Y-%m-%dT%H:%M:%S", t),
		off < 0 and "-" or "+", math.floor(abs / 3600), math.floor((abs % 3600) / 60))
end

-- ---------------------------------------------------------------------------
-- Booleans / tables
-- ---------------------------------------------------------------------------

function M.to_bool(v)
	if v == true or v == 1 or v == "1" or v == "true" or v == "on" or v == "yes" then
		return true
	end
	if v == false or v == 0 or v == "0" or v == "false" or v == "off" or v == "no" then
		return false
	end
	return nil
end

function M.copy(v)
	if type(v) ~= "table" then
		return v
	end
	local out = {}
	for k, val in pairs(v) do
		out[k] = M.copy(val)
	end
	return out
end

function M.pack(...)
	return { n = select("#", ...), ... }
end

function M.unpack(t, i, j)
	return unpack(t, i or 1, j or t.n or #t)
end

-- ---------------------------------------------------------------------------
-- UCI text helpers (used to parse /etc/config/devportal and `uci show dhcp`)
-- ---------------------------------------------------------------------------

-- Decode one UCI option value as printed in a config file or by `uci show`.
-- UCI single-quoted strings escape ' as '\'' ; double-quoted strings escape \ and ".
function M.uci_unquote(raw)
	raw = M.trim(raw)
	if raw == "" then
		return ""
	end
	if raw:sub(1, 1) == "'" and raw:sub(-1) == "'" and #raw >= 2 then
		local s = raw:sub(2, -2)
		s = s:gsub("'\\''", "'")
		return s
	end
	if raw:sub(1, 1) == '"' and raw:sub(-1) == '"' and #raw >= 2 then
		local s = raw:sub(2, -2)
		s = s:gsub("\\\"", '"')
		s = s:gsub("\\\\", "\\")
		return s
	end
	return raw
end

-- Parse a UCI config file into a list of sections:
--   { type = "devportal", name = "main", options = { ... }, lists = { ... } }
function M.parse_uci_config(text)
	local sections = {}
	local current = nil
	for rawline in tostring(text or ""):gmatch("[^\r\n]+") do
		local line = M.trim(rawline)
		if line ~= "" and line:sub(1, 1) ~= "#" then
			local typ, rest = line:match("^config%s+(%S+)%s*(.*)$")
			if typ then
				local name = nil
				local r = M.trim(rest)
				if r ~= "" then
					name = M.uci_unquote(r)
					if name == "" then
						name = nil
					end
				end
				current = { type = typ, name = name, options = {}, lists = {} }
				sections[#sections + 1] = current
			else
				local key, raw = line:match("^option%s+(%S+)%s+(.+)$")
				if key and current then
					current.options[key] = M.uci_unquote(raw)
				else
					local lkey, lraw = line:match("^list%s+(%S+)%s+(.+)$")
					if lkey and current then
						current.lists[lkey] = current.lists[lkey] or {}
						table.insert(current.lists[lkey], M.uci_unquote(lraw))
					end
				end
			end
		end
	end
	return sections
end

-- ---------------------------------------------------------------------------
-- Logging (best effort; tests set DEVPORTAL_LOG=0)
-- ---------------------------------------------------------------------------

function M.log(msg)
	if M.env("DEVPORTAL_LOG", "1") == "0" then
		return
	end
	pcall(function()
		os.execute("logger -t devportal -p daemon.err " .. M.sh_quote(tostring(msg)) .. " >/dev/null 2>&1")
	end)
end

return M
