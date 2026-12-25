-- luci-app-devportal: /etc/config/devportal reader + validator.
--
-- The file is read directly (no `uci` fork) so the same code path is used by
-- the LuCI controller, the boot-time apply helper and the test-suite. Only the
-- named `devportal 'main'` section is significant; optional `config system`
-- sections may add display labels for existing 10.10.10.x addresses:
--
--   config devportal 'main'
--       option enabled '1'
--       option pool_start '10.10.10.2'
--       option pool_end '10.10.10.239'
--       option lan_iface 'br-lan'
--       option uplink_iface 'eth0'
--
--   config system 'homeassistant'
--       option ip '10.10.10.253'
--       option name 'HomeAssistant'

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

M.DEFAULT_CONFIG_PATH = "/etc/config/devportal"

M.DEFAULT_POOL_START = "10.10.10.2"
M.DEFAULT_POOL_END = "10.10.10.239"
M.RESERVED_POOL_START = "10.10.10.2"
M.RESERVED_POOL_END = "10.10.10.239"
M.SNAT_SOURCE_NET = "10.10.10.0/24"

-- Known labels for the current home topology. They can be overridden or
-- extended with `config system` sections in /etc/config/devportal.
M.DEFAULT_LABELS = {
	["10.10.10.251"] = "go2rtc",
	["10.10.10.252"] = "iStoreOS 管理口",
	["10.10.10.253"] = "HomeAssistant",
	["10.10.10.254"] = "PVE",
}

-- Fixed 10-segment addresses that are never allocatable.
M.FIXED_ADDRESSES = {
	["10.10.10.252"] = true,
	["10.10.10.253"] = true,
	["10.10.10.254"] = true,
}

function M.path()
	return util.env("DEVPORTAL_CONFIG", M.DEFAULT_CONFIG_PATH)
end

function M.defaults()
	return {
		enabled = true,
		pool_start = M.DEFAULT_POOL_START,
		pool_end = M.DEFAULT_POOL_END,
		lan_iface = "br-lan",
		uplink_iface = "eth0",
		system_labels = {},
	}
end

local function valid_iface_name(name)
	if type(name) ~= "string" then
		return false
	end
	if #name < 1 or #name > 15 then
		return false
	end
	if not name:match("^[%w_%.:%-]+$") then
		return false
	end
	if name == "." or name == ".." then
		return false
	end
	return true
end
M.valid_iface_name = valid_iface_name

-- Load config (returns a table with defaults filled in). Missing file or a
-- missing `devportal main` section yields the defaults; unreadable or malformed
-- values produce (nil, readable_error).
function M.load(path)
	path = path or M.path()
	local cfg = M.defaults()
	local raw, rerr = util.read_file(path)
	if raw == nil then
		if not util.file_exists(path) then
			return cfg
		end
		return nil, "无法读取配置文件 " .. path .. "：" .. tostring(rerr)
	end

	local sections = util.parse_uci_config(raw)
	local main = nil
	for _, sec in ipairs(sections) do
		if sec.type == "devportal" and sec.name == "main" then
			main = sec
			break
		end
	end
	if main then
		local o = main.options
		if o.enabled ~= nil and o.enabled ~= "" then
			local b = util.to_bool(o.enabled)
			if b == nil then
				return nil, "配置错误：devportal.main.enabled 取值无效（" .. tostring(o.enabled) .. "），应为 1 或 0"
			end
			cfg.enabled = b
		end
		if o.pool_start and o.pool_start ~= "" then
			cfg.pool_start = o.pool_start
		end
		if o.pool_end and o.pool_end ~= "" then
			cfg.pool_end = o.pool_end
		end
		if o.lan_iface and o.lan_iface ~= "" then
			cfg.lan_iface = o.lan_iface
		end
		if o.uplink_iface and o.uplink_iface ~= "" then
			cfg.uplink_iface = o.uplink_iface
		end
	end

	-- Optional system-address labels.
	for _, sec in ipairs(sections) do
		if sec.type == "system" then
			local ip = sec.options.ip
			local name = sec.options.name
			if ip and util.is_mgmt_host(ip) and name and util.trim(name) ~= "" then
				cfg.system_labels[ip] = util.trim(name)
			end
		end
	end

	return cfg
end

-- Validate the fields that matter for safety. Returns true or nil, err.
function M.validate(cfg)
	if type(cfg) ~= "table" then
		return nil, "配置错误：配置为空"
	end
	local s = util.ip_to_int(cfg.pool_start)
	local e = util.ip_to_int(cfg.pool_end)
	if not s then
		return nil, "配置错误：别名池起始地址 " .. tostring(cfg.pool_start) .. " 不是合法的 IPv4 地址"
	end
	if not e then
		return nil, "配置错误：别名池结束地址 " .. tostring(cfg.pool_end) .. " 不是合法的 IPv4 地址"
	end
	if util.ip_prefix24(cfg.pool_start) ~= "10.10.10" or util.ip_prefix24(cfg.pool_end) ~= "10.10.10" then
		return nil, "配置错误：别名池必须位于 10.10.10.0/24 内（当前 "
			.. tostring(cfg.pool_start) .. "–" .. tostring(cfg.pool_end) .. "）"
	end
	local rs = util.ip_to_int(M.RESERVED_POOL_START)
	local re = util.ip_to_int(M.RESERVED_POOL_END)
	if s < rs or e > re then
		return nil, "配置错误：别名池必须位于保留池 10.10.10.2–239 内（当前 "
			.. tostring(cfg.pool_start) .. "–" .. tostring(cfg.pool_end)
			.. "）；10.10.10.0/.255 与固定地址 .252–.254 不可分配"
	end
	if s > e then
		return nil, "配置错误：别名池起始地址必须小于等于结束地址（当前 "
			.. tostring(cfg.pool_start) .. "–" .. tostring(cfg.pool_end) .. "）"
	end
	if not valid_iface_name(cfg.lan_iface) then
		return nil, "配置错误：lan_iface 接口名不合法（" .. tostring(cfg.lan_iface) .. "）"
	end
	if not valid_iface_name(cfg.uplink_iface) then
		return nil, "配置错误：uplink_iface 接口名不合法（" .. tostring(cfg.uplink_iface) .. "）"
	end
	if cfg.lan_iface == cfg.uplink_iface then
		return nil, "配置错误：lan_iface 与 uplink_iface 不能是同一个接口（" .. tostring(cfg.lan_iface) .. "）"
	end
	return true
end

-- Return pool start/end as integers (after validate).
function M.pool_bounds(cfg)
	local s = util.ip_to_int(cfg.pool_start)
	local e = util.ip_to_int(cfg.pool_end)
	if not s or not e then
		return nil, nil
	end
	return s, e
end

return M
