# luci-app-devportal 设计文档

> 当前版本为 0.2.0-1。已完成 M1–M4，验证范围见第 14 节。示例 MAC 为模拟值，内网 IP 保留原地址规划。
> 构建说明见 [docs/BUILD.md](docs/BUILD.md)。
> 关联文件：[README.md](README.md)、[界面原型](docs/ui-prototype/index.html)

## 1. 背景

家里网络里有两组常用地址：

| 位置 | 网段 | 典型地址 |
| --- | --- | --- |
| 家里 LAN（iStoreOS `br-lan`） | `192.168.1.0/24` | iStoreOS `192.168.1.252`、电视、音箱、摄像头等 |
| PVE / iStoreOS 管理段 | `10.10.10.0/24` | PVE `10.10.10.254`、iStoreOS `10.10.10.252`、HomeAssistant `10.10.10.253` |

PVE 上运行着 Tailscale 子网路由，已经宣告 `10.10.10.0/24` 和
`192.168.1.0/24`。但在当前使用场景里，公司网络本身也是
`192.168.1.0/24`（例如 Mac 的公司地址是 `192.168.1.8`）。系统会优先使用
本地直连路由访问 `192.168.1.x`，Tailscale 的 192 子网路由不会生效。

因此，访问 `10.10.10.252` 没问题，访问家里的原始
`192.168.1.x` 却到不了家。

本插件要解决的是：**不改变 Tailscale 和原有网络，只把选中的家里设备在
`10.10.10.0/24` 里分配一个不冲突的别名，让 Tailscale 客户端始终访问 10 段的
别名。**

## 2. 目标与非目标

### 目标

- 在 LuCI 中提供“服务 → 内网设备暴露”页面。
- 展示从 DHCP 租约、静态租约、ARP 表发现的全部 `192.168.1.x` 设备。
- 让用户选中一台设备，从空闲的 10 段别名池中给它绑定一个固定别名。
- 通过 LuCI 的开关即时启用或解除映射，无需重启网络或 Tailscale。
- 重启 iStoreOS 后按已保存的状态恢复映射。
- 独立、只读地展示已有的 10 段地址，包括 `10.10.10.252`（iStoreOS 管理口）、
  `10.10.10.253`（HomeAssistant）、`10.10.10.254`（PVE）。
- 不依赖额外的 8099 端口或第二套口令，复用 LuCI 管理员登录。
- 不修改 PVE、Tailscale 宣告、iStoreOS 的 `fw4` 规则或原 `192.168.1.0/24` 路由。

### 非目标

- 不是端口转发 / 反向代理：绑定的是 1:1 的 IPv4 地址，设备自己的服务端口保持原样。
- 不提供“关闭开关后，从家里 10 段也不能访问真实 192 地址”的强 ACL。插件只管理
  别名入口，原有 10 → 192 直连路径（例如 HomeAssistant 使用的路径）保持不变。
- 不处理 IPv6。
- 不修改 PVE 上 Tailscale 的路由宣告，也不为每个别名逐条宣告 `/32`。
- 不把 LuCI 或别名入口暴露到公网。
- 不打算兼容所有 OpenWrt 版本；第一版以当前家里的 iStoreOS 24.10 / LuCI 25.100 为准。

## 3. 术语

| 术语 | 含义 |
| --- | --- |
| 真实地址 | 家里设备的 `192.168.1.x` |
| 别名 / 映射地址 | 分配给设备的 `10.10.10.x`，位于池内 |
| 托管绑定 | 由本插件创建、可开关或解除的 `别名 → 真实地址` 映射 |
| 原有 10 段地址 | 不是本插件创建的 10 段地址，如 `.252`、`.253`、`.254`；只读展示 |
| 别名池 | `10.10.10.2–239`，共 238 个可用地址 |
| 系统地址 | 别名池以外的 10.10.10.0/24 地址，只读 |

## 4. 网络拓扑与假设

```text
公司电脑 / 手机
   │  Tailscale（公司本地 192.168.1.0/24 与家里冲突）
   ▼
PVE: tailscale0 + vmbr0 10.10.10.254/24
   │  Tailscale 只负责宣告 10.10.10.0/24；PVE 把 10 段送到 iStoreOS
   ▼
iStoreOS eth0: 10.10.10.252/24
   │  DNAT：10.10.10.128 → 192.168.1.161
   │  SNAT：回程源地址 → 192.168.1.252
   ▼
iStoreOS br-lan: 192.168.1.252/24
   ▼
家里设备 192.168.1.161
```

依赖的现场条件：

- PVE 的 Tailscale 已批准且正在宣告 `10.10.10.0/24`。
- PVE 的 `vmbr0` 为 `10.10.10.254/24`，iStoreOS 的 `eth0` 接在同一桥。
- iStoreOS 的 `br-lan` 为 `192.168.1.252/24`，并运行 LAN 侧 DHCP。
- iStoreOS 的 `mgmt` 在 `lan` 防火墙区，`fw4` 当前允许 `lan → lan` 转发。
- iStoreOS 用 `nft`（`fw4`）管理防火墙；`ip` 来自 iproute2。
- `10.10.10.2–239` 作为插件保留地址池；`.251`（go2rtc）与 `.252–254` 不参与绑定。

实现时需要能自动检测到这些值，并在不符合时给出错误，而不是硬编码执行破坏性操作。

## 5. 地址规划

### 5.1 托管别名池

```text
10.10.10.2   ─┬─ 空闲
10.10.10.3    ├─ 已绑定：192.168.1.173
10.10.10.4    └─ 已绑定：192.168.1.78
...
10.10.10.239
```

- 池范围：`pool_start=10.10.10.2`、`pool_end=10.10.10.239`。
- 首次绑定某个设备时，从池里分配地址并写入状态。
- 关闭开关（停用）时，别名仍保留在该设备的状态里，下次启用可复用。
- 一个别名同时只能指向一个真实 IP，一个真实 IP 同时只能有一个别名。
- 分配前检查所有状态中的已占用别名以及主机网卡上的 `/32`；不得与固定地址冲突。
- 池耗尽时返回明确错误，不覆盖已有绑定。
- `.252`（iStoreOS）、`.253`（HomeAssistant）、`.254`（PVE）以及 `.0/.255`
  永远不进入可分配池。

### 5.2 原有 10 段地址只读展示

`.252` 不是映射出来的，它是 iStoreOS 的 `eth0` 原生接口地址；同一个
iStoreOS 还有 `br-lan` 上的 `192.168.1.252`。`.253` 和 `.254` 是网络上已有
的主机。

页面把这部分放在独立的“原有 10 段地址 · 只读”区域：

- 不显示开关，不显示“解除绑定”，不进入“已绑定”计数。
- 行上带有“系统地址 / 只读”标记。
- 数据来源：本机 `ip -4 addr` 得到的接口地址、`ip -4 neigh` 得到的 10 段邻居；
  标签（如 `iStoreOS 管理口`、`HomeAssistant`、`PVE`）可以通过配置补充。
- 第一次使用时，“已绑定”是 0 台；只读区域可以展示 `.252`、`.253`、`.254`。
- 192 设备列表里如果出现 `192.168.1.252`（iStoreOS 自身），保留这一行但不能
  选中绑定，并标注“iStoreOS 自身 · 已有 10.10.10.252”。

## 6. 用户体验

### 6.1 入口与整体

LuCI 菜单位置：`服务 → 内网设备暴露`。

页面以设备清单为基线方案（原型方案 A）：

1. 顶部显示 10 段前缀 `10.10.10.0/24`、设备数、已绑定数、空闲别名数。
2. 工具条有搜索输入（名称 / IP / MAC / 别名）和筛选（全部 / 已绑定 / 未绑定）。
3. 一张表展示所有设备：头像、名称、MAC、家里地址、10 段别名、在线状态。
4. 点击一行后，页面底部出现操作条：
   - 未绑定：选择 10 段地址下拉框 + “确认绑定” + 取消；
   - 已绑定：当前别名下拉框（选中其他空闲别名即更换）+ 启用开关 + 取消。
5. 原有 10 段地址单独显示、只读。
6. 空状态、搜索无结果、地址池耗尽、操作失败都有明确提示。

原型还探索了 B“左右分栏地址簿”和 C“两步向导”，见
[docs/ui-prototype/index.html](docs/ui-prototype/index.html)。实现以 A 为基线，
不把三个方案都做成生产功能。

### 6.2 绑定流程

```text
用户点击 192.168.1.161
   → 显示底部操作条，默认选中第一个空闲别名 10.10.10.2
   → 点击“确认绑定”
   → 后端校验：IP 合法、别名空闲、没有重复占用
   → 写 state.json → 应用 nft 规则与 /32 地址
   → 成功提示“已绑定：10.10.10.128 → 192.168.1.161”
   → 行上显示别名
```

失败时保持上一次可用状态，并显示后端返回的错误。开关请求发出到返回期间按钮禁用，
避免重复提交。

### 6.2.1 更换别名

- 已绑定设备的当前别名在操作栏中是一个下拉框，选中其他空闲别名即立即调用
  `toggle(enabled=true, alias=新别名)`。
- 后端校验池范围、占用与 `/32` 冲突后直接替换 state 并重写 nft 规则，
  **不需要先停用或解除绑定**。
- 名称被其它设备占用、不在池内或池耗尽时，保持原别名不变并显示后端错误。

### 6.3 停用

- 开关是启用/停用的唯一入口：先删除 iStoreOS `eth0` 上的别名 `/32`，再移除对应 DNAT 规则。
- 状态里的别名保留，设备变为“已停用”；重新打开开关复用同一个别名。
- 操作栏不再提供“解除绑定 / 重新启用 / 更换别名”按钮，避免与开关和别名下拉框重复。
- 只读系统地址不可解绑。

### 6.4 初始状态

- “已绑定”数量为 0；
- 所有 192 设备均为未绑定；
- 只读区域显示已有的 10 段地址；
- 不自动导入旧的直连路径，不自动绑定任何设备。

## 7. 数据模型

### 7.1 UCI 配置 `/etc/config/devportal`

```text
config devportal 'main'
    option enabled '1'
    option pool_start '10.10.10.2'
    option pool_end '10.10.10.239'
    option lan_iface 'br-lan'
    option uplink_iface 'eth0'
```

- `enabled`：插件总开关。关闭时移除本插件的 nft 表和 `/32` 地址，但保留状态。
- `pool_start` / `pool_end`：别名池，当前实现要求在预留池
  `10.10.10.2–239` 内，不能包含 `.252–.254`。
- `lan_iface` / `uplink_iface`：用于确定 SNAT 的源地址、添加 `/32` 的接口。
- 已内置 `10.10.10.251`（go2rtc）、`10.10.10.252`（iStoreOS 管理口）、
  `10.10.10.253`（HomeAssistant）、`10.10.10.254`（PVE）的只读标签；其它
  10 段邻居从邻居表读取。可用可选的
  `config system` 段覆盖标签。

### 7.2 运行时状态 `/etc/devportal/state.json`

```json
{
  "version": 1,
  "updated_at": "2026-12-25T14:00:00+08:00",
  "devices": {
    "192.168.1.161": {
      "alias": "10.10.10.128",
      "enabled": true
    },
    "192.168.1.173": {
      "alias": "10.10.10.129",
      "enabled": false
    }
  }
}
```

- `devices` 的键是唯一的真实 IP。
- `alias` 一旦分配就持久保存，不随关闭或解绑自动丢弃。
- `enabled=true` 才会产生 `/32`、DNAT、回程 SNAT。
- 文件权限 0600，目录 0700；写入使用同目录临时文件 + rename。
- 文件损坏时不应继续应用半套规则；报错并保留最后一次有效规则供排查。

### 7.3 页面设备视图

Lua 端返回给页面的设备对象：

```json
{
  "ip": "192.168.1.161",
  "name": "小米网关",
  "mac": "02:DA:7A:00:00:16",
  "online": true,
  "leased": true,
  "neighbor": "REACHABLE",
  "alias": "10.10.10.128",
  "enabled": true,
  "managed": true
}
```

- `managed=false` 的是系统地址等只读条目，页面不显示开关。
- 在线状态来自 ARP 邻居表，仅供参考。

## 8. 设备发现

第一版从以下来源合并，按 IP 去重：

1. `/tmp/dhcp.leases`（dnsmasq 当前租约）：IP、MAC、主机名。
2. `uci show dhcp` 的 `@host` 静态租约：即使是离线设备也能出现在列表。
3. `ip -4 neigh show dev br-lan`：邻居状态、在线判定、补充 MAC。
4. 手动添加设备是后续功能；v0.1 的界面不提供，后端状态模型可容纳 state-only 的 IP。

规则：

- 只接受 `192.168.1.1–254`（排除 `.0`、`.255`、`.252` 作为可绑定目标）。
- 无租约且 ARP 为 `FAILED` / `INCOMPLETE` 的纯失败项不当作设备展示。
- 名称去掉空值；`*`、`?` 视为未命名。
- 在线定义为 `REACHABLE`、`DELAY`、`PROBE` 或 `PERMANENT`；`STALE`
  显示为“最近活跃/有租约”，不能算严格在线。
- 每次页面加载或刷新重新扫描；页面定时刷新状态。

## 9. nftables 与内核地址

### 9.1 启用的映射

每条启用的映射在独立表 `inet devportal` 中产生一条 DNAT：

```nft
table inet devportal {
    chain prerouting {
        type nat hook prerouting priority -105; policy accept;
        ip saddr 10.10.10.0/24 ip daddr 10.10.10.128 dnat ip to 192.168.1.161
    }
    chain postrouting {
        type nat hook postrouting priority 110; policy accept;
        oifname "br-lan" ip saddr 10.10.10.0/24 ip daddr 192.168.1.161 \
            snat ip to 192.168.1.252
    }
}
```

实际生成时，回程 SNAT 以启用设备的真实 IP 集合为条件；没有启用设备时不产生 NAT 规则。

### 9.2 为什么还要 `/32` 地址

PVE 的 `vmbr0` 自己就在 `10.10.10.0/24`。访问别名时，PVE 会直接在 `vmbr0`
上对别名发 ARP，不会把它当成其他网段路由处理。因此除了 DNAT，还必须让
iStoreOS 在 `eth0` 上拥有这个别名地址并回答 ARP：

```text
ip addr add 10.10.10.128/32 dev eth0 label eth0:devportal
```

关闭时对应删除 `/32`。只加 DNAT 不加 `/32` 会看到 PVE ARP 无应答。

### 9.3 为什么回程要 SNAT

Tailscale 子网路由把源地址 NAT 成 PVE 的 `10.10.10.254`。有些设备的默认网关
不是 iStoreOS 的 `192.168.1.252`，如果设备把回包交给其他网关（如
`192.168.1.1`），回程可能丢失。

SNAT 后，设备看到的源地址是 `192.168.1.252`，属于同一网段，回包直接交给
iStoreOS，不再依赖设备的默认网关。

### 9.4 应用顺序与清理

- 启用：先应用 nft 规则，再添加 `/32`。
- 关闭：先删除 `/32`，再移除 nft 规则。
- 启动：由 init 脚本读取 state 后重建表和 `/32`。
- 停止：删除 `inet devportal` 表以及 `eth0` 上池内的 `/32`。
- 只操作 `table inet devportal`，不修改 `fw4`。
- 操作使用锁（如 `/var/lock/devportal.lock`）串行化；先写 state，apply 失败
  则回滚 state 和规则。
- nft 文件生成后先用 `nft -c -f` 校验，再一次性应用。

## 10. 后端代码结构

第一版不引入 Go 或其他运行时，依赖 iStoreOS 自带 LuCI / Lua / nft / ip。

```text
luci-app-devportal/
├── Makefile
└── root/
    ├── usr/share/luci/menu.d/luci-app-devportal.json
    ├── usr/share/rpcd/acl.d/luci-app-devportal.json
    ├── www/luci-static/resources/view/devportal/
    │   ├── main.js
    │   └── style.css
    ├── usr/lib/lua/luci/controller/devportal.lua
    ├── usr/share/devportal/
    │   ├── core.lua
    │   ├── state.lua
    │   ├── devices.lua
    │   ├── rules.lua
    │   ├── config.lua
    │   ├── util.lua
    │   ├── apply_cli.lua
    │   └── apply.sh
    ├── etc/config/devportal
    └── etc/init.d/devportal
```

运行时目录 `/etc/devportal/`（0700）由安装后脚本创建，包含 `state.json`（0600）
以及最近一次成功应用的 `devportal.nft` 备份。

| 单元 | 语言 | 职责 |
| --- | --- | --- |
| `menu.d/*.json` | JSON | LuCI 菜单项、视图路径 |
| `rpcd/acl.d/*.json` | JSON | `luci-app-devportal` ACL 组；菜单和 API 都需要它 |
| `view/devportal/main.js` | JavaScript | 设备列表、选择、搜索、绑定/解除按钮、调用后端 |
| `view/devportal/style.css` | CSS | 列表与底部操作条样式 |
| `controller/devportal.lua` | Lua | 登录后的同源 JSON API，参数校验，调用逻辑模块 |
| `core.lua` | Lua | `snapshot()` / `toggle()` / `apply_current()` / `stop()` 的稳定入口 |
| `state.lua` | Lua | 读取/写入状态、加锁、原子替换 |
| `devices.lua` | Lua | 合并 DHCP / 静态租约 / ARP，生成设备视图 |
| `rules.lua` | Lua | 池分配、生成 nft 内容、调用 `apply.sh`、回滚 |
| `config.lua` / `util.lua` | Lua | 配置加载与校验；纯函数工具 |
| `apply_cli.lua` | Lua | init 可调用的 `apply-current` / `stop` / `snapshot` / `toggle` 入口 |
| `apply.sh` | POSIX shell | 仅执行底层 `nft` / `ip addr` 操作 |
| `/etc/init.d/devportal` | shell / rc.common | 开机应用、停止清理（无常驻进程） |

实际对外接口：

```text
core.snapshot() -> snapshot | nil, err, code
core.toggle(ip, enabled [, alias]) -> result | nil, err, code
core.apply_current() -> ok | nil, err
core.stop()
```

成功响应为 snapshot 字段加 `ip/alias/enabled/bound/changed/message`；snapshot
里的设备对象包含 `ip, name, mac, online, leased, neighbor, expires_in, alias,
enabled, bindable, bound, managed`。失败返回错误码，如 `invalid`、`conflict`、
`disabled`、`state`、`config`、`apply_failed`。

## 11. API 与认证

所有接口都挂在 LuCI 管理员路径下，例如：

```text
GET  /cgi-bin/luci/admin/services/devportal/api/status
POST /cgi-bin/luci/admin/services/devportal/api/toggle
```

请求/响应建议：

```json
{
  "ok": true,
  "devices": [],
  "system": [],
  "pool": { "start": "10.10.10.2", "end": "10.10.10.239", "free": 238 }
}
```

`toggle` 请求（`alias` 可选；`token` 必填）：

```json
{ "ip": "192.168.1.161", "enabled": true, "alias": "10.10.10.130", "token": "…" }
```

认证：

- 直接继承 LuCI 管理员登录态，不增加第二个口令或独立监听端口。
- 状态修改只接受 POST，并校验 LuCI 会话/CSRF 信息；同源请求。
- CSRF token 来自 `L.env.token`（即 `ctx.authtoken`）。**它放在 JSON body 的
  `token` 字段里**；iStoreOS 的 uhttpd CGI 桥不会把自定义 `X-*` 头传给
  controller。`X-LuCI-Token` 头仅作为兼容 fallback 保留。
- 菜单和 API 都声明 `luci-app-devportal` ACL；受限的 LuCI 用户看不到页面，
  直接 POST API 也会被 ACL 拒绝。
- 错误使用明确的 HTTP 状态：参数错误 400、池耗尽/冲突 409、规则应用失败 500，
  并返回可读的中文错误信息。
- 所有 IP 先校验为 IPv4 且落在允许网段；作为外部命令参数时不拼接未验证字符串。

第一版使用 Lua controller 提供 JSON 接口；若后续要完全使用 LuCI 的 rpcd/ubus
风格，可把同一组函数挂到 ucode rpcd 服务上，前端改用 `rpc.declare()`，不改变状态与
规则模型。

## 12. 界面设计

- 基线：清单 + 底部操作条（`docs/ui-prototype/index.html?variant=A`）。
- 视觉：浅色背景、白色设备清单、蓝色强调；只读系统地址使用独立卡片和锁/只读标记。
- 设备列表显示：头像字、名称、MAC、家里地址、10 段别名、在线状态。
- 不展示“10.10.10.252 可解除绑定”的控件。
- 底部操作条固定在选择栏上方，避免与页面底部切换栏重叠是原型事项；
  生产页面没有原型切换栏。
- 键盘可操作：设备行是按钮，开关使用 `role=switch` / `aria-checked`。
- 页面轮询刷新状态（约 12 秒）；手动刷新按钮重新扫描。
- 新分配别名成功后，行内立即更新，并提示完整映射。

更细的交互见原型及其说明。

## 13. 安全与失败处理

- 插件只能由 LuCI 管理员操作；不新增公网监听端口。
- 只读系统地址不能解除、不能用开关覆盖。
- 不自动创建或导入绑定；初始全部关闭。
- 状态目录、口令类文件（本插件无独立口令）和 nft 文件权限收紧。
- 对 `ip`、`nft` 的调用只使用已校验的 IPv4 和固定参数。
- 每次写状态前加锁；避免两个浏览器请求并发产生重复别名或覆盖。
- apply 失败时回滚 state 并尽力恢复上一次规则；日志写入系统日志供 `logread` 查看。
- 不碰 `fw4`、不重启 Tailscale、不删除 `192.168.1.0/24` 的现有路由。
- 设备离线不等于设备防火墙允许访问；映射只解决 L3 的地址转换与回程问题。

## 14. 测试与验收

### 单元/静态

- IP / 网段 / 保留地址校验。
- 池分配：跳过已用别名，保留 `.252–.254`，池耗尽报错。
- 状态往返：关闭后保留别名；重新开启复用；重复绑定不产生第二个别名。
- 规则渲染：只渲染 enabled 设备；回程 SNAT 只覆盖启用目标；无启用设备时没有 NAT 规则。
- 失败回滚：模拟 nft 校验失败，state 不应变成成功状态。

### 现场集成（iStoreOS + PVE + Tailscale）

1. 安装后首次打开：已绑定 0；只读区域有 `.251`（go2rtc）、`.252`、`.253`、`.254`；没有可点击的
   `.252` 开关。
2. 选择一台有 HTTP 服务的设备（例如 `192.168.1.161`）绑定 `10.10.10.128`。
3. 在 PVE 上访问 `http://10.10.10.128` 返回 200；在公司 Mac（本地
   `192.168.1.8/24`）也返回 200，并确认路由走 Tailscale。
4. `nft list table inet devportal` 与 `ip -4 -o addr show dev eth0` 能看到规则和
   `/32`。
5. 停用后，别名 `/32` 和 DNAT 都消失，无法再访问；原 `192.168.1.161` 照旧。
6. 重启 iStoreOS 后绑定仍然生效；停止/卸载后表和 `/32` 被清理。
7. `.252` 仍然可从 Tailscale 访问；HomeAssistant 等原有路径没有变化。
8. 搜索、筛选、刷新、空状态、失败提示正常；移动宽度不发生横向滚动。

### 回归边界

- `nft list tables` 应始终保留原来的 `inet fw4`，不得出现额外残留表。
- PVE 的 Tailscale 配置和通告前缀不因插件操作而改变。

### 已完成（2026-12-25）

- `tests/backend/run-tests.sh`：8 个套件、845 个断言通过（iStoreOS `/tmp`
  副本，mock `nft`/`ip`/`uci` + 真实 `nft -c -f` check-only）。
- `scripts/verify-ipk.sh --root root dist/*.ipk`：通过。
- `tests/controller/test_csrf.lua`：6 项通过；验证无 `X-LuCI-Token` 头时
  `body.token` 被接受，缺失/错误 token 仍 403（uhttpd CGI 回归）。
- controller 的 CSRF `ctx.authtoken` ↔ 前端 `L.env.token` 桥接已确认；发现
  uhttpd CGI 不透传 `X-LuCI-Token` 后，前端改为把 token 放在 JSON body 里。
- controller + 真实 core 的 mock 端到端测试，另在 `/tmp` 做过临时验证。
- 真实 iStoreOS 临时安装验收（2026-12-25）：`opkg install` 成功；通过
  `/usr/share/devportal/apply_cli.lua` 绑定 `192.168.1.161 → 10.10.10.128`
  后，PVE 与公司 Mac（Tailscale 路由走 `utun1`）访问 `http://10.10.10.128/`
  均返回 200；`/etc/init.d/devportal stop/start` 可清理并重建；解除绑定后
  `/32` 和表被清理、别名不可达；最后 `opkg remove` 并清理了 `/etc/devportal`
  状态和临时文件。验收后 iStoreOS 已回到安装前状态。
- 已在登录后的 LuCI 页面核对 Argon 主题显示、刷新按钮位置及已有绑定。CSRF 由控制器测试覆盖，未在实机页面提交新的绑定。

## 15. 实施阶段

| 阶段 | 状态 |
| --- | --- |
| M0 设计文档、README、界面原型 | 完成 |
| M1 Lua 状态/发现/规则模块 + apply 脚本 | 完成，隔离测试通过 |
| M2 LuCI JS 页面 + Lua controller | 完成；还需管理员登录后的浏览器验收 |
| M3 开机恢复、停止清理、失败回滚、锁 | 完成；真实 stop/start 与解除已验 |
| M4 Makefile / ipk 打包与安装文档 | 完成；已在真实 iStoreOS 临时安装并卸载 |

后续没有明确需求前，不扩大界面功能，不修改 Tailscale 和现有 192 直连。

## 16. 实现后的遗留项 / 未纳入 v0.1

- CSRF 已确认使用 `luci.dispatcher.context.authtoken` ↔ 前端 `L.env.token`；
  token 通过 POST JSON body 发送（uhttpd 不向 CGI 透传自定义头）。
- init 采用 rc.common 一次性脚本，不是 procd 常驻服务。
- 系统只读地址标签来自内置 `.252/.253/.254` 标签 + 可选 UCI `config system`。
- 手动添加设备 UI 未纳入 v0.1；后端状态模型能容纳 state-only 的 IP。
- ACL 组 `luci-app-devportal` 已加入 `rpcd/acl.d`，菜单与 API 都要它。
- 未适配 Argon 深色主题；如后续需要，再补样式。
