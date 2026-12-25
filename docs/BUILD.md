# 构建、打包与安装

本文说明 `luci-app-devportal` 的两种构建方式：

1. **本机直接打 `.ipk`**（推荐，macOS 无需 OpenWrt SDK）：`scripts/build-ipk.sh`
2. **OpenWrt SDK 构建**：仓库根目录的 [`Makefile`](../Makefile)

以及生成的 `.ipk` 如何上传、安装、验证、升级和卸载。

> 目标环境：iStoreOS 24.10.8（OpenWrt 24.10 系，x86_64，LuCI 25.100+）。
可从 [GitHub Releases](https://github.com/spheee/luci-app-devportal/releases/latest) 下载预构建包。请使用同次发布的校验文件。0.1.0-2 已重新打包，移除了维护者个人邮箱并替换了注释中的设备 MAC，运行逻辑保持不变。

> 2026-12-25 已在真实 iStoreOS 上临时安装、执行一遍绑定/重启/解除验收，
> 最后卸载并清理。下面的 `ssh`/`opkg` 命令即按这次验收的实际流程整理。

## 0. 包基本信息

| 项目 | 值 |
| --- | --- |
| 包名 | `luci-app-devportal` |
| 版本 | `0.1.0-2`（`PKG_VERSION=0.1.0`，`PKG_RELEASE=2`） |
| 架构 | `all`（纯 Lua / shell / JavaScript / CSS，无二进制） |
| 产物文件名 | `luci-app-devportal_0.1.0-2_all.ipk` |
| `.ipk` 容器 | OpenWrt 24.10 格式：外层 gzip 压缩 tar，内含 `./debian-binary`、`./data.tar.gz`、`./control.tar.gz` |
| 安装位置 | `root/` 树按原路径安装到 `/`（`/etc/config`、`/etc/init.d`、`/usr/...`、`/www/...`） |
| conffiles | `/etc/config/devportal` |
| 运行期状态 | `/etc/devportal/state.json`（由后端创建，0600；目录 0700，postinst 创建） |

运行依赖（写入 `control` 的 `Depends`）：

```text
luci-base, luci-compat, luci-lib-jsonc, luci-lua-runtime,
nftables-json, ip-full, kmod-nft-nat
```

这些包在 iStoreOS 24.10.8 上均已预装（`nft` 由 `nftables-json` 提供，`ip` 由
`ip-full` 提供，`kmod-nft-nat` 提供 NAT 链所需内核模块）。其他 OpenWrt 版本如果
包名不同，请调整 [`Makefile`](../Makefile) 里的 `DEPENDS`。

---

## 1. 本机直接打包（不要 SDK）

### 1.1 环境要求

只需要 macOS（或 Linux）自带的标准工具：

- `/bin/sh`、`awk`、`sed`、`find`、`sort`、`cp`、`wc`、`date`、`mktemp`
- `tar`（macOS 自带 bsdtar；Linux 的 GNU tar 也可）、`gzip`
- `shasum` 或 `sha256sum`（可选，用于生成 `.sha256`）

**不需要** OpenWrt SDK、`brew`、`opkg`、`ar`、Python、Node 或任何第三方包。
脚本按 OpenWrt 24.10 `scripts/ipkg-build` 的格式生成 `.ipk`：外层是 gzip
压缩的 tar，里面是 `./debian-binary`、`./data.tar.gz`、`./control.tar.gz`。
**注意**：OpenWrt 24.10 的 `.ipk` 不是 Debian 式的 ar 归档；iStoreOS 24.10 的
opkg 遇到旧式 ar 容器会报 `pkg_init_from_file: Malformed package file`。

### 1.2 打包

```sh
cd /path/to/luci-app-devportal
./scripts/build-ipk.sh
```

脚本可以从任意目录运行，例如：

```sh
/path/to/luci-app-devportal/scripts/build-ipk.sh
```

产物（`dist/` 已写入 `.gitignore`）：

```text
dist/luci-app-devportal_0.1.0-2_all.ipk
dist/luci-app-devportal_0.1.0-2_all.ipk.sha256
```

常用选项：

```sh
./scripts/build-ipk.sh --help            # 查看全部用法
./scripts/build-ipk.sh --output /tmp/out # 输出到别的目录（目录不存在会创建）
./scripts/build-ipk.sh --keep-stage      # 保留临时暂存目录，便于排查
./scripts/build-ipk.sh --no-verify       # 跳过构建后的校验（仅调试用）
```

可复现构建：脚本默认使用最后一次 git commit 的时间戳作为 `SOURCE_DATE_EPOCH`；
也可以显式指定：

```sh
SOURCE_DATE_EPOCH=$(git log -1 --format=%ct) ./scripts/build-ipk.sh
```

在相同的 `root/`、Makefile、`SOURCE_DATE_EPOCH` 下，两次构建得到的 `.ipk`
字节一致（已验证）。

### 1.3 脚本做了什么

1. **读取 Makefile 作为唯一元数据来源**：`PKG_NAME`、`PKG_VERSION`、
   `PKG_RELEASE`、`PKG_MAINTAINER`、`DEPENDS`、`description`、`conffiles`，
   以及 `postinst` / `prerm` 两个自定义脚本体。修改 Makefile 后重新运行脚本
   即可，无需在脚本里再改一遍版本或依赖。
2. **收集 `root/` 整棵树**：跳过 `.DS_Store`、`._*`、`.gitkeep`、`*~` 等
   非发布文件；遇到符号链接会直接报错（当前只支持普通文件）。目录不存在或
   为空时会报错退出。`root/` 下**新增的普通文件会自动包含**，不用改脚本。
3. **规范权限**（不看 git/源文件权限，结果稳定）：

   | `root/` 下的路径 | 安装权限 |
   | --- | --- |
   | `etc/config/*` | `0600` |
   | `etc/init.d/*` | `0755` |
   | 任何 `*.sh` | `0755` |
   | 源文件本身带可执行位的其他文件 | `0755` |
   | 其余普通文件 | `0644` |
   | 目录 | `0755` |

   （与 OpenWrt `INSTALL_CONF` = 0600、`INSTALL_BIN`、`INSTALL_DATA` 的约定一致。）
4. **生成 `control`**：`Package`、`Version`、`Depends`、`Section`、`Maintainer`、
   `Architecture: all`、`Installed-Size`（等于未压缩 `data.tar` 的字节数，与
   OpenWrt 24.10 `ipkg-build` 一致）、`SourceDateEpoch`、多行 `Description`。
5. **生成 maintainer scripts**，与 OpenWrt 24.10 SDK 产物的结构一致：
   - `control/postinst`：通用包装脚本 → `default_postinst`
   - `control/postinst-pkg`：Makefile 中的 `postinst` 脚本体（被包装脚本 source）
   - `control/prerm` / `control/prerm-pkg`：同上，调用 `default_prerm`
   - `control/conffiles`：`/etc/config/devportal`
6. **打包**：`data.tar.gz`、`control.tar.gz`（GNU tar 格式、gzip `-n`、条目按
   路径排序、属主 `root:root`、mtime 归一化到 `SOURCE_DATE_EPOCH`）、
   `debian-binary`（`2.0\n`）；再把这三项按 `./debian-binary`、`./data.tar.gz`、
   `./control.tar.gz` 的顺序打成外层 gzip 压缩 tar，即 OpenWrt 24.10 的 `.ipk`。
7. **自动校验**：调用 [`scripts/verify-ipk.sh`](../scripts/verify-ipk.sh)
   （见 1.4）；**校验通过后**才把 `.ipk` 原子移动到 `dist/` 并写 `.sha256`。
   校验失败时命令返回非 0，不会留下半成品到 `dist/`。

### 1.4 独立校验

构建脚本已自动调用；也可以单独验证已有 `.ipk`（例如传给别人之前、或验证
SDK 产物）：

```sh
# 结构 + 元数据 + 权限检查
./scripts/verify-ipk.sh dist/luci-app-devportal_0.1.0-2_all.ipk

# 额外与当前 root/ 源树逐文件比较（文件列表、内容、权限位）
./scripts/verify-ipk.sh --root root dist/luci-app-devportal_0.1.0-2_all.ipk

# 校验 sha256
(cd dist && shasum -a 256 -c luci-app-devportal_0.1.0-2_all.ipk.sha256)   # macOS
(cd dist && sha256sum -c luci-app-devportal_0.1.0-2_all.ipk.sha256)       # Linux
```

`verify-ipk.sh` 只解包到临时目录（`mktemp -d`），不安装、不改任何系统配置。
检查项：

- 外层必须是 gzip 压缩 tar，成员及顺序为 `./debian-binary`、`./data.tar.gz`、
  `./control.tar.gz`；显式拒绝旧式 ar 容器（会提示 24.10 opkg 不接受）；
  `debian-binary` 内容为 `2.0`；
- `gzip -t` 与 tar 列表/解压完整性；条目不含绝对路径、`..`、符号链接、
  `._*` / `.DS_Store` / `__MACOSX`；
- `control`：包名、版本（与 Makefile 一致）、`Architecture: all`、`Section: luci`、
  `Maintainer`、`Description`、`Installed-Size` 为整数、`Depends` 包含核心依赖
  以及 Makefile 声明的全部依赖；
- `conffiles` 包含 `/etc/config/devportal`；
- `postinst` / `prerm` 可执行、`sh -n` 通过；包装脚本调用
  `default_postinst` / `default_prerm`；`postinst-pkg` 引用
  `/etc/init.d/devportal` 并执行 `enable`，创建 `/etc/devportal`；
- data 必需文件：`etc/config/devportal`、`etc/init.d/devportal`（可执行）、
  `usr/lib/lua/luci/controller/devportal.lua`、
  `usr/share/luci/menu.d/luci-app-devportal.json`、`usr/share/devportal/apply.sh`
  （可执行）、`usr/share/devportal/*.lua`、`view/devportal/main.js`，以及至少
  一个 JS 和至少一个 CSS 文件；
- 所有 `*.sh` 与 `etc/init.d/*` 可执行；
- `--root` 模式下与 `root/` 逐文件比较并核对权限位。

本机没有 `opkg`，所以本地校验停留在**结构层面**，不会真正安装。另外在
iStoreOS 24.10.8 上把产物上传到 `/tmp` 后执行了只读的
`opkg install --noaction <ipk>`（仅解析/模拟，不安装）：输出
`Installing luci-app-devportal (0.1.0-1) to root...` 且退出码 0，随后确认
`/usr/share/devportal`、`/etc/init.d/devportal` 等包文件未被安装、
`opkg status luci-app-devportal` 无记录。依赖解析和 `/lib/functions.sh` 的
行为也是在 iStoreOS 上只读确认的（见第 3 节）。

### 1.5 本地打包的已知限制

- `.ipk` 未签名，`opkg` 不校验签名；只应从可信来源获取。
- 本地 `.ipk` 的 control 字段比 SDK 产物少 `Source`、`SourceName`、`License`、
  `URL` 等可选字段（本仓库没有许可证声明，因此未填 `License`）；opkg 安装
  不需要这些字段。
- 本地打包不会检查运行依赖是否可安装；`Depends` 只是声明，由目标机 `opkg`
  解析。依赖不全时 `opkg install` 会报 `Cannot satisfy the following
  dependencies`，见 3.3。
- 打包脚本对 `root/` 里的符号链接直接报错；空目录不会进包（当前不需要）。
- 只生成 OpenWrt 24.10 格式（外层 tar.gz）的 `.ipk`；OpenWrt 23.05 及更早使用
  ar 外层，不适用本脚本。目标环境明确是 iStoreOS 24.10，因此默认且只生成
  24.10 格式。
- SDK 构建路径（第 2 节）在本次打包环境里没有实际执行（本机没有 OpenWrt
  SDK）；Makefile 按 OpenWrt 24.10 `package.mk` / `package-pack.mk` 约定编写，
  已在 iStoreOS 上只读核对了 `postinst-pkg` / `default_postinst` 的实际行为。

---

## 2. 用 OpenWrt SDK 构建

`Makefile` 是**自包含**的标准 OpenWrt package Makefile（不 `include luci.mk`），
因此既可以整个目录放进 `package/`，也可以作为本地 feed 使用。

### 2.1 准备 SDK

1. 下载与目标固件版本/架构一致的 SDK，例如 OpenWrt 24.10 x86_64 SDK
   （iStoreOS 24.10.8 基于 OpenWrt 24.10，架构 `x86_64`）。若手头有 iStoreOS
   官方 SDK，优先用它。
2. 解压并进入 SDK 根目录：

   ```sh
   tar -xf openwrt-sdk-24.10.*-x86_64_gcc-*.tar.zst
   cd openwrt-sdk-24.10.*-x86_64_gcc-*
   ```

3. 更新 feed（提供 `luci-base`、`luci-compat` 等依赖的元数据）：

   ```sh
   ./scripts/feeds update -a
   ./scripts/feeds install -a
   make defconfig
   ```

   `feeds.conf.default` 里默认已经包含 `luci`、`packages` 等 feed。

### 2.2 方式 A：作为普通 package 目录

```sh
# 在 SDK 根目录执行；仓库根目录就是包目录
cp -R /path/to/luci-app-devportal package/luci-app-devportal

make package/luci-app-devportal/compile V=s
```

### 2.3 方式 B：作为本地 feed

feed 的根目录下需要包含包目录，例如：

```sh
mkdir -p ~/devportal-feed
cp -R /path/to/luci-app-devportal ~/devportal-feed/luci-app-devportal

# 在 SDK 根目录执行
echo 'src-link devportal '"$HOME"'/devportal-feed' >> feeds.conf.default
./scripts/feeds update devportal
./scripts/feeds install luci-app-devportal
make package/luci-app-devportal/compile V=s
```

（如果 `feeds.conf.default` 里已有同名 feed，请先去掉旧行；新增行建议放在
`luci` 之后，避免覆盖依赖包。`src-link` 的路径要用绝对路径。）

### 2.4 产物位置与可选配置

编译成功后，`.ipk` 位于 SDK 的：

```text
bin/packages/<arch>/<feed>/luci-app-devportal_0.1.0-2_all.ipk
```

例如本地 feed 名为 `devportal`、架构 `x86_64` 时为
`bin/packages/x86_64/devportal/luci-app-devportal_0.1.0-2_all.ipk`；直接拷到
`package/` 时 feed 通常显示为 `base`。用 `find bin -name 'luci-app-devportal_*.ipk'`
可以定位。

如果想把插件直接编进固件镜像，可 `make menuconfig`：

```text
LuCI  →  3. Applications  →  luci-app-devportal
```

然后正常运行 `make`。仅打包插件则不需要这一步。

### 2.5 Makefile 说明

- `PKG_NAME=luci-app-devportal`、`PKG_VERSION=0.1.0`、`PKG_RELEASE=2`、
  `PKGARCH:=all`、`SECTION:=luci`、`CATEGORY:=LuCI`、`SUBMENU:=3. Applications`。
- `DEPENDS` 见第 0 节；按 iStoreOS 24.10.8 的实际包名填写
  （`nftables-json` 而不是 `nftables`）。
- `Build/Prepare`、`Build/Configure`、`Build/Compile` 均为空：没有源码包、
  不需要下载或编译。
- `Package/luci-app-devportal/install` **遍历 `root/` 下所有普通文件**并按路径
  选择 `$(INSTALL_CONF)` / `$(INSTALL_BIN)` / `$(INSTALL_DATA)`：
  - `etc/config/*` → `INSTALL_CONF`（0600）
  - `etc/init.d/*`、`*.sh`、以及源文件带可执行位的文件 → `INSTALL_BIN`
  - 其余 → `INSTALL_DATA`
  - 自动跳过 `.DS_Store`、`._*`、`.gitkeep`、`*~`
  - 以后往 `root/` 加文件无需改 Makefile；如果新增的顶层目录不在
    `etc/`、`usr/`、`www/` 下，请同步更新 `scripts/verify-ipk.sh` 的检查。
- `Package/luci-app-devportal/conffiles` 声明 `/etc/config/devportal`。
- **postinst / prerm 机制（OpenWrt 24.10）**：构建系统会把自定义的
  `Package/.../postinst` 保存为 `postinst-pkg`，并生成一个通用的 `postinst`
  包装脚本去调用 `default_postinst`；`default_postinst` 会 source
  `postinst-pkg`，随后 enable（首次安装）/start 包内的 `/etc/init.d/*`。
  `prerm` 同理（`prerm-pkg` + `default_prerm`）。因此：
  - **不要**在自定义 `postinst` / `prerm` 块里再调用 `default_postinst` /
    `default_prerm`，否则会递归。
  - 自定义 `postinst` 会创建 `/etc/devportal`（0700）、显式执行
    `/etc/init.d/devportal enable`、清理 LuCI 菜单/模块缓存（`/tmp/luci-*`、
    `HUP rpcd`）。
  - 自定义 `prerm` 会在卸载/升级前 `stop` 并 `disable` 服务；包装脚本的
    `default_prerm` 也会处理。
  - 镜像构建时（`IPKG_INSTROOT` 非空）只在 rootfs 里创建 `/etc/devportal`，
    不会碰宿主机服务。
- 本地 `build-ipk.sh` 生成的是同一套结构（`postinst` 包装 +
  `postinst-pkg`、`prerm` 包装 + `prerm-pkg`），所以本地包和 SDK 包的
  安装行为一致。

---

## 3. 安装到 iStoreOS

> 以下命令请按自己的实际地址替换 `root@10.10.10.252`。打包流程不会自动
> 执行它们；这些步骤由使用者手动运行。

### 3.1 上传

```sh
# 方式 1：scp（需要设备上的 sftp-server）
scp dist/luci-app-devportal_0.1.0-2_all.ipk root@10.10.10.252:/tmp/

# 方式 2：设备没有 sftp-server 时，用 ssh + cat
cat dist/luci-app-devportal_0.1.0-2_all.ipk | \
  ssh root@10.10.10.252 'cat > /tmp/luci-app-devportal_0.1.0-2_all.ipk'
```

### 3.2 安装

```sh
ssh root@10.10.10.252 '
  # 依赖一般已随 iStoreOS 24.10 预装；如需刷新索引可先 opkg update
  opkg install /tmp/luci-app-devportal_0.1.0-2_all.ipk
'
```

安装时 opkg 会执行 `postinst`（经 `default_postinst`）：

1. 创建 `/etc/devportal`（0700）；
2. `/etc/init.d/devportal enable`，并 start 服务；
3. 清理 LuCI 菜单/模块缓存。

首次安装不启动任何映射（`/etc/devportal/state.json` 由后端首次写入时创建），
已绑定数为 0，这是预期行为。刷新 LuCI 后入口为：

```text
服务 → 内网设备暴露
```

### 3.3 安装后检查

```sh
ssh root@10.10.10.252 '
  opkg status luci-app-devportal | head -25
  ls -l /etc/init.d/devportal /etc/rc.d/S*devportal
  /etc/init.d/devportal enabled && echo "service enabled"
  ls -ld /etc/devportal
  logread -e devportal | tail -30
'
```

绑定并打开一台设备后，可以确认内核状态：

```sh
ssh root@10.10.10.252 '
  nft list table inet devportal
  ip -4 -o addr show dev eth0 | grep devportal
'
```

`nft list table inet devportal` 仅在存在启用中的映射时才会出现（没有启用设备时
插件不保留 NAT 规则）。关于 nft / `/32` 规则的细节见 [DESIGN.md](../DESIGN.md)。

如果报 `Cannot satisfy the following dependencies`，说明目标机缺少第 0 节列出的
某个包：先 `opkg update`，再按缺的包名安装；iStoreOS 24.10.8 上这些包默认都在。
如果 `opkg install` 提示同版本已安装，可加 `--force-reinstall`：

```sh
opkg install --force-reinstall /tmp/luci-app-devportal_0.1.0-2_all.ipk
```

### 3.4 重启服务 / 手动重载

日常不需要手动重启；`postinst` 已经 enable + start。修改配置或排查时：

```sh
ssh root@10.10.10.252 '
  /etc/init.d/devportal restart
  sleep 1
  logread -e devportal | tail -20
'
```

`restart` 会先 `stop`（清理 `table inet devportal` 与本插件在 uplink 上的池内
`/32`）再按 `/etc/devportal/state.json` 重新应用。不要用 `fw4 restart` 代替；
本插件不修改 fw4。

### 3.5 升级

```sh
scp dist/luci-app-devportal_0.1.0-2_all.ipk root@10.10.10.252:/tmp/devportal.ipk
ssh root@10.10.10.252 'opkg install /tmp/devportal.ipk'
```

opkg 升级流程：旧包 `prerm`（停止并 disable 服务）→ 替换文件 → 新包 `postinst`
（`default_postinst` 重新 enable 并 start，`/etc/devportal` 保留）。`/etc/config/devportal`
在 `conffiles` 中，升级时保留用户已有配置；`/etc/devportal/state.json` 不属于包
文件，同样保留。升级后无需手工重启服务（如果 init 脚本的 start 不幂等，可再
执行一次 `/etc/init.d/devportal restart` 并查看 `logread`）。

### 3.6 卸载

```sh
ssh root@10.10.10.252 '
  /etc/init.d/devportal stop
  opkg remove luci-app-devportal
'
```

`prerm` 也会 stop/disable 服务并清理本插件创建的 nft 表与 `/32`。卸载后：

- `/etc/config/devportal` 属于 conffile，opkg 可能保留（取决于 opkg 的处理；
  需要干净环境时先确认再手动删除）；
- `/etc/devportal/`（含 `state.json`）由运行时创建，opkg 不会删除；不需要
  保留映射记录时可手动 `rm -rf /etc/devportal`（先确认不再需要）；
- 若只是停用而不是卸载，执行 `/etc/init.d/devportal stop` 和
  `/etc/init.d/devportal disable` 即可。

---

## 4. 与其它 OpenWrt 版本的差异与限制

- 目标只针对 iStoreOS 24.10 / OpenWrt 24.10 系。包依赖名（`nftables-json`、
  `luci-lua-runtime`、`luci-compat` 等）以 iStoreOS 24.10.8 实际安装的包为准；
  更老或更新的 OpenWrt 版本请自行核对并调整 `DEPENDS`。
- `postinst` 依赖 OpenWrt 的 `/lib/functions.sh`（`default_postinst` /
  `default_prerm`）。在非 OpenWrt 系统上 `postinst` 会因找不到该文件而不做
  任何事（也不应把本包安装到非 OpenWrt 系统）。
- 本地打包不校验版本号之外的兼容性，也不执行运行期测试；后端 Lua、nft 规则、
  LuCI 页面等测试见仓库测试与 [DESIGN.md](../DESIGN.md) 第 14 节。
- 构建后曾用 `opkg install --noaction` 只读解析，随后在真实 iStoreOS 上
  临时安装并完成了绑定、stop/start、解除、卸载验收（详见
  [DESIGN.md](../DESIGN.md) 第 14 节）。卸载后 `/etc/devportal` 的状态和
  临时测试文件已删除，恢复到安装前状态。
