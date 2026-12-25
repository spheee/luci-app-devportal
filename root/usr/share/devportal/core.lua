-- luci-app-devportal: stable backend API used by the LuCI controller and the
-- boot-time CLI.
--
--   core.snapshot()                    -> snapshot_table | nil, err, code
--   core.toggle(ip, enabled[, alias])  -> result_table   | nil, err, code
--   core.unbind(ip)                    -> same as toggle(ip, false)
--   core.apply_current()               -> true            | nil, err, code
--   core.stop()                        -> true            | nil, err, code
--
-- Error codes (mapped to HTTP status by the controller):
--   invalid (400), conflict/disabled (409), config/state/apply_failed (500).
--
-- snapshot_table:
--   ok=true, updated_at, devices=[...], system=[...],
--   pool={start,end,total,used,free,used_aliases,next_free},
--   config={enabled,pool_start,pool_end,lan_iface,uplink_iface,lan_ip,uplink_ip,snat_ip},
--   counts={devices,bound,enabled,managed,system,free}
--
-- toggle success returns a snapshot-shaped table plus
--   ip, alias, enabled, bound, changed, message and result.snapshot (same
--   snapshot values as the top-level fields). result.snapshot is a deep copy:
--   luci.jsonc (json-c binding) serialises a table that is referenced twice
--   as null on the second occurrence, so the two views must not share
--   sub-tables if the whole result is passed to jsonc/HTTP directly.
--
-- Safety model:
--   * one exclusive state lock covers read state -> write state -> apply;
--   * state is written first (per DESIGN 9.4) and rolled back atomically if
--     apply.sh fails; the previous nft rules and /32 addresses are restored
--     best-effort from the previous state before returning the error;
--   * a corrupt state.json or invalid config aborts before any live change,
--     leaving the previous ruleset in place for debugging.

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
local state_mod = require "state"
local devices = require "devices"
local rules = require "rules"
local config = require "config"

local M = {}

local function call(fn, ...)
	local r = util.pack(pcall(fn, ...))
	if not r[1] then
		return nil, "内部错误：" .. tostring(r[2]), "internal"
	end
	return util.unpack(r, 2, r.n)
end

local function load_cfg()
	local cfg, err = config.load()
	if not cfg then
		return nil, err, "config"
	end
	local ok, verr = config.validate(cfg)
	if not ok then
		return nil, verr, "config"
	end
	return cfg
end

-- Detect LAN / uplink addresses from `ip -4 -o addr show` output. The SNAT
-- target is the LAN interface's own IPv4 address (192.168.1.252 on the target
-- box); nothing here is hard-coded to a host address beyond topology checks.
local function detect_topology(cfg, addr_text)
	addr_text = addr_text or util.run("ip -4 -o addr show")
	local addrs = devices.parse_addresses(addr_text)
	local lan_ip, uplink_ip
	local local_lan = {}
	for _, a in ipairs(addrs) do
		if a.iface == cfg.lan_iface and not lan_ip then
			lan_ip = a.ip
		end
		if a.iface == cfg.uplink_iface and not uplink_ip then
			uplink_ip = a.ip
		end
		if util.is_lan_host(a.ip) then
			local_lan[a.ip] = true
		end
	end
	if not lan_ip then
		return nil, "网络拓扑检测失败：未找到 LAN 接口 " .. tostring(cfg.lan_iface)
			.. " 的 IPv4 地址，未执行任何改动", "config"
	end
	if not util.is_lan_host(lan_ip) then
		return nil, "网络拓扑检测失败：LAN 接口 " .. tostring(cfg.lan_iface) .. " 的地址 "
			.. tostring(lan_ip) .. " 不在 192.168.1.0/24 内，无法安全生成 SNAT 规则", "config"
	end
	if not uplink_ip then
		return nil, "网络拓扑检测失败：未找到上联接口 " .. tostring(cfg.uplink_iface)
			.. " 的 IPv4 地址，未执行任何改动", "config"
	end
	if util.ip_prefix24(uplink_ip) ~= "10.10.10" then
		return nil, "网络拓扑检测失败：上联接口 " .. tostring(cfg.uplink_iface) .. " 的地址 "
			.. tostring(uplink_ip) .. " 不在 10.10.10.0/24 内", "config"
	end
	local up_n = util.ip_to_int(uplink_ip)
	local ps, pe = config.pool_bounds(cfg)
	if up_n and ps and up_n >= ps and up_n <= pe then
		return nil, "配置/拓扑冲突：上联接口地址 " .. uplink_ip .. " 位于别名池 "
			.. cfg.pool_start .. "–" .. cfg.pool_end .. " 内，请调整 pool_start/pool_end", "config"
	end
	return {
		lan_ip = lan_ip,
		uplink_ip = uplink_ip,
		addresses = addrs,
		local_lan = local_lan,
	}
end

-- Read-only 10.10.10.x addresses outside the alias pool: local interface
-- addresses, neighbours, plus known/configured labels not currently visible.
local function build_system(addrs, neighbors, labels, pool_start, pool_end)
	local ps = util.ip_to_int(pool_start)
	local pe = util.ip_to_int(pool_end)
	local function in_pool(ip)
		local n = util.ip_to_int(ip)
		return n ~= nil and ps ~= nil and n >= ps and n <= pe
	end
	local function usable(ip)
		return util.is_mgmt_host(ip) and not in_pool(ip) and ip ~= "10.10.10.0" and ip ~= "10.10.10.255"
	end

	local names = {}
	for ip, name in pairs(config.DEFAULT_LABELS) do
		names[ip] = name
	end
	for ip, name in pairs(labels or {}) do
		names[ip] = name
	end

	local map = {}
	local function get(ip)
		local x = map[ip]
		if not x then
			x = {
				ip = ip,
				name = "",
				source = "",
				read_only = true,
				managed = false,
				bound = false,
				enabled = false,
				bindable = false,
				alias = "",
			}
			map[ip] = x
		end
		return x
	end

	for _, a in ipairs(addrs or {}) do
		if usable(a.ip) then
			local x = get(a.ip)
			x.name = names[a.ip] or ("本机接口 " .. tostring(a.iface))
			x.source = "interface:" .. tostring(a.iface)
		end
	end

	for _, n in ipairs(neighbors or {}) do
		if usable(n.ip) then
			local x = get(n.ip)
			if x.source == "" then
				x.source = "neighbor"
				x.name = names[n.ip] or ""
			end
			x.neighbor = n.state or ""
			x.mac = n.mac or ""
		end
	end

	-- Known labels stay visible even when a neighbour entry expired, so the
	-- read-only section still lists .252/.253/.254 after a cold boot.
	for ip, name in pairs(names) do
		if usable(ip) and not map[ip] then
			local x = get(ip)
			x.name = name
			x.source = "config"
		end
	end

	local list = {}
	for _, x in pairs(map) do
		list[#list + 1] = x
	end
	table.sort(list, function(a, b)
		return (util.ip_to_int(a.ip) or 0) < (util.ip_to_int(b.ip) or 0)
	end)
	return list
end

local function compute_pool(st, addrs, cfg)
	local s, e = config.pool_bounds(cfg)
	local total = (e and s) and (e - s + 1) or 0
	local used_list = rules.used_aliases(st, addrs, cfg.pool_start, cfg.pool_end)
	local used_set = {}
	for _, a in ipairs(used_list) do
		used_set[a] = true
	end
	local next_free = ""
	if s and e then
		for n = s, e do
			local a = util.int_to_ip(n)
			if not used_set[a] then
				next_free = a
				break
			end
		end
	end
	local used = #used_list
	local free = total - used
	if free < 0 then
		free = 0
	end
	return {
		start = cfg.pool_start,
		["end"] = cfg.pool_end,
		total = total,
		used = used,
		free = free,
		used_aliases = used_list,
		next_free = next_free,
	}
end

local function compute_counts(st, list, system, pool)
	local enabled = 0
	local managed = 0
	for _, entry in pairs((st and st.devices) or {}) do
		managed = managed + 1
		if entry.enabled == true then
			enabled = enabled + 1
		end
	end
	return {
		devices = #list,
		bound = enabled,
		enabled = enabled,
		managed = managed,
		system = #system,
		free = pool.free,
	}
end

-- ---------------------------------------------------------------------------
-- snapshot
-- ---------------------------------------------------------------------------

local function do_snapshot()
	local cfg, err, code = load_cfg()
	if not cfg then
		return nil, err, code
	end
	local st, serr = state_mod.load()
	if not st then
		return nil, serr, "state"
	end

	local addr_text = util.run("ip -4 -o addr show")
	local topo, terr, tcode = detect_topology(cfg, addr_text)
	if not topo then
		return nil, terr, tcode
	end

	local now = os.time()
	local neigh_text = util.run("ip -4 neigh show dev " .. util.sh_quote(cfg.lan_iface))
	local all_neigh_text = util.run("ip -4 neigh show")
	local uci_text = util.run("uci -q show dhcp")

	local list = devices.scan({
		state = st,
		lan_iface = cfg.lan_iface,
		addr_text = addr_text,
		neigh_text = neigh_text,
		uci_text = uci_text,
		hostname = util.hostname(),
		now = now,
	})

	local system = build_system(
		topo.addresses,
		devices.parse_neighbors(all_neigh_text),
		cfg.system_labels,
		cfg.pool_start,
		cfg.pool_end
	)
	local pool = compute_pool(st, topo.addresses, cfg)

	return {
		ok = true,
		updated_at = st.updated_at or "",
		devices = list,
		system = system,
		pool = pool,
		config = {
			enabled = cfg.enabled == true,
			pool_start = cfg.pool_start,
			pool_end = cfg.pool_end,
			lan_iface = cfg.lan_iface,
			uplink_iface = cfg.uplink_iface,
			lan_ip = topo.lan_ip,
			uplink_ip = topo.uplink_ip,
			snat_ip = topo.lan_ip,
		},
		counts = compute_counts(st, list, system, pool),
	}
end

function M.snapshot()
	return call(do_snapshot)
end

-- ---------------------------------------------------------------------------
-- toggle
-- ---------------------------------------------------------------------------

local function render_opts(cfg, topo)
	return {
		lan_iface = cfg.lan_iface,
		uplink_iface = cfg.uplink_iface,
		snat_ip = topo.lan_ip,
		pool_start = cfg.pool_start,
		pool_end = cfg.pool_end,
	}
end

local function locked_toggle(ip, enabled, requested_alias)
	local cfg, err, code = load_cfg()
	if not cfg then
		return nil, err, code
	end
	if not cfg.enabled then
		return nil, "插件总开关已关闭（/etc/config/devportal main.enabled=0），未执行操作", "disabled"
	end

	local addr_text = util.run("ip -4 -o addr show")
	local topo, terr, tcode = detect_topology(cfg, addr_text)
	if not topo then
		return nil, terr, tcode
	end
	local tok, terr2 = rules.validate_target(ip, topo.local_lan)
	if not tok then
		return nil, terr2, "invalid"
	end

	local st, serr = state_mod.load()
	if not st then
		return nil, serr, "state"
	end
	local existed_before = state_mod.exists()
	local old_state = util.copy(st)
	local existing = st.devices[ip]
	local now = os.time()

	local new_enabled, new_alias
	local state_changed = false

	if enabled then
		local existing_alias_usable = false
		if existing and existing.alias and existing.alias ~= "" then
			local aok, aerr = rules.validate_alias(existing.alias, cfg.pool_start, cfg.pool_end)
			if aok then
				new_alias = existing.alias
				existing_alias_usable = true
			end
		end
		if requested_alias and requested_alias ~= "" then
			local aok, aerr = rules.validate_alias(requested_alias, cfg.pool_start, cfg.pool_end)
			if not aok then
				return nil, aerr, "invalid"
			end
			if requested_alias ~= new_alias then
				local used = rules.reserved_aliases(st, topo.addresses, cfg.pool_start, cfg.pool_end, ip)
				if used[requested_alias] then
					return nil, "别名 " .. requested_alias .. " 已被占用，请选择其他空闲地址", "conflict"
				end
				new_alias = requested_alias
			end
		end
		if not new_alias then
			if existing and existing.alias and existing.alias ~= "" and not existing_alias_usable then
				return nil, "设备 " .. ip .. " 已绑定的别名 " .. tostring(existing.alias)
					.. " 不在当前可用池内；请显式选择一个新的别名", "conflict"
			end
			local alloc, aerr = rules.allocate_alias(st, topo.addresses, cfg.pool_start, cfg.pool_end, ip)
			if not alloc then
				return nil, aerr, "conflict"
			end
			new_alias = alloc
		end
		new_enabled = true
	else
		requested_alias = nil
		if existing then
			new_alias = existing.alias
			new_enabled = false
		else
			new_alias = nil
			new_enabled = false
		end
	end

	local new_state = util.copy(st)
	if new_alias then
		local old = new_state.devices[ip]
		state_changed = (old == nil) or old.alias ~= new_alias or old.enabled ~= new_enabled
		new_state.devices[ip] = { alias = new_alias, enabled = new_enabled }
	else
		state_changed = existing ~= nil
		new_state.devices[ip] = nil
	end
	if state_changed then
		new_state.version = 1
		new_state.updated_at = util.iso8601(now)
	end

	-- Render and validate the desired ruleset BEFORE writing state.
	local script, entries = rules.render(new_state, render_opts(cfg, topo))
	if not script then
		return nil, entries or "生成 nft 规则失败", "config"
	end

	-- Write state first (DESIGN 9.4); roll back if apply fails.
	if state_changed then
		local sok, swerr = state_mod.save_locked(new_state)
		if not sok then
			return nil, "写入状态文件失败：" .. tostring(swerr), "state"
		end
	end

	local aok, aerr = rules.apply_script(script, entries, cfg)
	if not aok then
		local notes = {}

		-- 1. Roll back state file.
		if state_changed then
			if existed_before then
				local rok, rerr = state_mod.save_locked(old_state)
				if not rok then
					notes[#notes + 1] = "恢复状态失败：" .. tostring(rerr)
				end
			else
				local rok, rerr = state_mod.remove()
				if not rok then
					notes[#notes + 1] = "删除新状态失败：" .. tostring(rerr)
				end
			end
		end

		-- 2. Best-effort restore the previous rules and /32 addresses. If the
		--    old state cannot be rendered (e.g. config changed under it), at
		--    least remove our table/aliases rather than leaving the failed
		--    ruleset half-applied.
		local old_script, old_entries = rules.render(old_state, render_opts(cfg, topo))
		local rb_ok, rb_err
		if old_script then
			rb_ok, rb_err = rules.apply_script(old_script, old_entries or {}, cfg)
		else
			rb_ok, rb_err = rules.cleanup(cfg)
		end

		local msg = tostring(aerr)
		if rb_ok then
			msg = msg .. "；已回滚状态并恢复上一次规则"
		else
			msg = msg .. "；回滚失败：" .. tostring(rb_err)
		end
		if #notes > 0 then
			msg = msg .. "；" .. table.concat(notes, "；")
		end
		util.log(msg)
		return nil, msg, "apply_failed"
	end

	-- Success: build a snapshot-shaped result (fresh scan, state now updated).
	local snap, serr2 = do_snapshot()
	local result
	if snap then
		result = {}
		for k, v in pairs(snap) do
			result[k] = v
		end
		-- Deep copy: json-c emits null for the second reference to the same
		-- Lua table, so top-level fields and result.snapshot must not share
		-- devices/system/pool/config/counts sub-tables.
		result.snapshot = util.copy(snap)
	else
		util.log("toggle applied but snapshot failed: " .. tostring(serr2))
		result = {
			ok = true,
			updated_at = new_state.updated_at or "",
			devices = {},
			system = {},
			pool = {},
			config = {
				enabled = cfg.enabled == true,
				pool_start = cfg.pool_start,
				pool_end = cfg.pool_end,
				lan_iface = cfg.lan_iface,
				uplink_iface = cfg.uplink_iface,
			},
		}
	end

	result.ok = true
	result.ip = ip
	result.alias = new_alias or ""
	result.enabled = enabled == true
	result.bound = enabled == true
	result.changed = state_changed
	if enabled then
		if existing and existing.alias == new_alias then
			result.message = "已启用：" .. new_alias .. " → " .. ip
		else
			result.message = "已绑定：" .. new_alias .. " → " .. ip
		end
	else
		if existing then
			result.message = "已解除绑定：" .. tostring(existing.alias) .. " → " .. ip
		else
			result.message = "设备 " .. ip .. " 未绑定，无需解除"
		end
	end
	return result
end

local function do_toggle(ip, enabled, requested_alias)
	if type(ip) ~= "string" then
		return nil, "参数错误：ip 必须为字符串", "invalid"
	end
	ip = util.trim(ip)
	if not util.is_ipv4(ip) then
		return nil, "参数错误：IP 地址不合法（" .. tostring(ip) .. "）", "invalid"
	end
	if not util.is_lan_host(ip) then
		return nil, "参数错误：只支持 192.168.1.1–254 的设备地址", "invalid"
	end
	if ip == "192.168.1.252" then
		return nil, "参数错误：192.168.1.252 是 iStoreOS 自身地址，不能绑定别名", "invalid"
	end

	local b = util.to_bool(enabled)
	if b == nil then
		return nil, "参数错误：enabled 必须为 true 或 false", "invalid"
	end
	enabled = b

	if type(requested_alias) == "table" then
		requested_alias = requested_alias.alias
	end
	if requested_alias ~= nil and type(requested_alias) ~= "string" then
		return nil, "参数错误：alias 必须为字符串", "invalid"
	end
	if type(requested_alias) == "string" then
		requested_alias = util.trim(requested_alias)
		if requested_alias == "" then
			requested_alias = nil
		end
	end
	if requested_alias and not util.is_ipv4(requested_alias) then
		return nil, "参数错误：alias 不是合法 IPv4 地址", "invalid"
	end
	if not enabled then
		requested_alias = nil
	end

	local lok, lerr = state_mod.lock(20)
	if not lok then
		return nil, lerr, "state"
	end
	local r = util.pack(pcall(locked_toggle, ip, enabled, requested_alias))
	state_mod.unlock()
	if not r[1] then
		return nil, "内部错误：" .. tostring(r[2]), "internal"
	end
	return util.unpack(r, 2, r.n)
end

function M.toggle(ip, enabled, alias)
	return call(do_toggle, ip, enabled, alias)
end

function M.unbind(ip)
	return M.toggle(ip, false)
end

-- ---------------------------------------------------------------------------
-- Boot-time apply / stop
-- ---------------------------------------------------------------------------

local function locked_apply_current()
	local cfg, err, code = load_cfg()
	if not cfg then
		return nil, err, code
	end

	if not cfg.enabled then
		-- Global switch off: clean up regardless of state.json health; the
		-- state file is kept untouched for the next enable.
		local ok, cerr = rules.cleanup(cfg)
		if not ok then
			return nil, cerr, "apply_failed"
		end
		return true
	end

	local st, serr = state_mod.load()
	if not st then
		-- Corrupt state: refuse to apply a partial ruleset; leave any existing
		-- table/addresses and the last nft backup untouched for diagnosis.
		util.log("apply-current aborted: " .. tostring(serr))
		return nil, serr, "state"
	end

	local addr_text = util.run("ip -4 -o addr show")
	local topo, terr, tcode = detect_topology(cfg, addr_text)
	if not topo then
		util.log("apply-current aborted: " .. tostring(terr))
		return nil, terr, tcode
	end

	local script, entries = rules.render(st, render_opts(cfg, topo))
	if not script then
		return nil, entries or "生成 nft 规则失败", "config"
	end
	local ok, aerr = rules.apply_script(script, entries, cfg)
	if not ok then
		-- Do not overwrite the last successful devportal.nft (rules.apply_script
		-- only renames on success); log for `logread`.
		util.log("apply-current failed: " .. tostring(aerr))
		return nil, aerr, "apply_failed"
	end
	return true
end

function M.apply_current()
	local lok, lerr = state_mod.lock(20)
	if not lok then
		return nil, lerr, "state"
	end
	local r = util.pack(pcall(locked_apply_current))
	state_mod.unlock()
	if not r[1] then
		return nil, "内部错误：" .. tostring(r[2]), "internal"
	end
	return util.unpack(r, 2, r.n)
end

local function locked_stop()
	local cfg = config.load()
	local valid = cfg and config.validate(cfg)
	if not valid then
		util.log("stop: /etc/config/devportal invalid; using safe defaults for cleanup")
		cfg = config.defaults()
	end
	local ok, err = rules.cleanup(cfg)
	if not ok then
		return nil, err, "apply_failed"
	end
	return true
end

-- Stop/cleanup entry point: remove the devportal table and all pool /32
-- aliases on the uplink, even if state.json is corrupt or config is broken.
function M.stop()
	local lok, lerr = state_mod.lock(20)
	if not lok then
		return nil, lerr, "state"
	end
	local r = util.pack(pcall(locked_stop))
	state_mod.unlock()
	if not r[1] then
		return nil, "内部错误：" .. tostring(r[2]), "internal"
	end
	return util.unpack(r, 2, r.n)
end

return M
