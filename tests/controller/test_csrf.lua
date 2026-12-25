#!/usr/bin/env lua
-- Regression test for the uhttpd CGI CSRF path.
--
-- Run on iStoreOS (or any host with LuCI's luci.jsonc + lua 5.1):
--   lua tests/controller/test_csrf.lua
--
-- uhttpd's CGI bridge does not expose custom X-* request headers, so the JS
-- view puts the CSRF token in the JSON body. The controller must accept that
-- path without relying on a header. These tests stub luci.http so api_toggle
-- stops after CSRF/parameter validation and never reaches core/nft.

local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")) or "."
local REPO = HERE .. "/../.."
package.path = REPO .. "/root/usr/lib/lua/?.lua;" .. package.path

local jsonc = require "luci.jsonc"
local controller = require "luci.controller.devportal"

local failures = 0

local function check(ok, message)
	if ok then
		io.write("  ok  " .. message .. "\n")
	else
		failures = failures + 1
		io.write("FAIL  " .. message .. "\n")
	end
end

local function make_http(env, body)
	local h = { status_code = 200, out = {}, headers = {} }
	function h.getenv(key)
		return env[key]
	end
	function h.content()
		return body or ""
	end
	function h.formvalue(key)
		return nil
	end
	function h.getcookie(key)
		return nil
	end
	function h.header(key, value)
		h.headers[key] = value
	end
	function h.status(code, message)
		h.status_code = code
	end
	function h.prepare_content(content_type)
		h.headers["Content-Type"] = content_type
	end
	function h.write(chunk)
		h.out[#h.out + 1] = chunk or ""
	end
	function h.write_json(value)
		h.out[#h.out + 1] = jsonc.stringify(value)
	end
	return h
end

local function call_post(payload, opts)
	opts = opts or {}
	local env = {
		REQUEST_METHOD = "POST",
		CONTENT_TYPE = "application/json"
	}
	if opts.header_token then
		env.HTTP_X_LUCI_TOKEN = opts.header_token
	end
	local body
	if payload ~= nil then
		body = jsonc.stringify(payload)
	end

	local http = make_http(env, body)
	package.loaded["luci.http"] = http
	package.loaded["luci.dispatcher"] = {
		context = opts.context or { authtoken = "test-token" }
	}
	controller.api_toggle()
	local text = table.concat(http.out)
	local parsed = nil
	if text ~= "" then
		local ok, value = pcall(jsonc.parse, text)
		if ok then
			parsed = value
		end
	end
	return http.status_code, parsed, text
end

-- A body token is accepted even when there is no X-LuCI-Token header.
-- Use an invalid enabled field so the request stops before core.toggle().
local status, body = call_post({
	ip = "192.168.1.161",
	enabled = "definitely-not-a-boolean",
	token = "test-token"
})
check(status == 400, "body.token accepted without X-LuCI-Token header (status=" .. tostring(status) .. ")")
check(body and body.code == "invalid", "request continues to parameter validation after CSRF")

-- Missing token and wrong token must still be rejected.
status, body = call_post({ ip = "192.168.1.161", enabled = "definitely-not-a-boolean" })
check(status == 403 and body and body.code == "csrf", "missing token rejected with 403")

status, body = call_post({
	ip = "192.168.1.161",
	enabled = "definitely-not-a-boolean",
	token = "wrong-token"
})
check(status == 403 and body and body.code == "csrf", "wrong token rejected with 403")

-- The old header path remains supported for proxies that pass it through.
status, body = call_post({
	ip = "192.168.1.161",
	enabled = "definitely-not-a-boolean"
}, { header_token = "test-token" })
check(status == 400, "X-LuCI-Token header fallback still accepted (status=" .. tostring(status) .. ")")

-- No session token means no CSRF bypass.
status, body = call_post({
	ip = "192.168.1.161",
	enabled = "definitely-not-a-boolean",
	token = "test-token"
}, { context = {} })
check(status == 403 and body and body.code == "csrf", "missing session authtoken rejected")

if failures > 0 then
	error("controller CSRF tests failed: " .. failures)
end
print("controller CSRF tests passed")
