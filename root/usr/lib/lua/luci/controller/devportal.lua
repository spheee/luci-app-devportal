--[[
luci-app-devportal - LuCI controller (same-origin JSON API)

Routes (admin session required through the LuCI "admin" root node):
  GET  /cgi-bin/luci/admin/services/devportal/api/status
  POST /cgi-bin/luci/admin/services/devportal/api/toggle

Both endpoints are registered from this legacy Lua controller while the page
itself is a modern LuCI JS view declared in
/usr/share/luci/menu.d/luci-app-devportal.json (admin/services/devportal).

CSRF
----
The page is served by LuCI 25.100 (ucode dispatcher); the session token is
exposed to the view as L.env.token (header.ut sets token = ctx.authtoken).
Every POST carries that token in the JSON body field "token" (the path used
by the JS view; uhttpd's CGI bridge does not expose custom X-* headers to
CGI scripts). A "token" form field and the older X-LuCI-Token header are also
accepted for compatibility. The token is compared against
luci.dispatcher.context.authtoken (legacy: .token). When no session token is
available the request is rejected - there is no "accept anything" fallback.

All business logic lives in /usr/share/devportal/{core,state,devices,rules}.lua;
this file is only HTTP transport, parameter validation and error mapping.
]]

module("luci.controller.devportal", package.seeall)

local DEVPORTAL_DIR = "/usr/share/devportal"
local DEVPORTAL_PATH = DEVPORTAL_DIR .. "/?.lua;" .. DEVPORTAL_DIR .. "/?/init.lua"

local function setup_package_path()
	if not package.path:find(DEVPORTAL_DIR .. "/?.lua", 1, true) then
		package.path = DEVPORTAL_PATH .. ";" .. package.path
	end
end

local function jsonc_module()
	local ok, jsonc = pcall(require, "luci.jsonc")
	if ok and type(jsonc) == "table" then
		return jsonc
	end
	return nil
end

local function write_json(payload, status)
	local http = require "luci.http"
	if status then
		http.status(status)
	end
	http.header("Cache-Control", "no-store, no-cache, must-revalidate")
	http.header("Pragma", "no-cache")
	http.prepare_content("application/json")
	local jsonc = jsonc_module()
	if jsonc then
		http.write(jsonc.stringify(payload))
	else
		-- Extremely unlikely on iStoreOS (luci-lib-jsonc is a dependency),
		-- but never emit an empty body when we cannot serialise.
		http.write('{"ok":false,"error":"luci.jsonc 不可用，无法编码 JSON 响应","code":"internal"}')
	end
end

local function fail(status, message, code)
	write_json({ ok = false, error = message or "请求失败", code = code or "error" }, status)
end

-- Normalise a Lua error into a single readable line for the API response.
local function clean_error(err)
	local msg = tostring(err or "")
	msg = msg:match("^[^\n]*") or msg
	if #msg > 500 then
		msg = msg:sub(1, 500) .. "…"
	end
	return msg
end

-- ---------------------------------------------------------------------------
-- Backend loading
-- ---------------------------------------------------------------------------

local function load_core()
	setup_package_path()
	local ok, mod = pcall(require, "core")
	if not ok then
		return nil, "无法加载后端模块 /usr/share/devportal/core.lua: " .. clean_error(mod)
	end
	if type(mod) ~= "table" then
		return nil, "后端模块 core.lua 返回值无效（应为 table）"
	end
	if type(mod.snapshot) ~= "function" or type(mod.toggle) ~= "function" then
		return nil, "后端模块 core.lua 缺少 snapshot()/toggle() 接口"
	end
	return mod
end

-- Map backend error codes (see task-1 / core.lua) to HTTP status codes.
local function status_for_code(code)
	code = tostring(code or "")
	if code == "invalid" then
		return 400
	elseif code == "conflict" or code == "disabled" then
		return 409
	elseif code == "apply_failed" or code == "state" or code == "config" or code == "internal" then
		return 500
	end
	return 500
end

local function default_error_for_code(code)
	code = tostring(code or "")
	if code == "invalid" then
		return "参数不合法"
	elseif code == "conflict" then
		return "别名冲突或地址池已耗尽"
	elseif code == "disabled" then
		return "插件总开关已关闭，请先在 /etc/config/devportal 中启用"
	elseif code == "apply_failed" then
		return "应用网络规则失败，已回滚状态"
	elseif code == "state" then
		return "读写状态文件失败"
	elseif code == "config" then
		return "读取或校验配置失败"
	end
	return "操作失败"
end

-- ---------------------------------------------------------------------------
-- CSRF helpers
-- ---------------------------------------------------------------------------

local function session_token()
	local tok = nil

	-- Preferred: the token exposed by the LuCI 25.100 ucode dispatcher as
	-- ctx.authtoken (header.ut passes it to the page as L.env.token).
	local ok, val = pcall(function()
		local disp = require "luci.dispatcher"
		local ctx = disp.context
		return ctx.authtoken or ctx.token
	end)
	if ok and type(val) == "string" and #val > 0 then
		return val
	end

	-- Fallback: read the raw runtime context table directly.
	local ok2, val2 = pcall(function()
		return _G.L.ctx.authtoken or _G.L.ctx.token
	end)
	if ok2 and type(val2) == "string" and #val2 > 0 then
		tok = val2
	end
	return tok
end

local function constant_time_equals(a, b)
	a = tostring(a or "")
	b = tostring(b or "")
	if #a ~= #b or #a == 0 then
		return false
	end
	local ok, bitlib = pcall(require, "bit")
	if not ok or type(bitlib) ~= "table" then
		return a == b
	end
	local diff = 0
	for i = 1, #a do
		diff = bitlib.bor(diff, bitlib.bxor(string.byte(a, i), string.byte(b, i)))
	end
	return diff == 0
end

-- Returns true when the POST carries a token matching the current session.
-- `body` is the already-parsed JSON request body (may be nil).
local function csrf_valid(body)
	local http = require "luci.http"

	local expected = session_token()
	if not expected then
		fail(403, "无法校验 CSRF 令牌：当前会话没有可用的安全令牌，请重新登录 LuCI 后再试", "csrf")
		return false
	end

	local provided = http.getenv("HTTP_X_LUCI_TOKEN")
	if not provided or provided == "" then
		provided = http.getenv("HTTP_X_CSRF_TOKEN")
	end
	if not provided or provided == "" then
		provided = http.formvalue("token")
	end
	if (not provided or provided == "") and type(body) == "table" then
		provided = body.token
	end

	if type(provided) ~= "string" or provided == "" then
		fail(403, "CSRF 校验失败：请求缺少 token（应放在 JSON body 的 token 字段）", "csrf")
		return false
	end
	if not constant_time_equals(provided, expected) then
		fail(403, "CSRF 校验失败：安全令牌不匹配，请刷新页面后重试", "csrf")
		return false
	end
	return true
end

-- ---------------------------------------------------------------------------
-- Request parsing / validation helpers
-- ---------------------------------------------------------------------------

local function request_method()
	local http = require "luci.http"
	return (http.getenv("REQUEST_METHOD") or "GET"):upper()
end

local function read_json_body()
	local http = require "luci.http"
	local raw = http.content() or ""
	if raw == "" then
		return nil, "empty"
	end
	local jsonc = jsonc_module()
	if not jsonc then
		return nil, "nojsonc"
	end
	local ok, parsed = pcall(jsonc.parse, raw)
	if not ok or type(parsed) ~= "table" then
		return nil, "invalid"
	end
	return parsed
end

local function trim(value)
	if type(value) ~= "string" then
		return nil
	end
	return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Strict dotted-quad IPv4, no leading zeros, each octet 0-255.
local function valid_ipv4(value)
	if type(value) ~= "string" then
		return false
	end
	local a, b, c, d = value:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	if not a then
		return false
	end
	for _, part in ipairs({ a, b, c, d }) do
		if #part > 1 and part:sub(1, 1) == "0" then
			return false
		end
		if #part > 3 or tonumber(part) > 255 then
			return false
		end
	end
	return true
end

-- A real LAN device that may be bound: 192.168.1.1-254, excluding .252
-- (iStoreOS itself, which already owns 10.10.10.252).
local function valid_target_ip(value)
	if not valid_ipv4(value) then
		return false, "IP 地址格式不合法，应为 IPv4 地址"
	end
	local last = tonumber(value:match("^192%.168%.1%.(%d+)$") or "")
	if not last or last < 1 or last > 254 then
		return false, "只允许绑定 192.168.1.1–254 网段内的设备地址"
	end
	if value == "192.168.1.252" then
		return false, "192.168.1.252 是 iStoreOS 自身，已有 10.10.10.252，不能绑定别名"
	end
	return true
end

-- Optional desired alias (pool bounds themselves are validated by core).
local function valid_alias(value)
	if not valid_ipv4(value) then
		return false, "10 段地址格式不合法，应为 IPv4 地址"
	end
	if not value:match("^10%.10%.10%.%d+$") then
		return false, "别名必须位于 10.10.10.0/24 网段内"
	end
	local last = tonumber(value:match("^10%.10%.10%.(%d+)$") or "")
	if last < 1 or last > 251 then
		return false, "别名必须位于 10.10.10.1–251 范围内（.252–.254 为系统保留地址）"
	end
	return true
end

local function parse_enabled(value)
	if type(value) == "boolean" then
		return value
	end
	if value == 1 or value == "1" or value == "true" then
		return true
	end
	if value == 0 or value == "0" or value == "false" then
		return false
	end
	return nil
end

-- ---------------------------------------------------------------------------
-- API: GET api/status
-- ---------------------------------------------------------------------------

function api_status()
	if request_method() ~= "GET" then
		local http = require "luci.http"
		http.header("Allow", "GET")
		fail(405, "该接口只接受 GET 请求", "method_not_allowed")
		return
	end

	local core, load_err = load_core()
	if not core then
		fail(500, load_err, "backend")
		return
	end

	local ok, snapshot, err, code = pcall(core.snapshot)
	if not ok then
		fail(500, "读取设备快照失败：" .. clean_error(snapshot), "backend")
		return
	end
	if type(snapshot) ~= "table" then
		code = code or "state"
		fail(status_for_code(code), err or default_error_for_code(code), code)
		return
	end

	write_json(snapshot)
end

-- ---------------------------------------------------------------------------
-- API: POST api/toggle
-- ---------------------------------------------------------------------------

function api_toggle()
	if request_method() ~= "POST" then
		local http = require "luci.http"
		http.header("Allow", "POST")
		fail(405, "该接口只接受 POST 请求", "method_not_allowed")
		return
	end

	local http = require "luci.http"
	local ctype = (http.getenv("CONTENT_TYPE") or ""):lower()
	local body, body_err = read_json_body()

	-- CSRF is checked before any business logic. The token normally comes
	-- from JSON body.token; a form field or (if a proxy passes it through)
	-- the X-LuCI-Token header are also accepted.
	if not csrf_valid(body) then
		return
	end

	if not ctype:match("^application/json") then
		fail(415, "请求体必须是 application/json", "invalid")
		return
	end
	if body_err == "empty" then
		fail(400, "请求体为空，应为 JSON：{\"ip\":\"192.168.1.x\",\"enabled\":true}", "invalid")
		return
	end
	if body_err == "nojsonc" then
		fail(500, "服务器缺少 luci.jsonc，无法解析 JSON 请求", "backend")
		return
	end
	if body_err or type(body) ~= "table" then
		fail(400, "请求体不是合法的 JSON 对象", "invalid")
		return
	end

	local ip = body.ip
	if type(ip) == "string" then
		ip = trim(ip)
	end
	if type(ip) ~= "string" or ip == "" then
		fail(400, "缺少必填参数 ip", "invalid")
		return
	end
	local ip_ok, ip_err = valid_target_ip(ip)
	if not ip_ok then
		fail(400, ip_err, "invalid")
		return
	end

	local enabled = parse_enabled(body.enabled)
	if enabled == nil then
		fail(400, "参数 enabled 必须为 true 或 false", "invalid")
		return
	end

	-- Optional desired alias. Only meaningful when enabling. The backend
	-- re-validates pool bounds, exclusivity and host /32 conflicts.
	local alias = nil
	if enabled and body.alias ~= nil then
		if type(body.alias) == "string" then
			alias = trim(body.alias)
		end
		if type(alias) ~= "string" or alias == "" then
			fail(400, "参数 alias 必须为 10.10.10.x 字符串", "invalid")
			return
		end
		local alias_ok, alias_err = valid_alias(alias)
		if not alias_ok then
			fail(400, alias_err, "invalid")
			return
		end
	end

	local core, load_err = load_core()
	if not core then
		fail(500, load_err, "backend")
		return
	end

	local ok, result, err, code
	if alias ~= nil then
		ok, result, err, code = pcall(core.toggle, ip, enabled, alias)
	else
		ok, result, err, code = pcall(core.toggle, ip, enabled)
	end

	if not ok then
		fail(500, "执行绑定操作失败：" .. clean_error(result), "backend")
		return
	end
	if type(result) ~= "table" then
		code = code or "apply_failed"
		fail(status_for_code(code), err or default_error_for_code(code), code)
		return
	end
	if result.ok == false then
		code = result.code or code or "apply_failed"
		fail(status_for_code(code), result.error or err or default_error_for_code(code), code)
		return
	end

	-- Backend returns a snapshot-shaped table (plus ip/alias/enabled/bound/
	-- changed/message and result.snapshot). luci.jsonc (json-c) emits null for
	-- any Lua table that is referenced twice, so serialising a duplicate
	-- "snapshot" reference is a hazard (older core.lua shared the child tables
	-- between the top level and result.snapshot). The top level already is the
	-- full snapshot; omit the duplicate copy and pass everything else through.
	local payload = {}
	for k, v in pairs(result) do
		if k ~= "snapshot" then
			payload[k] = v
		end
	end
	if type(payload.devices) ~= "table" and type(result.snapshot) == "table" then
		for k, v in pairs(result.snapshot) do
			if payload[k] == nil then
				payload[k] = v
			end
		end
	end
	payload.ok = true
	write_json(payload)
end

-- ---------------------------------------------------------------------------
-- LuCI dispatcher registration
-- ---------------------------------------------------------------------------

function index()
	setup_package_path()

	-- The page route (admin/services/devportal -> view devportal/main) lives in
	-- /usr/share/luci/menu.d/luci-app-devportal.json. Only the API sub-routes
	-- are registered here; admin/services/devportal is already present in the
	-- menu tree, so no root entry is declared here.
	local status_route = entry({ "admin", "services", "devportal", "api", "status" }, call("api_status"))
	status_route.leaf = true
	status_route.acl_depends = { "luci-app-devportal" }

	local toggle_route = entry({ "admin", "services", "devportal", "api", "toggle" }, call("api_toggle"))
	toggle_route.leaf = true
	toggle_route.acl_depends = { "luci-app-devportal" }
end
