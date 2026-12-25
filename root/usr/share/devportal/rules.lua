-- luci-app-devportal: alias pool validation/allocation, nft rules rendering and
-- the apply/cleanup bridge to apply.sh.
--
-- This module never calls nft/ip directly: all privileged operations happen in
-- apply.sh, which is limited to `table inet devportal` and pool /32 addresses on
-- the uplink interface. rules.lua renders and validates, writes the candidate
-- nft file (0600), runs apply.sh under the caller's state lock and keeps
-- /etc/devportal/devportal.nft as the last successfully applied ruleset.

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

M.DEFAULT_APPLY_SH = "/usr/share/devportal/apply.sh"
M.DEFAULT_NFT_FILE = "/etc/devportal/devportal.nft"
M.DEFAULT_NFT_DIR = "/etc/devportal"

M.POOL_START = "10.10.10.128"
M.POOL_END = "10.10.10.251"
M.RESERVED_START = "10.10.10.128"
M.RESERVED_END = "10.10.10.251"
M.SOURCE_NET = "10.10.10.0/24"
M.TABLE = "inet devportal"

M.is_ipv4 = util.is_ipv4

function M.apply_sh_path()
	return util.env("DEVPORTAL_APPLY_SH", M.DEFAULT_APPLY_SH)
end

function M.nft_file_path()
	return util.env("DEVPORTAL_NFT_FILE", M.DEFAULT_NFT_FILE)
end

local function valid_iface_name(name)
	return type(name) == "string" and #name >= 1 and #name <= 15
		and name:match("^[%w_%.:%-]+$") ~= nil and name ~= "." and name ~= ".."
end

-- ---------------------------------------------------------------------------
-- Pool / alias validation
-- ---------------------------------------------------------------------------

-- The reserved plugin pool is 10.10.10.128-251. Configuration may shrink that
-- range (e.g. 128-160) but may never leave it, because 10.10.10.252-254 are
-- fixed system addresses and .0/.255 are network/broadcast.
function M.validate_pool(pool_start, pool_end)
	if not util.is_ipv4(pool_start) then
		return nil, "别名池起始地址不是合法 IPv4：" .. tostring(pool_start)
	end
	if not util.is_ipv4(pool_end) then
		return nil, "别名池结束地址不是合法 IPv4：" .. tostring(pool_end)
	end
	local s = util.ip_to_int(pool_start)
	local e = util.ip_to_int(pool_end)
	if util.ip_prefix24(pool_start) ~= "10.10.10" or util.ip_prefix24(pool_end) ~= "10.10.10" then
		return nil, "别名池必须位于 10.10.10.0/24 内（当前 "
			.. tostring(pool_start) .. "–" .. tostring(pool_end) .. "）"
	end
	local rs = util.ip_to_int(M.RESERVED_START)
	local re = util.ip_to_int(M.RESERVED_END)
	if s < rs or e > re then
		return nil, "别名池必须位于保留池 10.10.10.128–251 内（当前 "
			.. tostring(pool_start) .. "–" .. tostring(pool_end)
			.. "）；10.10.10.0/.255 与固定地址 .252–.254 不可分配"
	end
	if s > e then
		return nil, "别名池起始地址必须小于等于结束地址（当前 "
			.. tostring(pool_start) .. "–" .. tostring(pool_end) .. "）"
	end
	return s, e
end

-- Returns true or nil, readable error.
function M.validate_alias(alias, pool_start, pool_end)
	if not util.is_ipv4(alias) then
		return nil, "别名不是合法 IPv4 地址：" .. tostring(alias)
	end
	local s, e = M.validate_pool(pool_start, pool_end)
	if not s then
		return nil, e
	end
	local n = util.ip_to_int(alias)
	if n < s or n > e then
		if util.ip_prefix24(alias) == "10.10.10" and n >= util.ip_to_int("10.10.10.252") and n <= util.ip_to_int("10.10.10.254") then
			return nil, "别名 " .. alias .. " 是固定系统地址（.252–.254），不可分配"
		end
		return nil, "别名 " .. alias .. " 不在可用池 " .. tostring(pool_start) .. "–" .. tostring(pool_end) .. " 内"
	end
	return true
end

-- Target address a device may bind: 192.168.1.1-254, not iStoreOS itself.
-- local_set is an optional map of local interface addresses (e.g. br-lan).
function M.validate_target(ip, local_set)
	if not util.is_ipv4(ip) then
		return nil, "IP 地址格式不合法：" .. tostring(ip)
	end
	if not util.is_lan_host(ip) then
		return nil, "只支持绑定 192.168.1.1–254 范围内的设备地址"
	end
	if ip == "192.168.1.252" or (local_set and local_set[ip]) then
		return nil, "地址 " .. ip .. " 是 iStoreOS 自身地址，不能绑定别名"
	end
	return true
end

-- ---------------------------------------------------------------------------
-- Address-list helpers
-- ---------------------------------------------------------------------------

local function addr_ip_prefix(a)
	if type(a) == "table" then
		return a.ip, tonumber(a.prefix) or 32
	end
	if type(a) == "string" then
		local ip, p = a:match("^([^/]+)/(%d+)$")
		if ip then
			return ip, tonumber(p)
		end
		return a, 32
	end
	return nil, nil
end

-- /32 addresses in the pool currently present on host interfaces (stale or
-- active devportal aliases). Used by cleanup/reconcile logic and tests.
function M.host_pool_aliases(addr_list, pool_start, pool_end)
	local s, e = M.validate_pool(pool_start, pool_end)
	if not s then
		return {}
	end
	local seen = {}
	for _, a in ipairs(addr_list or {}) do
		local ip, prefix = addr_ip_prefix(a)
		if ip and prefix == 32 and util.is_ipv4(ip) then
			local n = util.ip_to_int(ip)
			if n >= s and n <= e then
				seen[ip] = true
			end
		end
	end
	local out = {}
	for ip in pairs(seen) do
		out[#out + 1] = ip
	end
	table.sort(out, function(a, b)
		return util.ip_to_int(a) < util.ip_to_int(b)
	end)
	return out
end

-- Set of aliases that cannot be allocated: every other device's state alias
-- plus every host address inside the pool (any prefix -- a /24 in the pool
-- would still collide). exclude_ip's existing alias is not considered taken so
-- it can be reused or replaced.
function M.reserved_aliases(state, addr_list, pool_start, pool_end, exclude_ip)
	local set = {}
	local excl_alias = nil
	if state and state.devices and exclude_ip then
		local current = state.devices[exclude_ip]
		if current then
			excl_alias = current.alias
		end
	end
	for ip, entry in pairs((state and state.devices) or {}) do
		if ip ~= exclude_ip and entry.alias and entry.alias ~= "" then
			set[entry.alias] = true
		end
	end
	local s, e = M.validate_pool(pool_start, pool_end)
	if s then
		for _, a in ipairs(addr_list or {}) do
			local ip = addr_ip_prefix(a)
			if ip and util.is_ipv4(ip) and ip ~= excl_alias then
				local n = util.ip_to_int(ip)
				if n >= s and n <= e then
					set[ip] = true
				end
			end
		end
	end
	return set
end

-- Sorted list of occupied aliases inside the pool: state aliases (including
-- disabled/retained ones) plus host /32 (or other prefix) addresses in pool.
function M.used_aliases(state, addr_list, pool_start, pool_end)
	local s, e = M.validate_pool(pool_start, pool_end)
	if not s then
		return {}
	end
	local set = M.reserved_aliases(state, addr_list, pool_start, pool_end, nil)
	local out = {}
	for alias in pairs(set) do
		if util.is_ipv4(alias) then
			local n = util.ip_to_int(alias)
			if n >= s and n <= e then
				out[#out + 1] = alias
			end
		end
	end
	table.sort(out, function(a, b)
		return util.ip_to_int(a) < util.ip_to_int(b)
	end)
	return out
end

-- Allocate the first free alias in the configured pool. Returns alias or
-- nil, readable error (pool exhausted / invalid pool).
function M.allocate_alias(state, addr_list, pool_start, pool_end, exclude_ip)
	local s, e = M.validate_pool(pool_start, pool_end)
	if not s then
		return nil, e
	end
	local used = M.reserved_aliases(state, addr_list, pool_start, pool_end, exclude_ip)
	for n = s, e do
		local alias = util.int_to_ip(n)
		if not used[alias] then
			return alias
		end
	end
	return nil, "别名池已耗尽：" .. tostring(pool_start) .. "–" .. tostring(pool_end)
		.. " 已无空闲地址，请先停用/调整已有绑定"
end

-- ---------------------------------------------------------------------------
-- nft rendering
-- ---------------------------------------------------------------------------

-- Enabled devices sorted by alias for deterministic output.
function M.enabled_entries(state)
	local list = {}
	for ip, entry in pairs((state and state.devices) or {}) do
		if entry.enabled == true and entry.alias and entry.alias ~= "" then
			list[#list + 1] = { ip = ip, alias = entry.alias }
		end
	end
	table.sort(list, function(a, b)
		local ai = util.ip_to_int(a.alias) or 0
		local bi = util.ip_to_int(b.alias) or 0
		if ai == bi then
			return (util.ip_to_int(a.ip) or 0) < (util.ip_to_int(b.ip) or 0)
		end
		return ai < bi
	end)
	return list
end

-- Render the complete ruleset for `state`.
-- opts: { lan_iface, uplink_iface, snat_ip, pool_start, pool_end }
-- Returns nft_script, enabled_entries or nil, err.
--
-- The script starts with `table inet devportal` + `delete table inet devportal`
-- so `nft -f` atomically replaces only this plugin's table, whether or not it
-- already exists. `nft -c -f` accepts the same preamble (verified on nft 1.1.1).
function M.render(state, opts)
	opts = opts or {}
	local pool_start = opts.pool_start or M.POOL_START
	local pool_end = opts.pool_end or M.POOL_END
	local lan_iface = opts.lan_iface or "br-lan"
	local uplink_iface = opts.uplink_iface or "eth0"
	local snat_ip = opts.snat_ip

	local s, e = M.validate_pool(pool_start, pool_end)
	if not s then
		return nil, e
	end
	if not valid_iface_name(lan_iface) then
		return nil, "LAN 接口名不合法：" .. tostring(lan_iface)
	end
	if not valid_iface_name(uplink_iface) then
		return nil, "上联接口名不合法：" .. tostring(uplink_iface)
	end
	if not util.is_ipv4(snat_ip) or not util.is_lan_host(snat_ip) then
		return nil, "SNAT 目标地址不合法：" .. tostring(snat_ip)
			.. "（应为 LAN 接口的 192.168.1.x 地址）"
	end

	local entries = M.enabled_entries(state)
	local seen_alias = {}
	for _, ent in ipairs(entries) do
		local al_ok, al_err = M.validate_alias(ent.alias, pool_start, pool_end)
		if not al_ok then
			return nil, al_err
		end
		if seen_alias[ent.alias] then
			return nil, "别名冲突：" .. ent.alias .. " 同时被多个启用设备占用"
		end
		seen_alias[ent.alias] = true
		local ip_ok, ip_err = M.validate_target(ent.ip)
		if not ip_ok then
			return nil, ip_err
		end
	end

	local lines = {}
	local function add(fmt, ...)
		lines[#lines + 1] = string.format(fmt, ...)
	end
	add("# Managed by luci-app-devportal. Do not edit: regenerated from state.json.")
	add("table inet devportal")
	add("delete table inet devportal")
	add("table inet devportal {")
	add("    chain prerouting {")
	add("        type nat hook prerouting priority -105; policy accept;")
	for _, ent in ipairs(entries) do
		add("        ip saddr %s ip daddr %s dnat ip to %s", M.SOURCE_NET, ent.alias, ent.ip)
	end
	add("    }")
	add("    chain postrouting {")
	add("        type nat hook postrouting priority 110; policy accept;")
	if #entries > 0 then
		local targets = {}
		for _, ent in ipairs(entries) do
			targets[#targets + 1] = ent.ip
		end
		add('        oifname "%s" ip saddr %s ip daddr { %s } snat ip to %s',
			lan_iface, M.SOURCE_NET, table.concat(targets, ", "), snat_ip)
	end
	add("    }")
	add("}")
	return table.concat(lines, "\n") .. "\n", entries
end

-- ---------------------------------------------------------------------------
-- apply.sh bridge
-- ---------------------------------------------------------------------------

local function get_fs()
	local ok, nixio = pcall(require, "nixio")
	if not ok then
		return nil, nil
	end
	pcall(require, "nixio.fs")
	return nixio, nixio.fs
end

local function ensure_nft_dir(nft_file)
	local _, f = get_fs()
	if not f then
		return nil, "缺少 nixio 模块，无法写入 nft 文件"
	end
	local dir = nft_file:match("^(.*)/[^/]+$") or "."
	if not f.stat(dir) then
		local ok, err = f.mkdirr(dir, "0700")
		if not ok then
			return nil, "无法创建 nft 目录 " .. dir .. "：" .. tostring(err)
		end
		pcall(f.chmod, dir, "0700")
	elseif dir == M.DEFAULT_NFT_DIR then
		pcall(f.chmod, dir, "0700")
	end
	return dir
end

local function write_temp_nft(nft_file, script)
	local nixio, f = get_fs()
	if not nixio or not f then
		return nil, "缺少 nixio 模块，无法写入 nft 文件"
	end
	local dir, derr = ensure_nft_dir(nft_file)
	if not dir then
		return nil, derr
	end
	local pid = (nixio.getpid and nixio.getpid()) or 0
	local tmp = string.format("%s.tmp.%s.%d.%d", nft_file, tostring(pid), os.time(),
		math.random(100000, 999999))
	local file, oerr = nixio.open(tmp, "w", "0600")
	if not file then
		return nil, "无法创建临时 nft 文件 " .. tmp .. "：" .. tostring(oerr)
	end
	local ok, werr = file:write(script)
	if ok == nil or ok == false then
		file:close()
		os.remove(tmp)
		return nil, "写入临时 nft 文件失败：" .. tostring(werr)
	end
	pcall(function()
		file:sync()
	end)
	file:close()
	local cok, cerr = f.chmod(tmp, "0600")
	if not cok then
		os.remove(tmp)
		return nil, "无法设置 nft 文件权限：" .. tostring(cerr)
	end
	return tmp
end

local function build_apply_cmd(command, cfg, extra_args)
	cfg = cfg or {}
	local args = {
		"/bin/sh", util.sh_quote(M.apply_sh_path()),
		"--uplink", util.sh_quote(cfg.uplink_iface or "eth0"),
		"--lan", util.sh_quote(cfg.lan_iface or "br-lan"),
		"--pool-start", util.sh_quote(cfg.pool_start or M.POOL_START),
		"--pool-end", util.sh_quote(cfg.pool_end or M.POOL_END),
		command,
	}
	for _, a in ipairs(extra_args or {}) do
		args[#args + 1] = a
	end
	return table.concat(args, " ")
end

local function explain_failure(out, code)
	local detail = util.trim(out or "")
	if detail == "" then
		detail = "无输出"
	end
	if #detail > 600 then
		detail = detail:sub(1, 600) .. "…"
	end
	return "应用 nft/ip 规则失败（apply.sh 退出码 " .. tostring(code) .. "）：" .. detail
end

-- Apply rules for the given enabled entries (from M.render) and update the
-- last-successful nft backup. When entries is empty no nft file is applied:
-- apply.sh deletes the devportal table and removes pool /32 aliases.
-- Returns true or nil, readable_err, "apply_failed".
function M.apply_script(script, entries, cfg, opts)
	opts = opts or {}
	entries = entries or {}
	local nft_file = opts.nft_file or M.nft_file_path()
	local tmp = nil
	if #entries > 0 then
		if not script or script == "" then
			return nil, "内部错误：启用设备缺少 nft 规则内容", "apply_failed"
		end
		local werr
		tmp, werr = write_temp_nft(nft_file, script)
		if not tmp then
			return nil, werr, "apply_failed"
		end
	end

	local extra = { tmp and util.sh_quote(tmp) or "-" }
	for _, ent in ipairs(entries) do
		extra[#extra + 1] = util.sh_quote(ent.alias)
	end
	local cmd = build_apply_cmd("apply", cfg, extra)
	local out, code = util.run_capture(cmd)
	if code ~= 0 then
		if tmp then
			os.remove(tmp)
		end
		local msg = explain_failure(out, code)
		util.log(msg)
		return nil, msg, "apply_failed"
	end

	if tmp then
		local _, f = get_fs()
		local ok, rerr = false, "缺少 nixio"
		if f then
			ok, rerr = f.rename(tmp, nft_file)
		end
		if not ok then
			os.remove(tmp)
			-- Rules are already live and correct; only the diagnostic backup
			-- failed, so this is a warning, not a rollback trigger.
			local warn = "规则已生效，但保存 nft 备份失败：" .. tostring(rerr)
			util.log(warn)
			return true, warn
		end
		if f then
			pcall(f.chmod, nft_file, "0600")
		end
	else
		-- No enabled mappings: remove a stale backup so it cannot mislead
		-- debugging after the table has been removed.
		pcall(os.remove, nft_file)
	end
	return true
end

-- Stop/cleanup: delete the devportal table and all pool /32 aliases on the
-- uplink interface. Used by init stop and when the global UCI switch is off.
function M.cleanup(cfg, opts)
	opts = opts or {}
	local cmd = build_apply_cmd("stop", cfg or {}, {})
	local out, code = util.run_capture(cmd)
	if code ~= 0 then
		local msg = "清理 nft/ip 规则失败（apply.sh 退出码 " .. tostring(code) .. "）：" .. util.trim(out or "")
		util.log(msg)
		return nil, msg, "apply_failed"
	end
	pcall(os.remove, opts.nft_file or M.nft_file_path())
	return true
end

return M
