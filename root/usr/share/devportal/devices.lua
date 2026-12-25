-- luci-app-devportal: device discovery.
--
-- Sources merged by IP:
--   1. /tmp/dhcp.leases              dnsmasq active leases (expiry mac ip name clientid)
--   2. `uci show dhcp` @host entries static DHCP reservations (shown even offline)
--   3. `ip -4 neigh show dev br-lan` ARP/neighbour state, online flag, fallback MAC
--   4. local 192.168.1.x interface addresses sprinkled in as non-bindable rows
--      (iStoreOS itself, 192.168.1.252), plus state-only manual bindings.
--
-- Ghost exclusion: a neighbour entry in FAILED / INCOMPLETE state with neither a
-- dynamic lease nor a static reservation is not returned. A failed/incomplete
-- neighbour that does have a lease/static entry stays in the list (offline).
--
-- All parsers are pure functions over command/file text so they can be tested
-- without touching the live network.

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

M.DHCP_LEASES_PATH = "/tmp/dhcp.leases"
M.SELF_IP = "192.168.1.252"

local NEIGH_ONLINE = {
	REACHABLE = true,
	DELAY = true,
	PROBE = true,
	PERMANENT = true,
}

local NEIGH_STATES = {
	REACHABLE = true,
	STALE = true,
	DELAY = true,
	PROBE = true,
	PERMANENT = true,
	FAILED = true,
	INCOMPLETE = true,
	NOARP = true,
	NONE = true,
}

local function leases_path()
	return util.env("DEVPORTAL_DHCP_LEASES", M.DHCP_LEASES_PATH)
end

function M.normalize_mac(mac)
	if type(mac) ~= "string" then
		return ""
	end
	mac = util.trim(mac)
	if mac:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
		return mac:upper()
	end
	if mac:match("^%x%x%-%x%x%-%x%x%-%x%x%-%x%x%-%x%x$") then
		return (mac:gsub("-", ":")):upper()
	end
	return ""
end

function M.clean_name(name)
	if type(name) ~= "string" then
		return ""
	end
	name = util.trim(name)
	if name == "" or name == "*" or name == "?" then
		return ""
	end
	return name
end

function M.is_online(state)
	return NEIGH_ONLINE[state] == true
end

-- ---------------------------------------------------------------------------
-- Pure parsers
-- ---------------------------------------------------------------------------

-- dnsmasq lease file: <expiry> <mac> <ip> <hostname> <clientid>
function M.parse_leases(text, now)
	local out = {}
	now = tonumber(now) or os.time()
	for line in tostring(text or ""):gmatch("[^\r\n]+") do
		local expiry, mac, ip, host = line:match("^%s*(%d+)%s+(%S+)%s+(%S+)%s+(%S+)")
		if ip and util.is_lan_host(ip) then
			local exp = tonumber(expiry) or 0
			-- 0 means an infinite lease in dnsmasq; a positive expiry in the
			-- past is a stale line and is not an active lease.
			if exp == 0 or exp >= now then
				out[#out + 1] = {
					ip = ip,
					mac = M.normalize_mac(mac),
					name = M.clean_name(host),
					expires = exp,
				}
			end
		end
	end
	return out
end

-- `uci show dhcp` output, restricted to sections of type `host`.
-- Handles anonymous `dhcp.@host[0]` and named `dhcp.myname` sections.
function M.parse_uci_hosts(text)
	local sections = {}
	for rawline in tostring(text or ""):gmatch("[^\r\n]+") do
		local line = util.trim(rawline)
		if line ~= "" then
			local key, val = line:match("^dhcp%.([^=]+)=(.+)$")
			if key then
				if key:find("%.") then
					local sec, opt = key:match("^(.-)%.([^%.]+)$")
					if sec and sections[sec] then
						sections[sec].options[opt] = util.uci_unquote(val)
					end
				else
					local typ = util.trim(val)
					if typ == "host" then
						sections[key] = { options = {} }
					end
				end
			end
		end
	end

	local out = {}
	for _, sec in pairs(sections) do
		local o = sec.options
		local ip = o.ip
		if ip and util.is_lan_host(ip) then
			local enabled = true
			if o.enabled ~= nil then
				local b = util.to_bool(o.enabled)
				if b == false then
					enabled = false
				end
			end
			if enabled then
				local mac = ""
				if o.mac then
					local first = tostring(o.mac):match("^(%S+)") or ""
					mac = M.normalize_mac(first)
				end
				out[#out + 1] = {
					ip = ip,
					mac = mac,
					name = M.clean_name(o.name or ""),
				}
			end
		end
	end
	return out
end

-- `ip -4 neigh show ...` lines:
--   192.168.1.60 lladdr 02:da:7a:00:00:09 STALE
--   192.168.1.107 FAILED
--   192.168.1.9 lladdr ... router REACHABLE
function M.parse_neighbors(text)
	local out = {}
	for rawline in tostring(text or ""):gmatch("[^\r\n]+") do
		local line = util.trim(rawline)
		local ip = line:match("^(%S+)")
		if ip and util.is_ipv4(ip) then
			local mac = M.normalize_mac(line:match("lladdr%s+(%S+)") or "")
			local state = ""
			local last = line:match("(%S+)%s*$")
			if last and NEIGH_STATES[last] then
				state = last
			else
				for word in line:gmatch("%S+") do
					if NEIGH_STATES[word] then
						state = word
					end
				end
			end
			out[#out + 1] = {
				ip = ip,
				mac = mac,
				state = state,
				online = NEIGH_ONLINE[state] == true,
			}
		end
	end
	return out
end

-- `ip -4 -o addr show` output, e.g.:
--   2: eth0    inet 10.10.10.252/24 brd 10.10.10.255 scope global eth0\ ...
--   2: eth0    inet 10.10.10.128/32 scope global eth0:devportal\ ...
-- Returns { {iface=, ip=, prefix=, label=}, ... }.
function M.parse_addresses(text)
	local out = {}
	for rawline in tostring(text or ""):gmatch("[^\r\n]+") do
		local line = util.trim(rawline)
		local iface = line:match("^%d+:%s+([^%s]+)")
		if iface then
			iface = iface:gsub("@.*$", "")
			local cidr = line:match("%sinet%s+([^%s]+)")
			if cidr then
				local ip, prefix = cidr:match("^([^/]+)/(%d+)$")
				if ip and util.is_ipv4(ip) then
					local label = line:match("scope%s+global%s+([^%s\\]+)") or ""
					out[#out + 1] = {
						iface = iface,
						ip = ip,
						prefix = tonumber(prefix) or 32,
						label = label,
					}
				end
			end
		end
	end
	return out
end

-- ---------------------------------------------------------------------------
-- Merge
-- ---------------------------------------------------------------------------

-- Inputs (all optional; lists are the output of the parsers above):
--   leases, static_hosts, neighbors, addresses, state, now, hostname
function M.merge(o)
	o = o or {}
	local now = tonumber(o.now) or os.time()
	local leases = o.leases or {}
	local static_hosts = o.static_hosts or {}
	local neighbors = o.neighbors or {}
	local addresses = o.addresses or {}
	local state = o.state or { devices = {} }
	local hostname = o.hostname or "iStoreOS"

	local map = {}
	local local_ips = {}
	local function get(ip)
		local d = map[ip]
		if not d then
			d = {
				ip = ip,
				name = "",
				mac = "",
				online = false,
				leased = false,
				neighbor = "",
				expires = 0,
				expires_in = 0,
				alias = "",
				enabled = false,
				bindable = true,
				managed = false,
				bound = false,
				static = false,
				local_addr = false,
			}
			map[ip] = d
		end
		return d
	end

	-- 1. Dynamic leases.
	for _, l in ipairs(leases) do
		if util.is_lan_host(l.ip) then
			local d = get(l.ip)
			d.leased = true
			d.expires = l.expires or 0
			if d.expires > 0 then
				d.expires_in = math.max(0, d.expires - now)
			else
				d.expires_in = 0
			end
			if l.mac and l.mac ~= "" then
				d.mac = l.mac
			end
			if l.name and l.name ~= "" then
				d._lease_name = l.name
			end
		end
	end

	-- 2. Static DHCP reservations (offline devices still appear).
	for _, s in ipairs(static_hosts) do
		if util.is_lan_host(s.ip) then
			local d = get(s.ip)
			d.leased = true
			d.static = true
			if (not d.mac or d.mac == "") and s.mac and s.mac ~= "" then
				d.mac = s.mac
			end
			if s.name and s.name ~= "" then
				d._static_name = s.name
			end
		end
	end

	-- 3. Neighbours (ARP). Failed/incomplete entries without a lease/static
	--    source are ghost rows and are dropped.
	local neighbor_by_ip = {}
	for _, n in ipairs(neighbors) do
		if util.is_lan_host(n.ip) then
			neighbor_by_ip[n.ip] = n
			local d = map[n.ip]
			local has_lease = d ~= nil and (d.leased or d.static)
			local failed = (n.state == "FAILED" or n.state == "INCOMPLETE")
			if has_lease or not failed then
				d = get(n.ip)
				d.neighbor = n.state or ""
				d.online = n.online == true
				if (not d.mac or d.mac == "") and n.mac and n.mac ~= "" then
					d.mac = n.mac
				end
			end
		end
	end

	-- 4. Local 192.168.1.x interface addresses (e.g. iStoreOS br-lan .252).
	for _, a in ipairs(addresses) do
		if a.ip and util.is_lan_host(a.ip) then
			local_ips[a.ip] = true
			local d = get(a.ip)
			d.local_addr = true
			d.online = true
		end
	end

	-- 5. State entries (also keeps manual bindings visible when offline).
	for ip, e in pairs(state.devices or {}) do
		if util.is_lan_host(ip) then
			local d = get(ip)
			d.alias = e.alias or ""
			d.enabled = e.enabled == true
		end
	end

	-- Finalise derived fields.
	local list = {}
	for ip, d in pairs(map) do
		local name = ""
		if d._static_name and d._static_name ~= "" then
			name = d._static_name
		elseif d._lease_name and d._lease_name ~= "" then
			name = d._lease_name
		elseif d.local_addr then
			name = hostname
		end
		d.name = name
		d._static_name = nil
		d._lease_name = nil

		d.alias = d.alias or ""
		d.enabled = d.enabled == true
		d.managed = d.alias ~= ""
		d.bound = d.enabled == true
		d.leased = d.leased == true
		d.online = d.online == true
		d.neighbor = d.neighbor or ""
		d.expires = d.expires or 0
		d.expires_in = d.expires_in or 0
		d.mac = d.mac or ""
		d.bindable = util.is_lan_host(ip)
			and ip ~= M.SELF_IP
			and not local_ips[ip]

		list[#list + 1] = d
	end
	table.sort(list, function(a, b)
		return (util.ip_to_int(a.ip) or 0) < (util.ip_to_int(b.ip) or 0)
	end)
	return list
end

-- Scan the live system (or whatever command outputs were injected via opts).
-- opts: state, lan_iface, lan_ip, leases_text, uci_text, neigh_text, addr_text,
--       hostname, now. Tests always inject text and set PATH mocks for `uci`.
function M.scan(opts)
	opts = opts or {}
	local now = tonumber(opts.now) or os.time()
	local lan_iface = opts.lan_iface or "br-lan"

	local leases_text = opts.leases_text
	if leases_text == nil then
		leases_text = util.read_file(opts.leases_path or leases_path()) or ""
	end

	local uci_text = opts.uci_text
	if uci_text == nil then
		uci_text = util.run("uci -q show dhcp")
	end

	local neigh_text = opts.neigh_text
	if neigh_text == nil then
		neigh_text = util.run("ip -4 neigh show dev " .. util.sh_quote(lan_iface))
	end

	local addr_text = opts.addr_text
	if addr_text == nil then
		addr_text = util.run("ip -4 -o addr show")
	end

	local hostname = opts.hostname
	if hostname == nil then
		hostname = util.hostname()
	end

	return M.merge({
		leases = M.parse_leases(leases_text, now),
		static_hosts = M.parse_uci_hosts(uci_text),
		neighbors = M.parse_neighbors(neigh_text),
		addresses = M.parse_addresses(addr_text),
		state = opts.state,
		now = now,
		hostname = hostname,
	})
end

return M
