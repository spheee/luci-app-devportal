# luci-app-devportal

iStoreOS / OpenWrt LuCI 插件：给选中的家里 `192.168.1.x` 设备分配一个
`10.10.10.x` 别名，通过 PVE 的 Tailscale 子网路由访问，避开公司网络的
`192.168.1.0/24` 地址冲突。

> **当前状态：设计 / 界面原型阶段，尚未实现，也还没有可安装的 `.ipk`。**
> 架构和实现约定见 [DESIGN.md](DESIGN.md)。

## 它做什么

- 在 LuCI 增加「服务 → 内网设备暴露」。
- 列出家里全部 `192.168.1.x` 设备，支持搜索、筛选。
- 选中一台设备，从 `10.10.10.128–251` 里绑定一个固定别名。
- 打开时，iStoreOS 做三件事：
  1. 在 `eth0` 加 `10.10.10.x/32`，让 PVE 的 ARP 有人应答；
  2. 把 `10.10.10.x` DNAT 到 `192.168.1.x`；
  3. 回程 SNAT 成 `192.168.1.252`，不依赖设备的默认网关。
- 关闭时同时移除 `/32` 和 DNAT 规则，但保留已分配的别名，下次可复用。
- 重启 iStoreOS 后按状态文件恢复。
- 已存在的 `10.10.10.252`（iStoreOS 管理口）、`10.10.10.253`（HomeAssistant）、
  `10.10.10.254`（PVE）单独显示、**只读**，没有开关，也不计入「已绑定」。

第一次打开页面时，「已绑定」是 **0 台**，页面不会自动绑定任何设备。上面的
`.252–.254` 是原有地址，不是本插件创建出来的映射：其中 `.252` 是 iStoreOS
自己的 `eth0` 地址，同一台机器的 `br-lan` 还有 `192.168.1.252`，并不是
1:1 NAT。

![界面原型：设备列表与底部绑定条](docs/ui-prototype/proto-A-selected.png)

## 为什么需要别名

- 家里：iStoreOS `br-lan` 是 `192.168.1.252/24`，家庭设备是 `192.168.1.x`。
- PVE / 管理段：PVE `10.10.10.254`，iStoreOS `10.10.10.252`。
- PVE 上的 Tailscale 已经在宣告 `10.10.10.0/24`；`.252` 能通。
- 当前公司网络也是 `192.168.1.0/24`。Mac 到 `192.168.1.x` 会优先走公司本地
  网卡，Tailscale 的 192 子网路由被本地直连路由压住。

所以把家里设备映射到不冲突的 10 段别名后，客户端只需要访问
`10.10.10.x`。Tailscale 仍只宣告 `10.10.10.0/24`，不需要为每个别名单独
重新宣告。

## 地址规划

| 用途 | 地址 |
| --- | --- |
| 托管别名池 | `10.10.10.128–251`（124 个） |
| iStoreOS 管理口（只读） | `10.10.10.252` |
| HomeAssistant（只读） | `10.10.10.253` |
| PVE（只读） | `10.10.10.254` |

## 安装与使用（实现后）

发布 `.ipk` 后，在能通过 Tailscale 访问 iStoreOS 的机器上：

```sh
# 传到 iStoreOS
scp luci-app-devportal_*.ipk root@10.10.10.252:/tmp/

# 如果 iStoreOS 没有 sftp-server，就用这条
cat luci-app-devportal_*.ipk | ssh root@10.10.10.252 'cat > /tmp/devportal.ipk'

ssh root@10.10.10.252 'opkg update && opkg install /tmp/devportal.ipk'
```

安装完刷新 LuCI。入口：

```text
服务 → 内网设备暴露
```

操作流程：

1. 在列表里点选一台家里设备。
2. 页面底部出现「绑定到 10 段」，默认选第一个空闲别名。
3. 点击「确认绑定」，出现类似 `10.10.10.128 → 192.168.1.161` 的结果。
4. 从公司电脑访问这个 10 段别名。
5. 打开开关可启用/停用；「解除绑定」会移除当前映射（别名仍保留供下次使用）。

开关控制的是 **10 段别名入口**，不会修改 PVE 的 Tailscale 配置，也不会改动
`fw4` 或家里原有的 `192.168.1.0/24` 直连路径。如果某些设备本身拒绝跨网段访问，
或者 Wi-Fi 启用了客户端隔离，地址映射也绕不过去。

### 卸载（实现后）

```sh
ssh root@10.10.10.252 '
  /etc/init.d/devportal stop
  opkg remove luci-app-devportal
'
```

停止时应移除 `inet devportal` nft 表和 `eth0` 上池内的 `/32` 别名；
`/etc/devportal/state.json` 可保留作记录，或手动删除。

## 数据与规则位置

| 路径 | 说明 |
| --- | --- |
| `/etc/config/devportal` | UCI 配置：启用、别名池、接口 |
| `/etc/devportal/state.json` | 设备 → 别名、启用状态（0600） |
| `nftables table inet devportal` | 本插件独立的 DNAT / SNAT 表 |
| `eth0:devportal` | 启用中的别名 `/32` 标签 |
| `/etc/init.d/devportal` | 开机恢复与停止清理 |

表结构与 nft 规则模板见 [DESIGN.md](DESIGN.md)。

## 仓库结构

```text
.
├── README.md
├── DESIGN.md                 # 架构、数据模型、nft 规则、API、测试与阶段
├── docs/
│   └── ui-prototype/         # 可交互的界面原型（假数据，仅设计参考）
│       ├── index.html
│       └── *.png
└── root/                     # 计划中的 LuCI 插件文件（M1 起实现）
    ├── usr/share/luci/menu.d/luci-app-devportal.json
    ├── www/luci-static/resources/view/devportal/
    ├── usr/lib/lua/luci/controller/devportal.lua
    ├── usr/share/devportal/
    ├── etc/config/devportal
    └── etc/init.d/devportal
```

计划采用 **JavaScript + Lua + POSIX shell + OpenWrt Makefile**，不引入 Go、
Python 或 Node 构建步骤。LuCI 页面复用管理员登录，不增加独立端口或口令。

## 界面原型

在浏览器里打开 [`docs/ui-prototype/index.html`](docs/ui-prototype/index.html)，
用底部悬浮条或 `←` `→` 切换三种方案：

- **A · 清单 + 操作条**：最接近「所有设备 → 选中 → 绑定」，作为实现基线。
- **B · 左右分栏地址簿**：左侧设备，右侧绑定详情。
- **C · 两步向导**：先选设备，再选 10 段地址。

原型里的所有设备都是假数据，绑定只存在浏览器内存，刷新即恢复初始演示状态。
原型不会调用任何真实接口，也不会修改 iStoreOS、PVE、Tailscale 或任何网络配置。

## 开发

目标环境：家里这台 iStoreOS 24.10（LuCI 25.100，x86_64）。

设计文档已经确定：

- 前端：LuCI JS view，原型样式可复用；
- 后端：Lua controller + `state.lua` / `devices.lua` / `rules.lua`；
- 底层：`apply.sh` 调 `nft` / `ip addr`；
- 打包：OpenWrt SDK / `opkg`。

当前只有设计文档和界面原型；M1 之后才会有可运行的后端和页面。
完整测试与验收见 [DESIGN.md](DESIGN.md)。
