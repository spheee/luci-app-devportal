# AGENTS.md

本文件是 `luci-app-devportal` 的维护与发布约定。改代码前先读它。

配套 skill：`luci-app-devportal`（源文件 `.agents/skills/luci-app-devportal/SKILL.md`，
已安装到 `~/.agents/skills/luci-app-devportal/SKILL.md`）。开始调整时先加载它；执行清单
之外的发布规则仍以本文件为准。

## 事实来源

- **仓库 `root/` 树是唯一源码**。不要直接修改 iStoreOS 上已安装的 `/usr/share/devportal`、
  `/www/...` 或 `/etc/config/devportal` 并把它当作交付；那只是部署/测试环境。
- 线上热修后必须把同样的改动带回仓库，补测试、升版本、发布，再从 Release 安装。
- 行为变化必须同步更新：`README.md`、`DESIGN.md`、相关测试、`docs/BUILD.md`（若构建/升级方式变了）。
- 不提交 `dist/`、`*.ipk`、临时状态、真实 DHCP 租约、MAC/邮箱/密码等个人信息。测试夹具用
  本地管理地址和模拟数据。

## 修改完成标准

1. 在 `main` 上工作，先确认工作树干净：`git status --short`。
2. 代码和文档一致，`git diff --check` 无错误。
3. 前端 JS 语法检查：`node --check root/www/luci-static/resources/view/devportal/main.js`。
4. 后端测试在 iStoreOS 的 `/tmp` 副本跑，不在仓库里写死运行结果：
   ```sh
   tar -czf - root tests | ssh root@10.10.10.252 \
     'rm -rf /tmp/devportal-tests && mkdir -p /tmp/devportal-tests && tar -xzf - -C /tmp/devportal-tests'
   ssh root@10.10.10.252 'cd /tmp/devportal-tests && sh tests/backend/run-tests.sh'
   ssh root@10.10.10.252 'cd /tmp/devportal-tests && lua tests/controller/test_csrf.lua'
   ```
   测试必须全绿才算完成。`nft -c -f` 是 check-only；不要为测试清空/修改线上 nft 表或别名。
5. 升版本号；README 里的安装命令/下载链接、`docs/BUILD.md` 的版本表同步更新。

## 版本与命名

- 版本源在 `Makefile`：`PKG_VERSION` + `PKG_RELEASE`。功能变化升 minor（如 `0.2.0`），
  仅修复升 release（如 `0.2.0-2`）。
- Git tag 用 `v<PKG_VERSION>-<PKG_RELEASE>`，例如 `v0.2.0-1`。
- 产物是 `dist/luci-app-devportal_<PKG_VERSION>-<PKG_RELEASE>_all.ipk` 及同名 `.ipk.sha256`。
- Release 标题沿用 `luci-app-devportal <版本> · <一句话说明>`；正文写变更、升级注意、验证结果。
- 已发布的 tag 不重写、不删除；修复发布新版本。

## 发布流程（按顺序做）

1. **同步与实现**：`git fetch --tags`，确保基于最新 `origin/main`；完成代码/文档/测试/版本。
2. **验证**：执行上面的 JS 语法、后端测试、controller 测试和 `git diff --check`。
3. **提交**：`git add ... && git commit`（仓库已有 conventional commit 风格，如 `feat:`/`fix:`）。
   工作树必须干净后再打包。
4. **构建**：`./scripts/build-ipk.sh`。脚本用最后一次 commit 时间作为 `SOURCE_DATE_EPOCH`，
   所以要先提交再构建；构建后自动调用 `verify-ipk.sh`。
   ```sh
   ./scripts/verify-ipk.sh --root root dist/luci-app-devportal_<版本>_all.ipk
   (cd dist && shasum -a 256 -c luci-app-devportal_<版本>_all.ipk.sha256)
   ```
5. **升级冒烟**（目标 iStoreOS）：把新 `.ipk` 传到 `/tmp` 后 `opkg install <ipk>`。
   核对 `opkg list-installed | grep devportal` 是新版本，`/etc/init.d/devportal` 服务状态、
   快照里的 pool、设备和 `/32`/nft 规则，并至少验证一次真实业务请求。**不通过不发布。**
6. **打标签并推送**：`git tag -a v<版本> -m "..."`；`git push origin main` 和
   `git push origin v<版本>`。
7. **创建 GitHub Release**（仓库 `spheee/luci-app-devportal`，用已登录的 `gh`）：
   ```sh
   gh release create v<版本> \
     dist/luci-app-devportal_<版本>_all.ipk \
     dist/luci-app-devportal_<版本>_all.ipk.sha256 \
     --title "luci-app-devportal <版本> · <一句话说明>" \
     --notes-file /tmp/release-notes.md
   ```
8. **核对发布**：`gh release view v<版本> --json tagName,isDraft,assets,url`；
   确认 tag 已推、资产齐全、`git status --short` 干净。

## 升级兼容注意

- `/etc/config/devportal` 是 conffile。改默认池时，旧安装保留的 UCI 配置可能不再满足新校验；
  发布说明里要写升级步骤，必要时在实现里做迁移或明确报错，不能静默失效。
- `state.json` 里已启用/停用的别名都占用地址；改池范围前先检查是否需把超范围别名迁到新池。

## 环境

- 测试目标（iStoreOS）：`root@10.10.10.252`，仅通过 SSH 密钥；不要把密码写进仓库/命令历史/回复。
- 不要为了测试去重启 iStoreOS 或改动 `fw4`/Tailscale/全局防火墙；只在插件自己的
  `inet devportal` 表和 `eth0:devportal` `/32` 上操作。
- 发布工具：`gh`（已登录并具 `repo` scope）、`git`、`shasum`/`sha256sum`。
