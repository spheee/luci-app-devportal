# luci-app-devportal

iStoreOS / OpenWrt 的 LuCI 插件：给家里 `192.168.1.0/24` 的指定设备分配一个 `10.10.10.x` 别名。
客户端（例如通过 Tailscale 的公司电脑）访问别名即可访问家里设备，原来的 `192.168.1.x` 直连不受影响。

**[下载 0.2.0-1](https://github.com/spheee/luci-app-devportal/releases/tag/v0.2.0-1)** ·
[安装与使用](#安装与使用) · [地址规划](#地址规划) · [设计文档](DESIGN.md) ·
[构建与升级](docs/BUILD.md) · [维护/发布流程](AGENTS.md)

## 0.2.0-1 变化

- 默认别名池改为 **`10.10.10.2–239`（238 个地址）**，与 iStoreOS 的 DHCP 地址池保持同一起止数值。
- 已绑定设备的当前别名变成下拉框：选中其他空闲别名就立即更换，不需要先解除绑定。
- 操作栏简化：开关是唯一的启用/停用入口，移除了重复的“解除绑定 / 重新启用 / 更换别名”按钮。
- `10.10.10.251` 增加内置只读标签 `go2rtc`。

> 从 0.1.0-2 升级时，`/etc/config/devportal` 作为 conffile 会保留旧值。旧默认池
> `10.10.10.128–251` 不符合新校验，请先把 `pool_start` / `pool_end` 改为
> `10.10.10.2` / `10.10.10.239`；`state.json` 里落在 `240` 以上的别名也要先迁到
> `2–239` 的空闲地址，再 reload。

## 它做什么

- 在 LuCI 增加「服务 → 内网设备暴露」。
- 列出家里全部 `192.168.1.x` 设备，支持搜索、按已绑定/未绑定筛选。
- 绑定一个 `10.10.10.x` 别名后：
  1. 在 `eth0` 加 `10.10.10.x/32`，让 PVE 的 ARP 有人应答；
  2. 把 `10.10.10.x` DNAT 到 `192.168.1.x`；
  3. 回程 SNAT 成 `192.168.1.252`，不依赖设备的默认网关。
- 关闭开关会移除 `/32` 和 DNAT，但**保留已分配的别名**，重新打开即可恢复。
- 重启 iStoreOS 后按状态文件恢复。
- 只读的原有 10 段地址单独显示，没有开关，也不计入「已绑定」。
- 纯 Lua / JavaScript / shell 实现，不增加独立端口或额外登录；不给公网开门。

第一次打开页面时「已绑定」是 0 台，不会自动绑定设备。原有的 `.251–.254` 地址
（`.251` 是 PVE 上的 go2rtc，`.252` 是 iStoreOS 的 eth0，`.253` HomeAssistant，
`.254` PVE）都不是本插件创建的映射，只读展示。

## 地址规划

| 用途 | 地址 |
| --- | --- |
| 托管别名池 | `10.10.10.2–239`（238 个） |
| go2rtc（只读） | `10.10.10.251` |
| iStoreOS 管理口（只读） | `10.10.10.252` |
| HomeAssistant（只读） | `10.10.10.253` |
| PVE（只读） | `10.10.10.254` |

需要别名是因为公司网络和家庭网络都常用 `192.168.1.0/24`，而 Tailscale 只宣告
`10.10.10.0/24`。把家里设备映射到不冲突的 10 段地址后，客户端主机不需要处理
192 网段冲突。

## 安装与使用

先确认别名池与自己的网络不冲突，并且客户端能通过 VPN / Tailscale 访问管理网段。
插件不会自动配置 Tailscale 子网路由。

从 [Releases](https://github.com/spheee/luci-app-devportal/releases/latest) 下载同一版本的
`.ipk` 和 `.ipk.sha256`：

```sh
pkg=luci-app-devportal_0.2.0-1_all.ipk
# macOS 用 shasum -a 256 -c "$pkg.sha256"
sha256sum -c "$pkg.sha256" &&
  scp "$pkg" root@10.10.10.252:/tmp/devportal.ipk &&
  ssh root@10.10.10.252 'opkg install /tmp/devportal.ipk'
```

没有 SFTP 时可改用 `cat` 通过 SSH 传输，详见 [docs/BUILD.md](docs/BUILD.md)。
安装后刷新 LuCI，入口是：

```text
服务 → 内网设备暴露
```

操作：

1. 点选一台**未绑定**设备，在底部选择空闲别名，点「确认绑定」。
2. 从客户端访问这个 `10.10.10.x` 别名。
3. **已绑定设备**：当前别名本身是下拉框，选中其他空闲别名会立即更换。
4. 开关是启用/停用的唯一入口；停用后别名仍保留，重新打开即可恢复。
5. 只读系统地址不可绑定，也不会计入「已绑定」。

如果其它程序（例如 go2rtc）在配置里引用了某个别名，更换摄像头/设备别名后要同步改
那边并重启对应服务。开关只控制这里的 10 段入口，不会修改 PVE 的 Tailscale 配置，
也不会动 `fw4` 或家里原有直连路径。

## 安全与边界

- 插件复用 LuCI 管理员登录，不新增监听端口；不要把它或 iStoreOS 管理口暴露到公网。
- 别名只在 iStoreOS 的独立 nft 表 `inet devportal` 和自己的 `/32` 地址上操作。
- 如果设备本身拒绝跨网段访问，或 Wi-Fi 开了客户端隔离，地址映射也绕不过去。
- 本项目面向当前家里的 iStoreOS 24.10 / PVE 拓扑，不是通用 NVR/NAT 管理器。

## 数据与规则位置

| 路径 | 说明 |
| --- | --- |
| `/etc/config/devportal` | UCI 配置：启用、别名池、接口 |
| `/etc/devportal/state.json` | 设备 → 别名、启用状态（0600） |
| `nftables table inet devportal` | 独立的 DNAT / SNAT 表 |
| `eth0:devportal` | 启用中的别名 `/32` 标签 |
| `/etc/init.d/devportal` | 开机恢复与停止清理 |

数据模型和 nft 模板见 [DESIGN.md](DESIGN.md)。卸载前先执行：

```sh
ssh root@10.10.10.252 '
  /etc/init.d/devportal stop
  opkg remove luci-app-devportal
'
```

## 开发、测试与发布

```text
./
├── README.md
├── AGENTS.md                 # 改代码 → 测试 → 提交 → 打包 → 发布 的固定流程
├── .agents/skills/luci-app-devportal/  # 维护本仓库时使用的 skill 源文件
├── DESIGN.md                 # 架构、数据模型、nft 规则、API
├── Makefile                  # 版本与包元数据的唯一来源
├── docs/BUILD.md             # 本地/SDK 构建、安装、升级、卸载
├── root/                     # 插件安装树（唯一源码）
├── scripts/build-ipk.sh      # 不需要 SDK 的本地打包
├── scripts/verify-ipk.sh
└── tests/{backend,controller}/
```

- 版本号在 `Makefile` 的 `PKG_VERSION` / `PKG_RELEASE`，tag 为 `v<版本>-<release>`。
- 后端测试在 iStoreOS `/tmp` 副本上跑 mock；测试命令、发布清单和禁止事项见
  [AGENTS.md](AGENTS.md)，测试矩阵见 [tests/backend/README.md](tests/backend/README.md)。
- 构建与安装细节见 [docs/BUILD.md](docs/BUILD.md)；不要直接把线上热修改成交付，
  先回仓库、补测试、升版本，再从 Release 安装。

界面原型在 [docs/ui-prototype](docs/ui-prototype/index.html)，仅作历史设计参考，使用模拟
数据，不代表当前界面。提交问题时请遮盖真实 MAC、邮箱、租约和会话信息。
