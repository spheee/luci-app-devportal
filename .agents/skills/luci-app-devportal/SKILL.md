---
name: luci-app-devportal
description: 修改、测试、打包或发布 luci-app-devportal（iStoreOS 内网设备暴露 LuCI 插件）时使用：别名池、前端操作栏、后端 nft/state、设备标签、go2rtc 别名联动、IPK 构建与 GitHub Release。
---

# luci-app-devportal

仓库：`~/Private/luci-app-devportal` · GitHub：`spheee/luci-app-devportal` ·
iStoreOS 测试机：`root@10.10.10.252` · 当前发布：`v0.2.0-1`（`0.2.0-1`）。

## 开始前

1. `cd ~/Private/luci-app-devportal && git status --short --branch && git fetch --tags`
2. 先读 `AGENTS.md`（发布规则，**必读**）、`README.md`（用户契约）、`DESIGN.md`（数据/nft/API）。
3. 从相关源码和测试确认行为，不要拿 iStoreOS 上当前安装的旧文件当源码：
   仓库 `root/` 树是唯一事实来源。

## 改哪里

| 要改的东西 | 文件 / 位置 |
| --- | --- |
| 默认池、保留池、默认标签 | `root/usr/share/devportal/config.lua`：`DEFAULT_POOL_*`、`RESERVED_POOL_*`、`DEFAULT_LABELS` |
| 池/别名校验、分配、nft 渲染 | `root/usr/share/devportal/rules.lua` |
| 绑定/停用/更换别名的状态转换 | `root/usr/share/devportal/core.lua`（`locked_toggle`，`toggle(ip, true, alias)` 可在已绑定时直接换） |
| 设备/租约/邻居合并、`/32` 解析 | `devices.lua`、`state.lua` |
| 出厂 UCI 配置 | `root/etc/config/devportal` |
| LuCI controller、别名校验 | `root/usr/lib/lua/luci/controller/devportal.lua` |
| 前端页面 | `root/www/luci-static/resources/view/devportal/main.js`；样式 `style.css` |
| 打包、版本 | `Makefile`（`PKG_VERSION` / `PKG_RELEASE` 是唯一版本源） |
| 文档 | `README.md`、`DESIGN.md`、`docs/BUILD.md`、`tests/backend/README.md` |

改池范围时，别漏掉这些同时写死的边界：`rules.lua`、`config.lua`、`apply.sh`、
`root/etc/config/devportal`、前端 `POOL_FALLBACK_*`、controller 的 alias 上下界、测试夹具。
改默认标签别忘了 `config.lua` 的 `DEFAULT_LABELS` 与测试。

## 当前交互契约（0.2.0-1）

- 默认别名池 `10.10.10.2–239`（238 个），保留 `10.10.10.251–254` 只读：
  `.251`=go2rtc、`.252`=iStoreOS、`.253`=HomeAssistant、`.254`=PVE。
- 未绑定设备：选空闲别名 → 确认绑定。
- 已绑定设备操作栏：**当前别名本身就是下拉框**（`data-role="bound-alias-select"`），
  选另一个空闲别名会立即调用 `toggle(enabled=true, alias=新别名)`，不需要先停用。
- **开关是唯一启用/停用入口**。停用会移除 `/32` 和 DNAT 但保留别名，再开就复用旧别名。
  不要再加回重复的“解除绑定 / 重新启用 / 更换别名”按钮。
- 未绑定设备仍用 `alias-select` + “确认绑定”；不要混淆两个 data-role。
- 修改摄像头 alias 时，必须同步改 go2rtc CT 103 的 `/etc/go2rtc/go2rtc.yaml`
  两条 RTSP 地址并重启 go2rtc（当前摄像头 alias `10.10.10.60`，go2rtc `10.10.10.251`）。

## 测试与发布（硬性）

按 `AGENTS.md` 的「修改完成标准」和「发布流程」执行，尤其：

```sh
node --check root/www/luci-static/resources/view/devportal/main.js
tar -czf - root tests | ssh root@10.10.10.252 \
  'rm -rf /tmp/devportal-tests && mkdir -p /tmp/devportal-tests && tar -xzf - -C /tmp/devportal-tests'
ssh root@10.10.10.252 'cd /tmp/devportal-tests && sh tests/backend/run-tests.sh'
ssh root@10.10.10.252 'cd /tmp/devportal-tests && lua tests/controller/test_csrf.lua'
```

- 必须**改版本 → 测试全绿 → commit → 再 `./scripts/build-ipk.sh`**（构建用最后 commit 时间）。
- `./scripts/verify-ipk.sh --root root dist/...ipk` 与 `.sha256` 校验通过。
- 把 IPK 上传 iStoreOS `/tmp` 做 `opkg install` 冒烟，检查版本、nft、`/32`、pool、
  state 与真实请求（go2rtc 取帧）；**没通过不发布**。
- 打注解 tag `v<PKG_VERSION>-<PKG_RELEASE>`，推送 main+tag，`gh release create`
  上传 `.ipk` 和 `.ipk.sha256`，最后 `gh release view` 核对。
- 已发布 tag 不重写；修复发新版本。
- 不提交 `dist/`、IPK、临时状态、真实 MAC/租约/密码。

## 已知坑

- `/etc/config/devportal` 是 conffile：升级时旧 `pool_start=128 / pool_end=251` 会保留，
  新校验不通过。升级说明必须提醒改为 `2/239`，并把 `state.json` 中 `>239` 的旧别名迁入池内。
- `.250` 已不是别名，但 ARP 邻居可能仍让它在“原有 10 段地址”里出现：
  `ip neigh del 10.10.10.250 dev eth0`（它不在 state 里，不会影响绑定）。
- `/etc/init.d/devportal status` 没有 status 子命令；看 nft、
  `ip -4 addr show eth0` 和 `lua /usr/share/devportal/apply_cli.lua snapshot`。
- `test_nft_syntax.sh` 在已启用 devportal 的机器上会遇到既存 `inet devportal` 表；
  泄漏检查只应在测试前没有该表时执行。
- 修改默认池后，测试的 pool 起止、计数、`next_free`、fixture 邻居都可能要一起改；
  新池里的 `.240` 等地址不应再被当作“池外只读系统地址”。
- iStoreOS 测试只用 `/tmp` 副本和 mock；唯一真实的 `nft -c -f` 是 check-only。
  不要为了测试清空线上表、flush 别名或改动 fw4/Tailscale。
