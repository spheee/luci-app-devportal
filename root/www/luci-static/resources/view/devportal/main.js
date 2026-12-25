'use strict';
'require view';
'require poll';

/*
 * luci-app-devportal - 内网设备暴露
 *
 * LuCI JS view (no build step). Talks to the Lua controller mounted under
 * /cgi-bin/luci/admin/services/devportal/api/{status,toggle}.
 *
 * GET  api/status  -> { ok, devices, system, pool, config, updated_at }
 * POST api/toggle  -> { ip, enabled, alias?, token: L.env.token }
 *
 * The page never writes aliases itself: every mutation goes through the
 * backend, and every successful mutation replaces the whole snapshot.
 */

var ALIAS_PREFIX = '10.10.10.';
var POOL_FALLBACK_START = 2;
var POOL_FALLBACK_END = 239;
var POLL_INTERVAL = 12;

/* ------------------------------------------------------------------ */
/* Small pure helpers                                                  */
/* ------------------------------------------------------------------ */

function str(value) {
	return value == null ? '' : String(value);
}

function esc(value) {
	return str(value).replace(/[&<>"']/g, function(c) {
		return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
	});
}

function lastOctet(ip) {
	var m = /\.(\d+)$/.exec(str(ip));
	return m ? parseInt(m[1], 10) : 0;
}

function ipSort(a, b) {
	var diff = lastOctet(a && a.ip) - lastOctet(b && b.ip);
	return diff || str(a && a.ip).localeCompare(str(b && b.ip));
}

function displayName(d) {
	var name = str(d && d.name).trim();
	if (!name || name === '*' || name === '?')
		return '未命名设备';
	return name;
}

function avatarText(d) {
	var name = displayName(d);
	if (name === '未命名设备')
		return String(lastOctet(d && d.ip)).padStart(2, '0');
	var chars = Array.from ? Array.from(name) : [name.charAt(0)];
	return str(chars[0]).toUpperCase();
}

function isBound(d) {
	if (!d)
		return false;
	if (typeof d.bound === 'boolean')
		return d.bound;
	return d.enabled === true;
}

function isBindable(d) {
	if (!d)
		return false;
	if (d.bindable === false)
		return false;
	// iStoreOS itself (br-lan 192.168.1.252) already owns 10.10.10.252.
	if (d.ip === '192.168.1.252')
		return false;
	return true;
}

function deviceState(d) {
	if (isBound(d))
		return 'bound';
	if (!isBindable(d))
		return 'locked';
	if (str(d && d.alias) !== '')
		return 'disabled';
	return 'unbound';
}

function stateText(key) {
	if (key === 'bound') return '已绑定';
	if (key === 'disabled') return '已停用';
	if (key === 'locked') return '只读';
	return '未绑定';
}

function onlineInfo(d) {
	if (d && d.online === true)
		return { key: 'on', label: '在线' };
	if (d && d.leased === true)
		return { key: 'leased', label: '有租约' };
	return { key: 'off', label: '离线' };
}

function sourceLabel(source) {
	var raw = str(source).trim();
	var key = raw.toLowerCase();
	// core.lua emits "interface:<iface>" (e.g. interface:eth0), "neighbor"
	// or "config"; keep a few aliases for older fixtures as well.
	if (key.indexOf('interface:') === 0)
		return '本机接口 ' + raw.slice('interface:'.length);
	if (key === 'ip_addr' || key === 'ip-addr' || key === 'addr' || key === 'local' || key === 'interface')
		return '本机接口地址';
	if (key === 'neigh' || key === 'neighbor' || key === 'arp')
		return '10 段邻居表';
	if (key === 'config' || key === 'uci' || key === 'static' || key === 'fixed')
		return '静态配置';
	return raw || '原有地址';
}

function poolRange(pool) {
	var start = (pool && pool.start) || ALIAS_PREFIX + POOL_FALLBACK_START;
	var end = (pool && pool.end) || ALIAS_PREFIX + POOL_FALLBACK_END;
	var s = lastOctet(start);
	var e = lastOctet(end);
	if (!s) s = POOL_FALLBACK_START;
	if (!e) e = POOL_FALLBACK_END;
	if (s > e) { s = POOL_FALLBACK_START; e = POOL_FALLBACK_END; }
	return { start: s, end: e };
}

function usedAliasSet(snapshot) {
	var used = {};
	var pool = (snapshot && snapshot.pool) || {};
	if (Array.isArray(pool.used_aliases)) {
		pool.used_aliases.forEach(function(alias) {
			if (alias) used[str(alias)] = true;
		});
	}
	((snapshot && snapshot.devices) || []).forEach(function(d) {
		if (d && d.alias) used[str(d.alias)] = true;
	});
	((snapshot && snapshot.system) || []).forEach(function(s) {
		if (s && s.alias) used[str(s.alias)] = true;
	});
	return used;
}

function freeAliases(snapshot) {
	var range = poolRange(snapshot && snapshot.pool);
	var used = usedAliasSet(snapshot);
	var out = [];
	for (var n = range.start; n <= range.end; n++) {
		var alias = ALIAS_PREFIX + n;
		if (!used[alias]) out.push(alias);
	}
	return out;
}

function defaultAlias(snapshot, free) {
	var pool = (snapshot && snapshot.pool) || {};
	var next = str(pool.next_free);
	var list = free || freeAliases(snapshot);
	if (next && list.indexOf(next) !== -1)
		return next;
	return list[0] || '';
}

function formatClock(date) {
	if (!date || isNaN(date.getTime()))
		return '';
	try {
		return date.toLocaleTimeString('zh-CN', { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });
	} catch (e) {
		return '';
	}
}

function normalizeSnapshot(raw) {
	var s = (raw && typeof raw === 'object') ? raw : {};
	return {
		ok: s.ok !== false,
		devices: Array.isArray(s.devices) ? s.devices : [],
		system: Array.isArray(s.system) ? s.system : [],
		pool: (s.pool && typeof s.pool === 'object') ? s.pool : {},
		config: (s.config && typeof s.config === 'object') ? s.config : {},
		updated_at: str(s.updated_at)
	};
}

function snapshotSource(raw) {
	if (raw && Array.isArray(raw.devices))
		return raw;
	if (raw && raw.snapshot && Array.isArray(raw.snapshot.devices))
		return raw.snapshot;
	return null;
}

function configDisabled(snapshot) {
	var cfg = snapshot && snapshot.config;
	if (!cfg || cfg.enabled === undefined || cfg.enabled === null)
		return false;
	return cfg.enabled === false || cfg.enabled === 0 || cfg.enabled === '0';
}

/* ------------------------------------------------------------------ */
/* Icons (inline SVG, aria-hidden)                                     */
/* ------------------------------------------------------------------ */

var ICON_SEARCH = '<svg class="dv-search-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="11" cy="11" r="6.5"/><path d="m16 16 4.5 4.5"/></svg>';
var ICON_REFRESH = '<svg class="dv-refresh-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 11a8 8 0 1 0-2.3 6.4"/><path d="M20 4v7h-7"/></svg>';
var ICON_LOCK = '<svg class="dv-lock-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/></svg>';
var ICON_ALERT = '<svg class="dv-alert-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3 2.7 19.5h18.6L12 3Z"/><path d="M12 9v4.5"/><circle cx="12" cy="16.6" r=".7" fill="currentColor" stroke="none"/></svg>';
var ICON_INFO = '<svg class="dv-empty-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 10.5V17"/><circle cx="12" cy="7.4" r=".8" fill="currentColor" stroke="none"/></svg>';

/* ------------------------------------------------------------------ */
/* View                                                                */
/* ------------------------------------------------------------------ */

return view.extend({
	// Changes are submitted directly by the action bar, outside LuCI's UCI form.
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	render: function() {
		var self = this;

		var state = {
			snapshot: null,
			loading: true,
			refreshing: false,
			loadError: null,     /* { message, code } - no snapshot available */
			warning: null,       /* string - stale snapshot shown after a failed refresh */
			actionError: null,   /* string - last failed bind/unbind */
			busyIp: null,        /* IP whose toggle request is in flight */
			selectedIp: null,
			chosenAlias: '',
			filter: 'all',
			query: '',
			lastRefresh: null,
			focusIntent: null
		};

		var lastListHtml = null;
		var lastActionHtml = null;
		var lastSystemHtml = null;
		var lastBannerHtml = null;
		var toastTimer = 0;

		/* ---------- DOM root + stylesheet ---------- */

		var root = document.createElement('div');
		root.className = 'dv-app';
		root.innerHTML = buildShell();
		ensureStyle();

		var listEl = root.querySelector('[data-list]');
		var bannersEl = root.querySelector('[data-banners]');
		var actionMount = root.querySelector('[data-actionbar]');
		var systemEl = root.querySelector('[data-system-list]');
		var systemSectionEl = root.querySelector('.dv-system');
		var systemCountEl = root.querySelector('[data-system-count]');
		var poolRangeEl = root.querySelector('[data-pool-range]');
		var updatedEl = root.querySelector('[data-updated]');
		var toastEl = root.querySelector('[data-toast]');
		var liveEl = root.querySelector('[data-live]');
		var searchInput = root.querySelector('#dv-search');

		/* ---------- API ---------- */

		function apiUrl(name) {
			return L.url('admin', 'services', 'devportal', 'api', name);
		}

		function requestJson(method, url, body) {
			var headers = { 'Accept': 'application/json' };
			var options = {
				method: method,
				credentials: 'same-origin',
				cache: 'no-store',
				headers: headers
			};

			if (method !== 'GET') {
				headers['Content-Type'] = 'application/json';
				if (L.env && L.env.token) {
					headers['X-LuCI-Token'] = L.env.token;
					// uhttpd's CGI bridge does not expose custom X-* headers to the
					// Lua controller. Put the CSRF token in the JSON body too; the
					// controller reads body.token before the header fallback.
					var payload = body || {};
					if (payload && typeof payload === 'object' && !Array.isArray(payload)) {
						payload = Object.assign({}, payload, { token: L.env.token });
					}
					options.body = JSON.stringify(payload);
				} else {
					options.body = JSON.stringify(body || {});
				}
			}

			return fetch(url, options).then(function(res) {
				return res.text().then(function(text) {
					var data = null;
					if (text) {
						try { data = JSON.parse(text); } catch (e) { data = null; }
					}

					if (!res.ok) {
						var message = (data && (data.error || data.message)) ||
							(res.status === 403
								? '请求被拒绝（HTTP 403）。登录会话可能已失效，请刷新页面重新登录 LuCI。'
								: '请求失败（HTTP ' + res.status + '）');
						var err = new Error(message);
						err.status = res.status;
						err.code = data && data.code;
						throw err;
					}

					if (!data || typeof data !== 'object')
						throw new Error('服务器返回了无法解析的响应');

					if (data.ok === false) {
						var e2 = new Error(data.error || data.message || '接口返回失败');
						e2.code = data.code;
						throw e2;
					}

					return data;
				});
			}, function(networkErr) {
				var err = new Error('无法连接 LuCI 接口：' + ((networkErr && networkErr.message) || '网络错误'));
				err.kind = 'network';
				throw err;
			});
		}

		function fetchSnapshot() {
			return requestJson('GET', apiUrl('status')).then(function(res) {
				var src = snapshotSource(res);
				if (!src || !Array.isArray(src.devices))
					throw new Error('后端响应缺少 devices 列表');
				return normalizeSnapshot(src);
			});
		}

		/* ---------- Selection helpers ---------- */

		function findDevice(ip) {
			if (!ip || !state.snapshot)
				return null;
			var list = state.snapshot.devices;
			for (var i = 0; i < list.length; i++) {
				if (list[i] && list[i].ip === ip)
					return list[i];
			}
			return null;
		}

		function selectedDevice() {
			var d = findDevice(state.selectedIp);
			if (!d || !isBindable(d))
				return null;
			return d;
		}

		function computeChosenAlias(d) {
			if (!d || deviceState(d) !== 'unbound') {
				state.chosenAlias = '';
				return;
			}
			var free = freeAliases(state.snapshot);
			if (!free.length) {
				state.chosenAlias = '';
				return;
			}
			if (free.indexOf(state.chosenAlias) === -1)
				state.chosenAlias = defaultAlias(state.snapshot, free);
		}

		function ensureSelection() {
			var d = findDevice(state.selectedIp);
			if (!d || !isBindable(d)) {
				state.selectedIp = null;
				state.chosenAlias = '';
				return;
			}
			computeChosenAlias(d);
		}

		function filteredDevices() {
			var snap = state.snapshot;
			if (!snap)
				return [];
			var list = snap.devices.slice().sort(ipSort);
			if (state.filter === 'bound')
				list = list.filter(isBound);
			else if (state.filter === 'unbound')
				list = list.filter(function(d) { return !isBound(d); });

			var q = state.query.trim().toLowerCase();
			if (q) {
				var tokens = q.split(/\s+/);
				list = list.filter(function(d) {
					var hay = [d.name, displayName(d), d.ip, d.mac, d.alias, stateText(deviceState(d))].join(' ').toLowerCase();
					for (var i = 0; i < tokens.length; i++) {
						if (hay.indexOf(tokens[i]) === -1)
							return false;
					}
					return true;
				});
			}
			return list;
		}

		/* ---------- Static shell ---------- */

		function buildShell() {
			return '' +
			'<div class="dv-wrap">' +
				'<div class="dv-head">' +
					'<div class="dv-head-main">' +
						'<h1 class="dv-title">内网设备暴露</h1>' +
						'<p class="dv-desc">为 192.168.1.0/24 内的设备分配 10.10.10.x 别名，即可通过 Tailscale 访问。原内网地址仍可直连。</p>' +
					'</div>' +
					'<div class="dv-head-side">' +
						'<div class="dv-prefix-card">' +
							'<span class="dv-prefix-dot" aria-hidden="true"></span>' +
							'<div class="dv-prefix-text">' +
								'<small>Tailscale 前缀</small>' +
								'<b class="dv-mono">10.10.10.0/24</b>' +
								'<span class="dv-prefix-note">别名池 <span class="dv-mono" data-pool-range>10.10.10.2 – 239</span></span>' +
							'</div>' +
						'</div>' +
						'<div class="dv-head-meta">' +
							'<span class="dv-updated" data-updated>等待首次刷新</span>' +
							'<button type="button" class="dv-btn dv-btn-ghost dv-refresh" data-action="refresh" aria-label="刷新设备状态">' +
								ICON_REFRESH +
								'<span data-refresh-label>刷新</span>' +
							'</button>' +
						'</div>' +
					'</div>' +
				'</div>' +
				'<div class="dv-banners" data-banners></div>' +
				'<div class="dv-stats" role="group" aria-label="设备与地址池概览">' +
					'<div class="dv-stat"><b class="dv-stat-num" data-stat="devices">–</b><span class="dv-stat-label">台设备</span></div>' +
					'<div class="dv-stat"><b class="dv-stat-num" data-stat="bound">–</b><span class="dv-stat-label">台已绑定</span></div>' +
					'<div class="dv-stat" title="空闲可分配的别名数量；已停用设备仍保留并占用其别名"><b class="dv-stat-num" data-stat="free">–</b><span class="dv-stat-label">个空闲别名</span></div>' +
				'</div>' +
				'<section class="dv-panel" aria-labelledby="dv-list-title">' +
					'<h2 class="dv-sr-only" id="dv-list-title">家里设备</h2>' +
					'<div class="dv-toolbar">' +
						'<div class="dv-search-wrap">' +
							ICON_SEARCH +
							'<input id="dv-search" class="dv-search" type="search" placeholder="搜索名称、IP、MAC 或别名…" autocomplete="off" spellcheck="false" aria-label="搜索设备：名称、IP、MAC 或别名">' +
						'</div>' +
						'<div class="dv-filters" role="group" aria-label="筛选设备">' +
							'<button type="button" class="dv-filter" data-action="filter" data-filter="all" aria-pressed="true">全部 <b data-count="all">–</b></button>' +
							'<button type="button" class="dv-filter" data-action="filter" data-filter="bound" aria-pressed="false">已绑定 <b data-count="bound">–</b></button>' +
							'<button type="button" class="dv-filter" data-action="filter" data-filter="unbound" aria-pressed="false">未绑定 <b data-count="unbound">–</b></button>' +
						'</div>' +
						'<span class="dv-result-count" aria-live="polite"><span data-result-count>–</span> 条</span>' +
					'</div>' +
					'<div class="dv-thead" aria-hidden="true">' +
						'<span></span><span>设备 / MAC</span><span>内网 IP</span><span>Tailscale 别名</span><span>状态</span><span>操作</span>' +
					'</div>' +
					'<div class="dv-list" data-list aria-busy="true"></div>' +
				'</section>' +
				'<section class="dv-panel dv-system" aria-labelledby="dv-system-title">' +
					'<div class="dv-system-head">' +
						'<div>' +
							'<h2 class="dv-system-title" id="dv-system-title">原有 10 段地址 <span class="dv-badge dv-badge-readonly">' + ICON_LOCK + '只读</span></h2>' +
							'<p class="dv-system-desc">这些是网络上已有的 10 段地址，不是本插件创建的别名。它们不可停用或解除，也不计入「已绑定」。</p>' +
						'</div>' +
						'<span class="dv-system-count" data-system-count></span>' +
					'</div>' +
					'<div class="dv-system-list" data-system-list></div>' +
				'</section>' +
			'</div>' +
			'<div data-actionbar></div>' +
			'<div class="dv-toast" data-toast role="status" aria-live="polite" aria-atomic="true"></div>' +
			'<div class="dv-sr-only" role="status" aria-live="polite" aria-atomic="true" data-live></div>';
		}

		function ensureStyle() {
			if (document.querySelector('link[data-devportal-style]'))
				return;
			var link = document.createElement('link');
			link.rel = 'stylesheet';
			link.href = L.resource('view/devportal/style.css') +
				(L.env && L.env.resource_version ? '?v=' + encodeURIComponent(L.env.resource_version) : '');
			link.setAttribute('data-devportal-style', '1');
			document.head.appendChild(link);
		}

		/* ---------- HTML builders ---------- */

		function loadingHtml() {
			return '' +
			'<div class="dv-loading" role="status" aria-live="polite">' +
				'<span class="dv-spinner" aria-hidden="true"></span>' +
				'<div><b>正在读取设备与 10 段地址…</b><span>正在合并 DHCP 租约、ARP 邻居表与静态租约，请稍候。</span></div>' +
			'</div>';
		}

		function loadErrorHtml(err) {
			var msg = (err && err.message) || '未知错误';
			var hint = '';
			if (err && err.code === 'backend')
				hint = '<p class="dv-error-hint">请确认后端文件 <code>/usr/share/devportal/core.lua</code> 已安装，且 <code>lua</code>、<code>nft</code>、<code>ip</code> 可用。</p>';
			return '' +
			'<div class="dv-state-block dv-error-block" role="alert">' +
				'<span class="dv-state-icon">' + ICON_ALERT + '</span>' +
				'<b>读取设备状态失败</b>' +
				'<p class="dv-error-msg">' + esc(msg) + '</p>' +
				hint +
				'<button type="button" class="dv-btn dv-btn-primary" data-action="retry">重新读取</button>' +
			'</div>';
		}

		function noDevicesHtml() {
			return '' +
			'<div class="dv-state-block">' +
				'<span class="dv-state-icon">' + ICON_INFO + '</span>' +
				'<b>还没有发现家里设备</b>' +
				'<p>设备出现在 DHCP 租约、静态租约或 ARP 邻居表中后会显示在这里。点击右上角「刷新」重新扫描。</p>' +
			'</div>';
		}

		function noMatchHtml() {
			return '' +
			'<div class="dv-state-block">' +
				'<span class="dv-state-icon">' + ICON_INFO + '</span>' +
				'<b>没有匹配的设备</b>' +
				'<p>清空搜索内容，或换一个筛选条件再试。</p>' +
				'<button type="button" class="dv-btn" data-action="clear-filters">清空搜索与筛选</button>' +
			'</div>';
		}

		function dotHtml(d) {
			var info = onlineInfo(d);
			var title = '';
			if (d && d.neighbor)
				title = ' title="邻居状态：' + esc(d.neighbor) + '"';
			return '<span class="dv-status is-' + info.key + '"' + title + '><i aria-hidden="true"></i>' + info.label + '</span>';
		}

		function aliasCellHtml(d, st) {
			if (st === 'locked') {
				var longNote = d.ip === '192.168.1.252'
					? 'iStoreOS 自身 · 已有 10.10.10.252'
					: '系统地址 · 只读';
				return '<span class="dv-locked-note"><span class="dv-locked-long">' + esc(longNote) + '</span><span class="dv-locked-short">只读</span></span>';
			}
			if (st === 'bound')
				return '<span class="dv-alias-chip is-on">' + esc(d.alias) + '</span>';
			if (st === 'disabled')
				return '<span class="dv-alias-chip is-off">' + esc(d.alias) + '</span><span class="dv-mini-badge is-off">已停用</span>';
			return '<span class="dv-muted">未绑定</span>';
		}

		function opHtml(d, st) {
			if (st === 'locked')
				return '<span class="dv-badge dv-badge-readonly">' + ICON_LOCK + '只读</span>';
			if (st === 'bound')
				return '<span class="dv-op-text">管理 <span aria-hidden="true">›</span></span>';
			if (st === 'disabled')
				return '<span class="dv-op-text">启用 <span aria-hidden="true">›</span></span>';
			return '<span class="dv-op-text">选择 <span aria-hidden="true">›</span></span>';
		}

		function rowHtml(d) {
			var st = deviceState(d);
			var locked = st === 'locked';
			var selected = state.selectedIp === d.ip;
			var name = displayName(d);
			var mac = str(d.mac).trim() || 'MAC 未知';

			var attrs;
			if (locked) {
				attrs = ' aria-disabled="true" title="' + esc((d.ip === '192.168.1.252' ? 'iStoreOS 自身，已有 10.10.10.252' : '系统地址') + '；只读，不能绑定或选择') + '"';
				return '<div class="dv-row dv-row-locked' + (st === 'locked' ? ' is-locked' : '') + '" data-ip="' + esc(d.ip) + '"' + attrs + '>' +
					'<span class="dv-check" aria-hidden="true"></span>' +
					'<span class="dv-device">' +
						'<span class="dv-avatar" aria-hidden="true">' + esc(avatarText(d)) + '</span>' +
						'<span class="dv-device-text">' +
							'<span class="dv-name">' + esc(name) + '</span>' +
							'<span class="dv-mac dv-mono">' + esc(mac) + '</span>' +
						'</span>' +
					'</span>' +
					'<span class="dv-ip dv-mono">' + esc(d.ip) + '</span>' +
					'<span class="dv-alias-cell">' + aliasCellHtml(d, st) + '</span>' +
					'<span class="dv-state">' + dotHtml(d) + '</span>' +
					'<span class="dv-op">' + opHtml(d, st) + '</span>' +
				'</div>';
			}

			attrs = ' type="button" class="dv-row' + (selected ? ' is-selected' : '') + '" data-ip="' + esc(d.ip) + '" data-select-ip="' + esc(d.ip) + '" aria-pressed="' + (selected ? 'true' : 'false') + '"';
			return '<button' + attrs + '>' +
				'<span class="dv-check" aria-hidden="true">✓</span>' +
				'<span class="dv-device">' +
					'<span class="dv-avatar" aria-hidden="true">' + esc(avatarText(d)) + '</span>' +
					'<span class="dv-device-text">' +
						'<span class="dv-name">' + esc(name) + '</span>' +
						'<span class="dv-mac dv-mono">' + esc(mac) + '</span>' +
					'</span>' +
				'</span>' +
				'<span class="dv-ip dv-mono">' + esc(d.ip) + '</span>' +
				'<span class="dv-alias-cell">' + aliasCellHtml(d, st) + '</span>' +
				'<span class="dv-state">' + dotHtml(d) + '</span>' +
				'<span class="dv-op">' + opHtml(d, st) + '</span>' +
			'</button>';
		}

		function buildListHtml() {
			if (!state.snapshot) {
				if (state.loadError)
					return loadErrorHtml(state.loadError);
				return loadingHtml();
			}
			if (!state.snapshot.devices.length)
				return noDevicesHtml();
			var items = filteredDevices();
			if (!items.length)
				return noMatchHtml();
			return items.map(rowHtml).join('');
		}

		function sysRowHtml(s) {
			var name = str(s.name).trim() || '原有 10 段地址';
			return '' +
			'<div class="dv-sys-row">' +
				'<span class="dv-sys-lock" aria-hidden="true">' + ICON_LOCK + '</span>' +
				'<span class="dv-sys-main">' +
					'<b class="dv-sys-name">' + esc(name) + '</b>' +
					'<span class="dv-sys-ip dv-mono">' + esc(s.ip) + '</span>' +
				'</span>' +
				'<span class="dv-sys-source">' + esc(sourceLabel(s.source)) + '</span>' +
				'<span class="dv-sys-badges">' +
					'<span class="dv-badge dv-badge-sys">系统地址</span>' +
					'<span class="dv-badge dv-badge-readonly">只读</span>' +
				'</span>' +
			'</div>';
		}

		function buildSystemHtml() {
			if (!state.snapshot)
				return '';
			var system = state.snapshot.system.slice().sort(ipSort);
			if (!system.length)
				return '<div class="dv-system-empty">没有发现原有的 10 段地址。</div>';
			return system.map(sysRowHtml).join('');
		}

		function buildBannersHtml() {
			var items = [];
			if (state.snapshot && configDisabled(state.snapshot)) {
				items.push('<div class="dv-banner dv-banner-warn" role="status">' + ICON_ALERT +
					'<div><b>插件总开关已关闭</b><span>当前只能只读查看状态，绑定与启用会被后端拒绝；请在 /etc/config/devportal 中将 <code>enabled</code> 设为 <code>1</code> 并重启 devportal 服务。</span></div></div>');
			}
			if (state.warning) {
				items.push('<div class="dv-banner dv-banner-warn" role="status">' + ICON_ALERT +
					'<div><b>刷新失败</b><span>' + esc(state.warning) + '（当前显示的是上一次成功读取的数据）</span></div>' +
					'<button type="button" class="dv-btn dv-btn-small" data-action="retry">重试</button></div>');
			}
			return items.join('');
		}

		function buildActionBarHtml() {
			var d = selectedDevice();
			if (!d)
				return '';

			var ip = d.ip;
			var st = deviceState(d);
			var busy = state.busyIp === ip;
			var free = (st === 'unbound' || st === 'bound') ? freeAliases(state.snapshot) : [];
			var noFree = st === 'unbound' && !free.length;
			var dis = busy ? ' disabled' : '';
			var cancelBtn = '<button type="button" class="dv-icon-btn" data-action="cancel" aria-label="取消选择"' + dis + '>×</button>';
			var eyebrow = st === 'bound' ? '已绑定' : (st === 'disabled' ? '已停用' : '已选中');
			var copy = '<div class="dv-action-copy">' +
				'<span class="dv-eyebrow dv-action-eyebrow">' + eyebrow + '</span>' +
				'<b class="dv-action-name">' + esc(displayName(d)) + '</b>' +
				'<span class="dv-mono dv-action-ip">' + esc(ip) + '</span>' +
			'</div>';

			var controls = '';

			if (st === 'bound') {
				var changeOptions = '<option value="' + esc(d.alias) + '" selected>' + esc(d.alias) + ' · 当前</option>';
				changeOptions += free.map(function(alias) {
					return '<option value="' + esc(alias) + '">' + esc(alias) + '</option>';
				}).join('');
				var aliasSelectDisabled = (busy || !free.length) ? ' disabled' : '';
				var aliasSelectTitle = free.length ? '选择其他别名会立即更换' : '没有空闲别名可更换';
				controls = '<div class="dv-action-controls">' +
					'<select id="dv-alias" class="dv-select" data-role="bound-alias-select" data-ip="' + esc(ip) + '" aria-label="Tailscale 别名，选择其他别名会立即更换" title="' + aliasSelectTitle + '"' + aliasSelectDisabled + '>' + changeOptions + '</select>' +
					'<button type="button" class="dv-switch" role="switch" aria-checked="true" data-action="toggle-switch" data-ip="' + esc(ip) + '" aria-label="启用映射：' + esc(d.alias) + ' → ' + esc(ip) + '（当前已启用）"' + dis + '><span class="dv-switch-thumb" aria-hidden="true"></span></button>' +
					'<span class="dv-switch-label" aria-hidden="true">' + (busy ? '处理中…' : '已启用') + '</span>' +
					cancelBtn +
				'</div>';
			} else if (st === 'disabled') {
				controls = '<div class="dv-action-controls">' +
					'<span class="dv-alias-chip is-off dv-action-alias">' + esc(d.alias) + '</span>' +
					'<button type="button" class="dv-switch" role="switch" aria-checked="false" data-action="toggle-switch" data-ip="' + esc(ip) + '" aria-label="启用映射：' + esc(d.alias) + ' → ' + esc(ip) + '（当前已停用）"' + dis + '><span class="dv-switch-thumb" aria-hidden="true"></span></button>' +
					'<span class="dv-switch-label" aria-hidden="true">' + (busy ? '处理中…' : '已停用') + '</span>' +
					cancelBtn +
				'</div>';
			} else if (noFree) {
				controls = '<div class="dv-action-controls">' +
					'<span class="dv-pool-empty">' + ICON_ALERT + '10 段地址池已用完，没有空闲别名可分配。</span>' +
					cancelBtn +
				'</div>';
			} else {
				var chosen = state.chosenAlias;
				if (!chosen || free.indexOf(chosen) === -1)
					chosen = defaultAlias(state.snapshot, free);
				var options = free.map(function(alias) {
					return '<option value="' + esc(alias) + '"' + (alias === chosen ? ' selected' : '') + '>' + esc(alias) + '</option>';
				}).join('');
				controls = '<div class="dv-action-controls">' +
					'<label class="dv-alias-label" for="dv-alias">绑定到 10 段</label>' +
					'<select id="dv-alias" class="dv-select" data-role="alias-select" aria-label="选择 10 段别名"' + dis + '>' + options + '</select>' +
					'<button type="button" class="dv-btn dv-btn-primary" data-action="bind" data-ip="' + esc(ip) + '"' + dis + '>' + (busy ? '绑定中…' : '确认绑定') + '</button>' +
					cancelBtn +
				'</div>';
			}

			var errHtml = state.actionError
				? '<div class="dv-action-error" role="alert">' + ICON_ALERT + '<span>' + esc(state.actionError) + '</span></div>'
				: '';

			return '<div class="dv-actionbar' + (noFree ? ' is-warning' : '') + '" role="region" aria-label="' + (st === 'bound' ? '已绑定设备操作' : st === 'disabled' ? '已停用设备操作' : '选中设备绑定操作') + '"' + (busy ? ' aria-busy="true"' : '') + '>' +
				'<div class="dv-action-row">' + copy + controls + '</div>' +
				errHtml +
			'</div>';
		}

		/* ---------- Rendering ---------- */

		function renderStats() {
			var snap = state.snapshot;
			var values = { devices: '–', bound: '–', free: '–' };
			if (snap) {
				values.devices = snap.devices.length;
				values.bound = snap.devices.filter(isBound).length;
				values.free = (snap.pool && typeof snap.pool.free === 'number')
					? snap.pool.free
					: freeAliases(snap).length;
			}
			['devices', 'bound', 'free'].forEach(function(key) {
				var el = root.querySelector('[data-stat="' + key + '"]');
				if (el)
					el.textContent = String(values[key]);
			});
		}

		function renderPoolRange() {
			if (!poolRangeEl)
				return;
			var range = poolRange(state.snapshot && state.snapshot.pool);
			poolRangeEl.textContent = ALIAS_PREFIX + range.start + ' – ' + range.end;
		}

		function renderFilters() {
			var snap = state.snapshot;
			var devices = snap ? snap.devices : [];
			var bound = devices.filter(isBound).length;
			var counts = {
				all: snap ? devices.length : '–',
				bound: snap ? bound : '–',
				unbound: snap ? devices.length - bound : '–'
			};
			var buttons = root.querySelectorAll('.dv-filter');
			for (var i = 0; i < buttons.length; i++) {
				var key = buttons[i].getAttribute('data-filter');
				buttons[i].setAttribute('aria-pressed', key === state.filter ? 'true' : 'false');
				var b = buttons[i].querySelector('[data-count]');
				if (b)
					b.textContent = String(counts[key] != null ? counts[key] : '–');
			}
			var rc = root.querySelector('[data-result-count]');
			if (rc)
				rc.textContent = snap ? String(filteredDevices().length) : '–';
		}

		function renderBanners(force) {
			var html = buildBannersHtml();
			if (force || html !== lastBannerHtml) {
				bannersEl.innerHTML = html;
				lastBannerHtml = html;
			}
		}

		function renderSystem(force) {
			var snap = state.snapshot;
			// Only show the read-only section once we have a snapshot to fill it.
			if (systemSectionEl)
				systemSectionEl.hidden = !snap;
			var html = buildSystemHtml();
			if (force || html !== lastSystemHtml) {
				systemEl.innerHTML = html;
				lastSystemHtml = html;
			}
			if (systemCountEl)
				systemCountEl.textContent = snap && snap.system.length ? snap.system.length + ' 个地址' : '';
		}

		function renderList(force) {
			var html = buildListHtml();
			var active = document.activeElement;
			var activeRowIp = (active && active.classList && active.classList.contains('dv-row') && root.contains(active))
				? active.getAttribute('data-ip')
				: null;
			if (force || html !== lastListHtml) {
				listEl.innerHTML = html;
				lastListHtml = html;
				if (activeRowIp)
					focusRow(activeRowIp);
			}
			listEl.setAttribute('aria-busy', (state.loading || state.refreshing || !!state.busyIp) ? 'true' : 'false');
		}

		function focusInRoot(el) {
			if (!el || typeof el.focus !== 'function')
				return;
			try { el.focus({ preventScroll: true }); } catch (e) { el.focus(); }
		}

		function findRow(ip) {
			var rows = root.querySelectorAll('button.dv-row');
			for (var i = 0; i < rows.length; i++) {
				if (rows[i].getAttribute('data-ip') === ip)
					return rows[i];
			}
			return null;
		}

		function focusRow(ip) {
			var row = findRow(ip);
			if (row)
				focusInRoot(row);
			return row;
		}

		function focusFirstAction() {
			var focusable = actionMount.querySelector('select:not([disabled]), button:not([disabled])');
			if (focusable)
				focusInRoot(focusable);
		}

		function focusAfterAction(intent, ok) {
			if (!selectedDevice()) {
				if (state.selectedIp)
					focusRow(state.selectedIp);
				return;
			}
			var el = null;
			if (ok) {
				el = actionMount.querySelector('.dv-switch:not([disabled])') ||
					actionMount.querySelector('button:not([disabled]), select:not([disabled])');
			} else {
				var selector = intent === 'bind'
					? '[data-action="bind"]'
					: (intent === 'change-alias' ? 'select[data-role="bound-alias-select"]' : '[data-action="toggle-switch"]');
				el = actionMount.querySelector(selector + ':not([disabled])') ||
					actionMount.querySelector('button:not([disabled]), select:not([disabled])');
			}
			if (el)
				focusInRoot(el);
		}

		function restoreActionFocus(action) {
			var el = null;
			if (action) {
				el = actionMount.querySelector('[data-action="' + action + '"]:not([disabled])');
				if (!el && action === 'unbind')
					el = actionMount.querySelector('.dv-switch:not([disabled])');
			}
			if (!el)
				el = actionMount.querySelector('button:not([disabled]), select:not([disabled])');
			if (el)
				focusInRoot(el);
		}

		function renderActionBar(force) {
			var html = buildActionBarHtml();
			var mount = actionMount;
			var previous = mount.firstElementChild;
			var active = document.activeElement;
			var inBar = !!(active && previous && previous.contains(active));
			var activeAction = inBar ? (active.getAttribute('data-action') || '') : '';

			if (force || html !== lastActionHtml) {
				mount.innerHTML = html;
				lastActionHtml = html;
				root.classList.toggle('has-actionbar', !!html);
				if (inBar && html)
					restoreActionFocus(activeAction);
			}
		}

		function updateRefreshUi() {
			var btn = root.querySelector('[data-action="refresh"]');
			var label = root.querySelector('[data-refresh-label]');
			var busy = state.loading || state.refreshing || !!state.busyIp;
			if (btn) {
				btn.disabled = busy;
				btn.classList.toggle('is-loading', state.loading || state.refreshing);
				btn.setAttribute('aria-busy', (state.loading || state.refreshing) ? 'true' : 'false');
			}
			if (label)
				label.textContent = (state.loading || state.refreshing) ? '刷新中…' : '刷新';

			if (updatedEl) {
				var text = '等待首次刷新';
				if (state.loading && !state.snapshot)
					text = '读取中…';
				else if (state.lastRefresh)
					text = '上次刷新 ' + formatClock(state.lastRefresh);
				else if (state.loadError)
					text = '读取失败';
				updatedEl.textContent = text;
				if (state.snapshot && state.snapshot.updated_at)
					updatedEl.title = '状态文件更新于 ' + state.snapshot.updated_at;
				else
					updatedEl.removeAttribute('title');
			}
		}

		function syncBusy() {
			var busy = !!state.busyIp;
			root.classList.toggle('is-busy', busy);
			listEl.setAttribute('aria-busy', (busy || state.loading || state.refreshing) ? 'true' : 'false');
			updateRefreshUi();
		}

		function renderAll(force) {
			renderStats();
			renderPoolRange();
			renderFilters();
			renderBanners(force);
			renderSystem(force);
			renderList(force);
			renderActionBar(force);
			updateRefreshUi();
		}

		/* ---------- Toast + live announcements ---------- */

		function announce(message) {
			if (!liveEl)
				return;
			liveEl.textContent = '';
			window.setTimeout(function() { liveEl.textContent = message; }, 30);
		}

		function showToast(message, bad) {
			if (!toastEl)
				return;
			toastEl.textContent = message;
			toastEl.classList.toggle('is-bad', !!bad);
			toastEl.classList.add('is-visible');
			window.clearTimeout(toastTimer);
			toastTimer = window.setTimeout(function() {
				toastEl.classList.remove('is-visible');
			}, bad ? 4500 : 3000);
		}

		/* ---------- Loading / refreshing ---------- */

		function applySnapshot(snap) {
			state.snapshot = snap;
			state.loadError = null;
			state.warning = null;
			state.loading = false;
			state.refreshing = false;
			state.lastRefresh = new Date();
			ensureSelection();
		}

		function refresh(options) {
			options = options || {};

			if (options.silent) {
				if (state.loading || state.refreshing || state.busyIp || (typeof document !== 'undefined' && document.hidden))
					return Promise.resolve(null);
				return fetchSnapshot().then(function(snap) {
					if (root.isConnected === false)
						return null;
					applySnapshot(snap);
					renderAll();
					return snap;
				}).catch(function(err) {
					if (root.isConnected === false)
						return null;
					var msg = (err && err.message) || '无法读取设备状态';
					if (state.snapshot && state.warning !== msg) {
						state.warning = msg;
						renderBanners(true);
					}
					return null;
				});
			}

			if (state.refreshing || state.busyIp)
				return Promise.resolve(null);

			if (options.initial) {
				state.loading = true;
				state.loadError = null;
			} else {
				state.refreshing = true;
			}
			state.warning = null;
			renderAll();
			syncBusy();

			return fetchSnapshot().then(function(snap) {
				applySnapshot(snap);
				// A successful manual/initial refresh supersedes any stale
				// action error from an earlier attempt. Silent refreshes fired
				// right after a failed bind keep the error visible.
				state.actionError = null;
				renderAll();
				syncBusy();
				return snap;
			}).catch(function(err) {
				state.loading = false;
				state.refreshing = false;
				if (state.snapshot) {
					state.warning = (err && err.message) || '无法读取设备状态';
				} else {
					state.loadError = {
						message: (err && err.message) || '无法读取设备状态',
						code: (err && err.code) || ''
					};
				}
				renderAll();
				syncBusy();
				if (options.manual)
					showToast('刷新失败：' + ((err && err.message) || '未知错误'), true);
				return null;
			});
		}

		/* ---------- Toggle (bind / unbind / switch) ---------- */

		function doToggle(ip, enabled, alias, intent) {
			if (state.busyIp)
				return;

			state.busyIp = ip;
			state.actionError = null;
			state.focusIntent = intent || 'toggle-switch';
			syncBusy();
			renderActionBar(true);

			var payload = { ip: ip, enabled: !!enabled };
			if (enabled && alias)
				payload.alias = alias;

			requestJson('POST', apiUrl('toggle'), payload).then(function(res) {
				var raw = snapshotSource(res);
				if (!raw || !Array.isArray(raw.devices))
					throw new Error('后端响应缺少 devices 列表');

				var snap = normalizeSnapshot(raw);
				state.busyIp = null;
				state.actionError = null;
				applySnapshot(snap);
				renderAll();
				syncBusy();

				var okMsg = str(res.message);
				if (intent === 'change-alias' && enabled) {
					okMsg = '已更换别名：' + str(res.alias || alias || '') + ' → ' + ip;
				} else if (!enabled) {
					okMsg = '已停用：' + str(res.alias || '') + ' → ' + ip;
				} else if (!okMsg) {
					okMsg = '已绑定：' + str(res.alias || alias || '') + ' → ' + ip;
				}
				showToast(okMsg, false);
				focusAfterAction(state.focusIntent, true);
				state.focusIntent = null;
			}).catch(function(err) {
				var message = (err && err.message) || '操作失败';
				state.busyIp = null;
				state.actionError = message;
				renderAll();
				syncBusy();
				showToast('操作失败：' + message, true);
				focusAfterAction(state.focusIntent, false);
				state.focusIntent = null;

				// A conflict / apply failure may mean the backend state moved on
				// (e.g. the recommended alias was just taken). Re-read it quietly;
				// a 400 validation error needs no refresh.
				if (!err || err.status !== 400)
					refresh({ silent: true });
			});
		}

		/* ---------- Selection / actions ---------- */

		function updateRowSelection() {
			var rows = root.querySelectorAll('button.dv-row');
			for (var i = 0; i < rows.length; i++) {
				var selected = rows[i].getAttribute('data-ip') === state.selectedIp;
				rows[i].classList.toggle('is-selected', selected);
				rows[i].setAttribute('aria-pressed', selected ? 'true' : 'false');
			}
		}

		function selectDevice(ip, viaKeyboard) {
			if (state.busyIp)
				return;
			var d = findDevice(ip);
			if (!d || !isBindable(d))
				return;

			if (state.selectedIp !== ip) {
				state.selectedIp = ip;
				state.actionError = null;
				state.chosenAlias = '';
				computeChosenAlias(d);
				updateRowSelection();
				renderActionBar(true);
				var st = deviceState(d);
				var aliasNote = d.alias ? ('，别名 ' + d.alias) : '';
				announce('已选中 ' + displayName(d) + ' ' + ip + '，' + stateText(st) + aliasNote + '。');
			}
			if (viaKeyboard)
				focusFirstAction();
		}

		function cancelSelection() {
			if (state.busyIp)
				return;
			var ip = state.selectedIp;
			state.selectedIp = null;
			state.chosenAlias = '';
			state.actionError = null;
			updateRowSelection();
			renderActionBar(true);
			if (ip) {
				focusRow(ip);
				announce('已取消选择。');
			}
		}

		function setFilter(filter) {
			if (filter !== 'all' && filter !== 'bound' && filter !== 'unbound')
				return;
			if (state.filter === filter)
				return;
			state.filter = filter;
			renderFilters();
			renderList();
		}

		function clearFilters() {
			state.query = '';
			state.filter = 'all';
			if (searchInput)
				searchInput.value = '';
			renderFilters();
			renderList(true);
			if (searchInput)
				focusInRoot(searchInput);
		}

		function handleAction(action, el) {
			if (action === 'filter') {
				setFilter(el.getAttribute('data-filter'));
				return;
			}
			if (action === 'refresh') {
				if (!state.busyIp)
					refresh({ manual: true });
				return;
			}
			if (action === 'retry') {
				if (state.busyIp)
					return;
				if (state.snapshot)
					refresh({ manual: true });
				else
					refresh({ initial: true });
				return;
			}
			if (action === 'clear-filters') {
				clearFilters();
				return;
			}
			if (state.busyIp)
				return;

			if (action === 'cancel') {
				cancelSelection();
				return;
			}

			var d = selectedDevice();
			if (!d)
				return;

			if (action === 'bind') {
				if (deviceState(d) !== 'unbound')
					return;
				var free = freeAliases(state.snapshot);
				if (!free.length) {
					state.actionError = '10 段地址池已用完，没有空闲别名可分配。';
					renderActionBar(true);
					return;
				}
				var alias = state.chosenAlias;
				if (!alias || free.indexOf(alias) === -1) {
					alias = defaultAlias(state.snapshot, free);
					state.chosenAlias = alias;
				}
				doToggle(d.ip, true, alias, 'bind');
				return;
			}

			if (action === 'toggle-switch') {
				var st = deviceState(d);
				if (st === 'bound')
					doToggle(d.ip, false, null, 'toggle-switch');
				else if (st === 'disabled')
					doToggle(d.ip, true, null, 'toggle-switch');
				return;
			}
		}

		/* ---------- Event wiring (delegated; survives re-renders) ---------- */

		root.addEventListener('click', function(ev) {
			var target = ev.target;
			if (!target || !target.closest)
				return;

			var row = target.closest('[data-select-ip]');
			if (row && root.contains(row)) {
				ev.preventDefault();
				if (state.busyIp)
					return;
				selectDevice(row.getAttribute('data-select-ip'), ev.detail === 0);
				return;
			}

			var actionEl = target.closest('[data-action]');
			if (!actionEl || !root.contains(actionEl))
				return;
			if (actionEl.disabled)
				return;
			handleAction(actionEl.getAttribute('data-action'), actionEl);
		});

		root.addEventListener('input', function(ev) {
			if (ev.target && ev.target.id === 'dv-search') {
				state.query = ev.target.value || '';
				renderFilters();
				renderList();
			}
		});

		root.addEventListener('search', function(ev) {
			if (ev.target && ev.target.id === 'dv-search') {
				state.query = ev.target.value || '';
				renderFilters();
				renderList();
			}
		});

		root.addEventListener('change', function(ev) {
			var role = ev.target && ev.target.getAttribute ? ev.target.getAttribute('data-role') : '';
			if (role === 'bound-alias-select') {
				var aliasIp = ev.target.getAttribute('data-ip');
				var aliasDevice = findDevice(aliasIp);
				var aliasValue = ev.target.value || '';
				if (aliasDevice && deviceState(aliasDevice) === 'bound' &&
					aliasValue && aliasValue !== aliasDevice.alias) {
					doToggle(aliasDevice.ip, true, aliasValue, 'change-alias');
				}
				return;
			}
			if (role === 'alias-select') {
				state.chosenAlias = ev.target.value || '';
				if (state.actionError) {
					state.actionError = null;
					renderActionBar(true);
				}
			}
		});

		root.addEventListener('keydown', function(ev) {
			var key = ev.key || '';
			if (key === 'Escape' || key === 'Esc') {
				if (state.selectedIp && !state.busyIp) {
					ev.preventDefault();
					ev.stopPropagation();
					cancelSelection();
				}
			}
		});

		/* ---------- Boot ---------- */

		renderAll(true);
		syncBusy();

		Promise.resolve().then(function() {
			refresh({ initial: true });
		});

		var pollFn = function() {
			if (!root.isConnected) {
				poll.remove(pollFn);
				return Promise.resolve();
			}
			return refresh({ silent: true });
		};
		poll.add(pollFn, POLL_INTERVAL);

		self.dvRoot = root;
		return root;
	}
});
