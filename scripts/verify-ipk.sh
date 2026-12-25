#!/bin/sh
# Verify a locally built luci-app-devportal .ipk WITHOUT installing it.
#
# Checks the OpenWrt 24.10 .ipk container (an outer gzip-compressed tar holding
# ./debian-binary, ./data.tar.gz and ./control.tar.gz), control metadata and
# maintainer scripts, the data tree, required files and permissions, and (with
# --root) that the archive is byte-for-byte identical to the ./root source tree.
#
# Usage: scripts/verify-ipk.sh [--root DIR] <file.ipk>
# Standard tools only: tar, gzip, awk, find, cmp, diff, ...
set -eu
umask 022

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
PROG=$(basename -- "$0")

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

ok() {
	printf '  ok: %s\n' "$*"
}

usage() {
	cat <<'EOF'
Usage: scripts/verify-ipk.sh [--root DIR] <file.ipk>

Verify an .ipk built for luci-app-devportal without installing it.

Options:
  --root DIR   Also compare the data archive with the given root/ source tree
               (file list, file contents and permission bits).  The build
               script passes --root automatically.
  -h, --help   Show this help

The archive is unpacked into a private temporary directory only; nothing is
installed and no system configuration is touched.
EOF
}

ROOT_DIR=
IPK=
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help)
			usage
			exit 0
			;;
		--root)
			[ $# -ge 2 ] || fail "--root 需要一个目录参数"
			ROOT_DIR=$2
			shift 2
			;;
		--root=*)
			ROOT_DIR=${1#*=}
			shift
			;;
		--)
			shift
			break
			;;
		-*)
			fail "未知选项: $1（用 --help 查看用法）"
			;;
		*)
			[ -z "$IPK" ] || fail "只能指定一个 ipk 文件"
			IPK=$1
			shift
			;;
	esac
done

[ -n "$IPK" ] || { usage >&2; exit 2; }
[ -f "$IPK" ] || fail "找不到 ipk 文件: $IPK"
IPK=$(CDPATH= cd -- "$(dirname -- "$IPK")" && pwd)/$(basename -- "$IPK")

if [ -n "$ROOT_DIR" ]; then
	[ -d "$ROOT_DIR" ] || fail "--root 指定的目录不存在: $ROOT_DIR"
	ROOT_DIR=$(CDPATH= cd -- "$ROOT_DIR" && pwd)
fi

for cmd in awk cat cmp diff dirname find gzip head mkdir mktemp rm sed sh sort stat tar tr uname wc; do
	command -v "$cmd" >/dev/null 2>&1 || fail "缺少必需命令: $cmd"
done

# Expected metadata: read the Makefile when present (the build script does the
# same); otherwise fall back to the package name and only check the essentials.
make_var() {
	awk -v name="$1" '
		{
			line = $0
			sub(/^[ \t]+/, "", line)
			if (index(line, name ":=") == 1 || index(line, name "?=") == 1 || index(line, name "=") == 1) {
				sub(/^[^=]*=[ \t]*/, "", line)
				sub(/[ \t]+$/, "", line)
				print line
				exit
			}
		}
	' "$REPO_DIR/Makefile"
}

PKG_NAME=luci-app-devportal
PKG_VERSION=
PKG_RELEASE=
RAW_DEPENDS=
if [ -f "$REPO_DIR/Makefile" ]; then
	name=$(make_var PKG_NAME)
	if [ -n "$name" ]; then PKG_NAME=$name; fi
	PKG_VERSION=$(make_var PKG_VERSION)
	PKG_RELEASE=$(make_var PKG_RELEASE)
	RAW_DEPENDS=$(make_var DEPENDS)
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/luci-app-devportal-verify.XXXXXX") || fail "无法创建临时目录"
cleanup() {
	rm -rf "$WORK"
}
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'verify: %s\n' "$IPK"

# ---------------------------------------------------------------------------
# 1. outer container: OpenWrt 24.10 .ipk is a gzip-compressed tar holding
#    ./debian-binary, ./data.tar.gz and ./control.tar.gz (NOT a legacy ar file)
# ---------------------------------------------------------------------------
printf '!<arch>' > "$WORK/ar.magic"
if head -c 7 "$IPK" 2>/dev/null | cmp -s - "$WORK/ar.magic"; then
	fail "这是旧式 ar 容器；OpenWrt/iStoreOS 24.10 的 opkg 只接受 tar.gz 外层 .ipk（旧格式会报 Malformed package file）"
fi
gzip -t "$IPK" 2>/dev/null || fail "不是有效的 gzip 压缩 .ipk（OpenWrt 24.10 外层应为 tar.gz）"
if ! tar -tzf "$IPK" > "$WORK/outer.entries" 2> "$WORK/outer.err"; then
	cat "$WORK/outer.err" >&2
	fail ".ipk 外层不是有效的 tar.gz"
fi
cat > "$WORK/outer.expected" <<'EOF'
./debian-binary
./data.tar.gz
./control.tar.gz
EOF
if ! diff -u "$WORK/outer.expected" "$WORK/outer.entries" > "$WORK/outer.diff"; then
	cat "$WORK/outer.diff" >&2
	fail ".ipk 外层成员/顺序不符合 OpenWrt 24.10 格式（应为 ./debian-binary、./data.tar.gz、./control.tar.gz）"
fi
ok "外层 tar.gz 成员: ./debian-binary, ./data.tar.gz, ./control.tar.gz"

mkdir -p "$WORK/outer" "$WORK/control" "$WORK/data"
if ! tar -xzf "$IPK" -C "$WORK/outer" 2> "$WORK/outer.err"; then
	cat "$WORK/outer.err" >&2
	fail ".ipk 外层解包失败"
fi
for member in debian-binary data.tar.gz control.tar.gz; do
	[ -f "$WORK/outer/$member" ] || fail ".ipk 外层缺少 $member"
done
links=$(find "$WORK/outer" -type l -print)
[ -z "$links" ] || fail ".ipk 外层包含符号链接: $links"
[ "$(cat "$WORK/outer/debian-binary")" = "2.0" ] || fail "debian-binary 内容应为 2.0"
ok "debian-binary = 2.0"

# ---------------------------------------------------------------------------
# 2. gzip/tar integrity + safe entry names
# ---------------------------------------------------------------------------
gzip -t "$WORK/outer/control.tar.gz" 2>/dev/null || fail "control.tar.gz 不是有效的 gzip 数据"
gzip -t "$WORK/outer/data.tar.gz" 2>/dev/null || fail "data.tar.gz 不是有效的 gzip 数据"

if ! tar -tzf "$WORK/outer/control.tar.gz" > "$WORK/control.entries" 2> "$WORK/control.err"; then
	cat "$WORK/control.err" >&2
	fail "control.tar.gz 不是有效的 tar 归档"
fi
if ! tar -tzf "$WORK/outer/data.tar.gz" > "$WORK/data.entries" 2> "$WORK/data.err"; then
	cat "$WORK/data.err" >&2
	fail "data.tar.gz 不是有效的 tar 归档"
fi
[ -s "$WORK/control.entries" ] || fail "control.tar.gz 是空归档"
[ -s "$WORK/data.entries" ] || fail "data.tar.gz 是空归档"

while IFS= read -r entry; do
	case "$entry" in
		/*) fail "data 中存在绝对路径: $entry" ;;
	esac
	case "/$entry/" in
		*/../*) fail "data 中存在 .. 路径: $entry" ;;
	esac
	case "$entry" in
		./._*|./.DS_Store|*/._*|*/.DS_Store|*/__MACOSX/*|./__MACOSX/*)
			fail "data 中包含 macOS 元数据文件: $entry"
			;;
	esac
	rel=${entry#./}
	case "$rel" in
		''|.|etc/*|usr/*|www/*) ;;
		*) fail "data 中包含预期之外的顶层路径: $entry" ;;
	esac
done < "$WORK/data.entries"

while IFS= read -r entry; do
	case "$entry" in
		/*) fail "control 中存在绝对路径: $entry" ;;
	esac
	case "/$entry/" in
		*/../*) fail "control 中存在 .. 路径: $entry" ;;
	esac
done < "$WORK/control.entries"
ok "gzip/tar 完整性通过；条目路径安全"

if ! tar -xzf "$WORK/outer/control.tar.gz" -C "$WORK/control" 2> "$WORK/control.err"; then
	cat "$WORK/control.err" >&2
	fail "解压 control.tar.gz 失败"
fi
if ! tar -xzf "$WORK/outer/data.tar.gz" -C "$WORK/data" 2> "$WORK/data.err"; then
	cat "$WORK/data.err" >&2
	fail "解压 data.tar.gz 失败"
fi

links=$(find "$WORK/data" "$WORK/control" -type l -print)
[ -z "$links" ] || fail "归档中包含符号链接: $links"

# ---------------------------------------------------------------------------
# 3. control metadata
# ---------------------------------------------------------------------------
CONTROL="$WORK/control/control"
[ -f "$CONTROL" ] || fail "control.tar.gz 中缺少 control 文件"

ctrl_field() {
	awk -v key="$1" 'BEGIN { pat = "^" key ": *" } $0 ~ pat { sub(pat, ""); print; exit }' "$CONTROL"
}

pkg=$(ctrl_field Package)
[ "$pkg" = "$PKG_NAME" ] || fail "control Package=${pkg}，应为 ${PKG_NAME}"

version=$(ctrl_field Version)
[ -n "$version" ] || fail "control 缺少 Version"
if [ -n "$PKG_VERSION" ] && [ -n "$PKG_RELEASE" ]; then
	[ "$version" = "$PKG_VERSION-$PKG_RELEASE" ] || fail "control Version=${version}，Makefile 为 ${PKG_VERSION}-${PKG_RELEASE}"
fi

arch=$(ctrl_field Architecture)
[ "$arch" = "all" ] || fail "control Architecture=${arch}，应为 all"

maintainer=$(ctrl_field Maintainer)
[ -n "$maintainer" ] || fail "control 缺少 Maintainer"

grep -q '^Description: .' "$CONTROL" || fail "control 缺少 Description"
grep -q '^Section: luci$' "$CONTROL" || fail "control 缺少 Section: luci"

installed_size=$(ctrl_field Installed-Size)
if [ -n "$installed_size" ]; then
	case "$installed_size" in
		''|*[!0-9]*) fail "control Installed-Size 不是整数: $installed_size" ;;
	esac
fi
ok "control: Package=$pkg Version=$version Architecture=$arch"

depends=$(ctrl_field Depends)
[ -n "$depends" ] || fail "control 缺少 Depends"
for dep in luci-base luci-compat luci-lib-jsonc luci-lua-runtime; do
	case ", $depends," in
		*", $dep,"*) ;;
		*) fail "Depends 缺少核心依赖: $dep" ;;
	esac
done
if [ -n "$RAW_DEPENDS" ]; then
	for raw in $RAW_DEPENDS; do
		dep=${raw#+}
		case ", $depends," in
			*", $dep,"*) ;;
			*) fail "Depends 缺少 Makefile 声明的依赖: $dep" ;;
		esac
	done
fi
ok "Depends: $depends"

CONFFILES="$WORK/control/conffiles"
[ -f "$CONFFILES" ] || fail "control.tar.gz 中缺少 conffiles"
grep -qx '/etc/config/devportal' "$CONFFILES" || fail "conffiles 未列出 /etc/config/devportal"
ok "conffiles: /etc/config/devportal"

# ---------------------------------------------------------------------------
# 4. maintainer scripts (OpenWrt 24.10 layout: wrapper + *-pkg body)
# ---------------------------------------------------------------------------
for wrapper in postinst prerm; do
	f="$WORK/control/$wrapper"
	[ -f "$f" ] || fail "control.tar.gz 中缺少 $wrapper"
	[ -x "$f" ] || fail "control/$wrapper 缺少可执行权限"
	sh -n "$f" || fail "control/$wrapper 存在 shell 语法错误"
done
grep -q 'default_postinst' "$WORK/control/postinst" || fail "postinst 包装脚本未调用 default_postinst"
grep -q 'default_prerm' "$WORK/control/prerm" || fail "prerm 包装脚本未调用 default_prerm"

for body in postinst-pkg prerm-pkg; do
	f="$WORK/control/$body"
	[ -f "$f" ] || fail "control.tar.gz 中缺少 ${body}（Makefile 自定义脚本体）"
	sh -n "$f" || fail "control/$body 存在 shell 语法错误"
done
grep -q '/etc/init\.d/devportal' "$WORK/control/postinst-pkg" || fail "postinst-pkg 未引用 /etc/init.d/devportal"
grep -q 'enable' "$WORK/control/postinst-pkg" || fail "postinst-pkg 未 enable 服务"
grep -q 'etc/devportal' "$WORK/control/postinst-pkg" || fail "postinst-pkg 未创建 /etc/devportal 运行目录"
grep -q '/etc/init\.d/devportal' "$WORK/control/prerm-pkg" || fail "prerm-pkg 未引用 /etc/init.d/devportal"
ok "postinst/prerm 可执行；postinst-pkg 会 enable /etc/init.d/devportal 并创建 /etc/devportal"

# ---------------------------------------------------------------------------
# 5. data tree: required files, permissions, JS/CSS
# ---------------------------------------------------------------------------
require_file() {
	[ -f "$WORK/data/$1" ] || fail "data 缺少文件: $1"
}
require_exec() {
	require_file "$1"
	[ -x "$WORK/data/$1" ] || fail "data 中 $1 不可执行"
}

require_file "etc/config/devportal"
require_exec "etc/init.d/devportal"
require_file "usr/lib/lua/luci/controller/devportal.lua"
require_file "usr/share/luci/menu.d/luci-app-devportal.json"
require_exec "usr/share/devportal/apply.sh"

[ -d "$WORK/data/usr/share/devportal" ] || fail "data 缺少目录: usr/share/devportal/"
find "$WORK/data/usr/share/devportal" -type f -name '*.lua' -print > "$WORK/backend.lua"
[ -s "$WORK/backend.lua" ] || fail "usr/share/devportal/ 下没有 Lua 模块"

[ -f "$WORK/data/www/luci-static/resources/view/devportal/main.js" ] || fail "data 缺少文件: www/luci-static/resources/view/devportal/main.js"
[ -d "$WORK/data/www" ] || fail "data 缺少目录: www/"
find "$WORK/data/www" -type f -name '*.js' -print > "$WORK/www.js"
find "$WORK/data/www" -type f -name '*.css' -print > "$WORK/www.css"
[ -s "$WORK/www.js" ] || fail "data 中没有 JavaScript 文件"
[ -s "$WORK/www.css" ] || fail "data 中没有 CSS 文件（样式文件必须随包安装）"
ok "data 必需文件齐全：config/init.d/controller/menu.d/后端 Lua/JS/CSS"

# .sh scripts and init scripts must be executable.
find "$WORK/data" -type f -name '*.sh' -print > "$WORK/data.shfiles"
find "$WORK/data/etc/init.d" -type f -print > "$WORK/data.initfiles"
while IFS= read -r f; do
	[ -x "$f" ] || fail "data 中的脚本不可执行: ${f#"$WORK/data/"}"
done < "$WORK/data.shfiles"
while IFS= read -r f; do
	[ -x "$f" ] || fail "data 中的 init 脚本不可执行: ${f#"$WORK/data/"}"
done < "$WORK/data.initfiles"

stat_mode() {
	case "$(uname -s)" in
		Darwin|*BSD) stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1" ;;
		*) stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" ;;
	esac
}

# ---------------------------------------------------------------------------
# 6. optional: byte-for-byte comparison with the root/ source tree
# ---------------------------------------------------------------------------
if [ -n "$ROOT_DIR" ]; then
	( cd "$ROOT_DIR" && find . -type f ! -name '.DS_Store' ! -name '._*' ! -name '.gitkeep' ! -name '*~' -print ) | LC_ALL=C sort > "$WORK/root.files"
	( cd "$WORK/data" && find . -type f -print ) | LC_ALL=C sort > "$WORK/data.files"
	if ! diff -u "$WORK/root.files" "$WORK/data.files" > "$WORK/files.diff"; then
		cat "$WORK/files.diff" >&2
		fail "data 文件列表与 $ROOT_DIR 不一致"
	fi
	while IFS= read -r entry; do
		rel=${entry#./}
		cmp -s "$ROOT_DIR/$rel" "$WORK/data/$rel" || fail "文件内容不一致: $rel"
		case "$rel" in
			etc/config/*) expected=600 ;;
			etc/init.d/*|*.sh) expected=755 ;;
			*)
				if [ -x "$ROOT_DIR/$rel" ]; then expected=755; else expected=644; fi
				;;
		esac
		actual=$(stat_mode "$WORK/data/$rel")
		[ "$actual" = "$expected" ] || fail "权限不符: $rel 为 ${actual:-?}，应为 $expected"
	done < "$WORK/root.files"
	ok "data 与 root/ 源树一致（$(wc -l < "$WORK/data.files" | tr -d ' ') 个文件，内容与权限位均匹配）"
else
	# Without a source tree, at least check the permission bits that matter.
	[ "$(stat_mode "$WORK/data/etc/config/devportal")" = "600" ] || fail "etc/config/devportal 权限应为 0600"
	[ "$(stat_mode "$WORK/data/etc/init.d/devportal")" = "755" ] || fail "etc/init.d/devportal 权限应为 0755"
	ok "权限: etc/config/devportal=0600, etc/init.d/devportal=0755"
fi

if [ -f "$WORK/data.files" ]; then
	N=$(wc -l < "$WORK/data.files" | tr -d ' ')
else
	N=$(find "$WORK/data" -type f | wc -l | tr -d ' ')
fi
printf '  ok: data 共 %s 个普通文件\n' "$N"
printf 'PASS: %s\n' "$IPK"
