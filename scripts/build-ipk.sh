#!/bin/sh
# Build luci-app-devportal_<version>-<release>_all.ipk on macOS/Linux
# without the OpenWrt SDK, brew or opkg.
#
# Everything is assembled from the repository's ./root tree and the metadata
# declared in ./Makefile (version, maintainer, dependencies, description,
# conffiles, postinst, prerm).  Only standard system tools are used:
# POSIX sh, awk, find, tar and gzip.
#
# The .ipk container follows the OpenWrt 24.10 format produced by
# scripts/ipkg-build: a gzip-compressed tar holding ./debian-binary,
# ./data.tar.gz and ./control.tar.gz.  (The legacy ar container is rejected by
# iStoreOS 24.10 opkg with "Malformed package file" and is not produced.)
#
# Usage: scripts/build-ipk.sh [options]     (run with --help for details)
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
MAKEFILE="$REPO_DIR/Makefile"
ROOT_SRC="$REPO_DIR/root"
PROG=$(basename -- "$0")

die() {
	printf '%s: error: %s\n' "$PROG" "$*" >&2
	exit 1
}

info() {
	printf '%s: %s\n' "$PROG" "$*"
}

usage() {
	cat <<'EOF'
Usage: scripts/build-ipk.sh [options]

Build an installable OpenWrt .ipk for luci-app-devportal from the local
./root tree, without the OpenWrt SDK or opkg.

Options:
  --output DIR     Write the .ipk (and .sha256) to DIR instead of ./dist
  --no-verify      Skip scripts/verify-ipk.sh after building (debugging only)
  --keep-stage     Keep the temporary staging directory for inspection
  -h, --help       Show this help

Environment:
  SOURCE_DATE_EPOCH  Unix timestamp used for tar/gzip timestamps
                     (default: last git commit time, else current time)
  TMPDIR             Where the temporary staging directory is created

Output:
  dist/luci-app-devportal_<PKG_VERSION>-<PKG_RELEASE>_all.ipk
  dist/luci-app-devportal_<PKG_VERSION>-<PKG_RELEASE>_all.ipk.sha256

The .ipk is an OpenWrt 24.10-style package: an outer gzip-compressed tar
containing ./debian-binary (2.0), ./data.tar.gz and ./control.tar.gz.
This is the container format produced by OpenWrt 24.10's ipkg-build and
accepted by iStoreOS 24.10's opkg.  A legacy ar-based .ipk fails there with
"pkg_init_from_file: Malformed package file".

The package contains no compiled code.  Files under root/ are installed as:
  etc/config/*                    0600
  etc/init.d/*, *.sh, executable  0755
  everything else                 0644
and are stored in the tar archives as root:root (uid/gid 0).

Post-install handling mirrors the OpenWrt SDK package layout:
  control/postinst      generated wrapper -> default_postinst
  control/postinst-pkg  the postinst block from ./Makefile (sourced by wrapper)
  control/prerm         generated wrapper -> default_prerm
  control/prerm-pkg     the prerm block from ./Makefile (sourced by wrapper)
So the locally built .ipk behaves like an SDK-built one on iStoreOS/OpenWrt.
EOF
}

OUTPUT_DIR="$REPO_DIR/dist"
VERIFY=1
KEEP_STAGE=0

while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help)
			usage
			exit 0
			;;
		--no-verify)
			VERIFY=0
			shift
			;;
		--keep-stage)
			KEEP_STAGE=1
			shift
			;;
		--output)
			[ $# -ge 2 ] || die "--output 需要一个目录参数"
			OUTPUT_DIR=$2
			shift 2
			;;
		--output=*)
			OUTPUT_DIR=${1#*=}
			[ -n "$OUTPUT_DIR" ] || die "--output 不能为空"
			shift
			;;
		--)
			shift
			break
			;;
		-*)
			die "未知选项: $1（用 --help 查看用法）"
			;;
		*)
			die "不接受位置参数: $1（产物输出到 dist/ 或 --output 指定目录）"
			;;
	esac
done

for cmd in awk cat chmod cp date find gzip mkdir mktemp rm sed sort tar touch tr wc; do
	command -v "$cmd" >/dev/null 2>&1 || die "缺少必需命令: $cmd"
done

[ -f "$MAKEFILE" ] || die "找不到 Makefile: $MAKEFILE"
[ -d "$ROOT_SRC" ] || die "找不到 root/: ${ROOT_SRC}（先实现插件文件，见 DESIGN.md）"

# ---------------------------------------------------------------------------
# Read metadata / maintainer-script bodies from the Makefile (single source).
# ---------------------------------------------------------------------------

# make_var NAME: print the value of a "NAME:=value", "NAME?=value" or
# "NAME=value" line (leading indentation is ignored, as in package defines).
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
	' "$MAKEFILE"
}

# read_make_define "Package/foo/postinst": print the lines between the
# matching "define ..." and "endef".
read_make_define() {
	awk -v start="define $1" '
		{
			line = $0
			sub(/\r$/, "", line)
			sub(/[ \t]+$/, "", line)
			if (!inside) {
				if (line == start) inside = 1
				next
			}
			if (line == "endef") exit
			print
		}
	' "$MAKEFILE"
}

PKG_NAME=$(make_var PKG_NAME)
PKG_VERSION=$(make_var PKG_VERSION)
PKG_RELEASE=$(make_var PKG_RELEASE)
PKG_MAINTAINER=$(make_var PKG_MAINTAINER)
RAW_DEPENDS=$(make_var DEPENDS)

[ -n "$PKG_NAME" ] || die "Makefile 中缺少 PKG_NAME"
[ -n "$PKG_VERSION" ] || die "Makefile 中缺少 PKG_VERSION"
[ -n "$PKG_RELEASE" ] || die "Makefile 中缺少 PKG_RELEASE"
[ -n "$PKG_MAINTAINER" ] || die "Makefile 中缺少 PKG_MAINTAINER"
[ -n "$RAW_DEPENDS" ] || die "Makefile 中缺少 DEPENDS"

DEPENDS=$(printf '%s\n' "$RAW_DEPENDS" | awk '{
	for (i = 1; i <= NF; i++) {
		d = $i
		sub(/^\+/, "", d)
		out = out (i > 1 ? ", " : "") d
	}
	print out
}')
[ -n "$DEPENDS" ] || die "无法从 Makefile 的 DEPENDS 生成依赖列表"

RAW_DESCRIPTION=$(read_make_define "Package/$PKG_NAME/description")
DESC_LINES=$(printf '%s\n' "$RAW_DESCRIPTION" | awk '{
	line = $0
	sub(/^[ \t]+/, "", line)
	sub(/[ \t]+$/, "", line)
	if (line != "") print line
}')
[ -n "$DESC_LINES" ] || die "Makefile 中缺少 Package/$PKG_NAME/description"

DESC_FIRST=$(printf '%s\n' "$DESC_LINES" | awk 'NR == 1 { print; exit }')
DESC_REST=$(printf '%s\n' "$DESC_LINES" | awk 'NR > 1')

RAW_CONFFILES=$(read_make_define "Package/$PKG_NAME/conffiles")
CONFFILES=$(printf '%s\n' "$RAW_CONFFILES" | awk 'NF')
[ -n "$CONFFILES" ] || CONFFILES="/etc/config/devportal"

# Timestamps: deterministic given SOURCE_DATE_EPOCH (or the last git commit).
if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
	EPOCH=$SOURCE_DATE_EPOCH
elif command -v git >/dev/null 2>&1 && EPOCH=$(git -C "$REPO_DIR" log -1 --format=%ct 2>/dev/null) && [ -n "$EPOCH" ]; then
	:
else
	EPOCH=$(date +%s)
fi
case "$EPOCH" in
	''|*[!0-9]*) die "SOURCE_DATE_EPOCH 必须是非负整数: $EPOCH" ;;
esac

TSTAMP=
if TSTAMP=$(date -u -d "@$EPOCH" +%Y%m%d%H%M.%S 2>/dev/null); then
	:
elif TSTAMP=$(date -u -r "$EPOCH" +%Y%m%d%H%M.%S 2>/dev/null); then
	:
else
	TSTAMP=
fi

# ---------------------------------------------------------------------------
# Staging directory
# ---------------------------------------------------------------------------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/luci-app-devportal-build.XXXXXX") || die "无法创建临时目录"

cleanup() {
	if [ "$KEEP_STAGE" = "1" ]; then
		printf '%s: staging directory kept at %s\n' "$PROG" "$WORK"
	else
		rm -rf "$WORK"
	fi
}
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$WORK/control" "$WORK/data"

# Copy the whole root/ tree, then drop metadata files that must never be
# shipped (.DS_Store, AppleDouble ._*, editor backups, .gitkeep).
if ! COPYFILE_DISABLE=1 cp -R "$ROOT_SRC/." "$WORK/data/"; then
	die "复制 root/ 到暂存目录失败"
fi
find "$WORK/data" -type f \( -name '.DS_Store' -o -name '._*' -o -name '.gitkeep' -o -name '*~' \) -exec rm -f {} +
if command -v xattr >/dev/null 2>&1; then
	xattr -cr "$WORK/data" 2>/dev/null || true
fi

links=$(find "$WORK/data" -type l -print)
[ -z "$links" ] || die "root/ 中包含符号链接，当前打包脚本只支持普通文件: $links"

( cd "$WORK/data" && find . -type f -print ) | LC_ALL=C sort > "$WORK/data.files"
FILE_COUNT=$(wc -l < "$WORK/data.files" | tr -d ' ')
[ "$FILE_COUNT" -gt 0 ] || die "root/ 下没有可打包的文件"

# Normalise directory and file permissions (independent of checkout umask).
find "$WORK/data" -type d -exec chmod 0755 {} +
while IFS= read -r entry; do
	rel=${entry#./}
	src="$ROOT_SRC/$rel"
	case "$rel" in
		etc/config/*) mode=0600 ;;
		etc/init.d/*|*.sh) mode=0755 ;;
		*)
			if [ -x "$src" ]; then mode=0755; else mode=0644; fi
			;;
	esac
	chmod "$mode" "$WORK/data/$rel"
done < "$WORK/data.files"

# ---------------------------------------------------------------------------
# data.tar.gz
# ---------------------------------------------------------------------------
# Create a GNU-format tar.gz from the entries named in LISTFILE (relative to
# SRC), without recursion, sorted by the caller, owned by root:root with
# empty user/group names like OpenWrt 24.10's ipkg-build.  Optional SIZEFILE
# receives the uncompressed tar size (OpenWrt's Installed-Size value).
create_tar_gz() {
	src=$1
	list=$2
	out=$3
	sizefile=${4:-}
	tarfile="$out.tar"
	if tar --version 2>/dev/null | grep -q 'GNU tar'; then
		( cd "$src" && COPYFILE_DISABLE=1 tar --format=gnu --numeric-owner --owner=0 --group=0 --no-recursion -cf "$tarfile" -T "$list" ) || return 1
	else
		( cd "$src" && COPYFILE_DISABLE=1 tar --format=gnutar --uid 0 --gid 0 --uname '' --gname '' --no-xattrs --no-recursion -cf "$tarfile" -T "$list" ) || return 1
	fi
	if [ -n "$sizefile" ]; then
		wc -c < "$tarfile" | tr -d ' ' > "$sizefile"
	fi
	gzip -n -9 -c "$tarfile" > "$out" || return 1
	rm -f "$tarfile"
}

# Deterministic member order: ".", then every path sorted bytewise (like
# OpenWrt ipkg-build's --sort=name).
( cd "$WORK/data" && find . -print ) | LC_ALL=C sort > "$WORK/data.list"
if [ -n "$TSTAMP" ]; then
	find "$WORK/data" -exec touch -t "$TSTAMP" {} + 2>/dev/null || true
fi
create_tar_gz "$WORK/data" "$WORK/data.list" "$WORK/data.tar.gz" "$WORK/data.size" || die "打包 data.tar.gz 失败"

# OpenWrt 24.10's ipkg-build sets Installed-Size to the uncompressed data.tar
# size in bytes (not the sum of file sizes).
INSTALLED_SIZE=$(cat "$WORK/data.size")
[ -n "$INSTALLED_SIZE" ] || INSTALLED_SIZE=0

# ---------------------------------------------------------------------------
# control archive contents: control, conffiles, postinst/prerm + *-pkg bodies
# ---------------------------------------------------------------------------
{
	printf 'Package: %s\n' "$PKG_NAME"
	printf 'Version: %s-%s\n' "$PKG_VERSION" "$PKG_RELEASE"
	printf 'Depends: %s\n' "$DEPENDS"
	printf 'Section: luci\n'
	printf 'Maintainer: %s\n' "$PKG_MAINTAINER"
	printf 'Architecture: all\n'
	printf 'Installed-Size: %s\n' "$INSTALLED_SIZE"
	printf 'SourceDateEpoch: %s\n' "$EPOCH"
	printf 'Description: %s\n' "$DESC_FIRST"
	if [ -n "$DESC_REST" ]; then
		printf '%s\n' "$DESC_REST" | awk '{ print " " $0 }'
	fi
} > "$WORK/control/control"
chmod 0644 "$WORK/control/control"

printf '%s\n' "$CONFFILES" > "$WORK/control/conffiles"
chmod 0644 "$WORK/control/conffiles"

# The custom body comes from the Makefile define (with make's "$$" unescaped).
# Wrappers are the same generic scripts OpenWrt 24.10 generates: they source
# /lib/functions.sh and call default_postinst/default_prerm, which in turn
# sources <pkg>.postinst-pkg / <pkg>.prerm-pkg (just like an SDK-built ipk).
write_body() {
	define_name=$1
	out=$2
	read_make_define "$define_name" | awk '{ gsub(/\$\$/, "$"); print }' > "$out"
	[ -s "$out" ] || die "Makefile 中缺少 define $define_name"
	chmod 0755 "$out"
	sh -n "$out" || die "由 Makefile $define_name 生成的脚本语法检查失败"
}

write_postinst_wrapper() {
	cat > "$1" <<'EOF'
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s "${IPKG_INSTROOT}/lib/functions.sh" ] || exit 0
. "${IPKG_INSTROOT}/lib/functions.sh"
default_postinst "$0" "$@"
EOF
	chmod 0755 "$1"
	sh -n "$1" || die "生成 postinst 包装脚本失败"
}

write_prerm_wrapper() {
	cat > "$1" <<'EOF'
#!/bin/sh
[ -s "${IPKG_INSTROOT}/lib/functions.sh" ] || exit 0
. "${IPKG_INSTROOT}/lib/functions.sh"
default_prerm "$0" "$@"
EOF
	chmod 0755 "$1"
	sh -n "$1" || die "生成 prerm 包装脚本失败"
}

write_postinst_wrapper "$WORK/control/postinst"
write_body "Package/$PKG_NAME/postinst" "$WORK/control/postinst-pkg"
write_prerm_wrapper "$WORK/control/prerm"
write_body "Package/$PKG_NAME/prerm" "$WORK/control/prerm-pkg"

# ---------------------------------------------------------------------------
# control.tar.gz
# ---------------------------------------------------------------------------
( cd "$WORK/control" && find . -print ) | LC_ALL=C sort > "$WORK/control.list"
if [ -n "$TSTAMP" ]; then
	find "$WORK/control" -exec touch -t "$TSTAMP" {} + 2>/dev/null || true
fi
create_tar_gz "$WORK/control" "$WORK/control.list" "$WORK/control.tar.gz" || die "打包 control.tar.gz 失败"

# ---------------------------------------------------------------------------
# Outer .ipk container: OpenWrt 24.10 uses a gzip-compressed tar containing
# ./debian-binary, ./data.tar.gz, ./control.tar.gz (in that order), as built by
# OpenWrt 24.10 scripts/ipkg-build.  The legacy ar-based .ipk is rejected by
# iStoreOS 24.10's opkg ("Malformed package file") and is not produced.
# ---------------------------------------------------------------------------
printf '2.0\n' > "$WORK/debian-binary"
chmod 0644 "$WORK/debian-binary"

mkdir -p "$WORK/outer"
cp "$WORK/debian-binary" "$WORK/data.tar.gz" "$WORK/control.tar.gz" "$WORK/outer/" || die "准备 .ipk 外层文件失败"
printf '%s\n' './debian-binary' './data.tar.gz' './control.tar.gz' > "$WORK/outer.list"
if [ -n "$TSTAMP" ]; then
	find "$WORK/outer" -exec touch -t "$TSTAMP" {} + 2>/dev/null || true
fi

IPK_TMP="$WORK/$PKG_NAME.ipk"
create_tar_gz "$WORK/outer" "$WORK/outer.list" "$IPK_TMP" || die "打包 .ipk 外层 tar.gz 失败"

# ---------------------------------------------------------------------------
# Verify, then publish atomically into the output directory.
# ---------------------------------------------------------------------------
if [ "$VERIFY" = "1" ]; then
	[ -f "$SCRIPT_DIR/verify-ipk.sh" ] || die "缺少 scripts/verify-ipk.sh（可加 --no-verify 跳过验证）"
	info "验证产物 ..."
	sh "$SCRIPT_DIR/verify-ipk.sh" --root "$ROOT_SRC" "$IPK_TMP" || die "产物验证失败，未写入输出目录"
fi

mkdir -p "$OUTPUT_DIR" || die "无法创建输出目录: $OUTPUT_DIR"
OUTPUT_DIR=$(CDPATH= cd -- "$OUTPUT_DIR" && pwd)
FILENAME="${PKG_NAME}_${PKG_VERSION}-${PKG_RELEASE}_all.ipk"
DEST="$OUTPUT_DIR/$FILENAME"

cp "$IPK_TMP" "$DEST.tmp.$$" || die "写入 $DEST 失败"
mv -f "$DEST.tmp.$$" "$DEST" || die "移动产物到 $DEST 失败"

HASH=""
hash_file() {
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$1" | awk '{ print $1 }'
	elif command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{ print $1 }'
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst -sha256 "$1" | awk '{ print $NF }'
	else
		return 1
	fi
}
if HASH=$(hash_file "$DEST" 2>/dev/null) && [ -n "$HASH" ]; then
	printf '%s  %s\n' "$HASH" "$FILENAME" > "$OUTPUT_DIR/$FILENAME.sha256"
else
	HASH=""
fi

BYTES=$(wc -c < "$DEST" | tr -d ' ')
info "构建完成"
printf '  package : %s %s-%s (all)\n' "$PKG_NAME" "$PKG_VERSION" "$PKG_RELEASE"
printf '  output  : %s\n' "$DEST"
printf '  size    : %s bytes\n' "$BYTES"
printf '  files   : %s data files\n' "$FILE_COUNT"
if [ "$VERIFY" = "0" ]; then
	printf '  verify  : skipped (--no-verify)\n'
fi
if [ -n "$HASH" ]; then
	printf '  sha256  : %s\n' "$HASH"
	printf '  checksum: %s.sha256\n' "$DEST"
fi
