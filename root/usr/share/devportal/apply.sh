#!/bin/sh
# luci-app-devportal: minimal privileged helper.
#
# Only this script runs `nft` / `ip addr`; it never touches fw4 or routes and
# only operates on:
#   * the plugin-owned nftables table `table inet devportal`
#   * /32 alias addresses inside the configured pool on the uplink interface
#
# Usage:
#   apply.sh [--uplink IF] [--lan IF] [--pool-start IP] [--pool-end IP]
#            [--lock FILE] apply <nftfile|-> [enabled-alias ...]
#   apply.sh [options] stop
#   apply.sh [options] check <nftfile>
#
# `apply` reconciles the live table and /32 addresses to the desired enabled
# alias set:
#   1. validate the nft file with `nft -c -f` (no change on syntax error)
#   2. remove stale / disabled /32 addresses first
#   3. atomically replace the devportal table (or delete it when no alias)
#   4. add newly enabled /32 addresses (with label <uplink>:devportal)
# That ordering gives "enable: rules first, then /32" and
# "disable: /32 first, then remove rules".
#
# All aliases and pool values are validated here as well (defence in depth);
# values are only ever passed as quoted argv words to nft/ip.

set -u
umask 077

UPLINK="${DEVPORTAL_UPLINK:-eth0}"
LAN="${DEVPORTAL_LAN:-br-lan}"
POOL_START="${DEVPORTAL_POOL_START:-10.10.10.128}"
POOL_END="${DEVPORTAL_POOL_END:-10.10.10.251}"
LOCKFILE="${DEVPORTAL_LOCK:-/var/lock/devportal.lock}"

usage() {
	cat >&2 <<'EOF'
usage: apply.sh [--uplink IF] [--lan IF] [--pool-start IP] [--pool-end IP]
                [--lock FILE] {apply <nftfile|-> [alias ...]|stop|check <nftfile>}
EOF
}

die() {
	echo "devportal: $*" >&2
	exit 1
}

valid_ipv4() {
	case "${1:-}" in
		''|*[!0-9.]*|.*|*.|*..*) return 1 ;;
	esac
	local IFS=.
	set -- $1
	[ $# -eq 4 ] || return 1
	local o
	for o in "$@"; do
		case "$o" in
			''|0?*) return 1 ;;
		esac
		[ "${#o}" -le 3 ] || return 1
		[ "$o" -le 255 ] 2>/dev/null || return 1
	done
	return 0
}

ip_to_int() {
	local IFS=.
	set -- $1
	echo $(( $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 ))
}

valid_alias() {
	valid_ipv4 "${1:-}" || return 1
	local n
	n=$(ip_to_int "$1")
	[ "$n" -ge "$START_NUM" ] && [ "$n" -le "$END_NUM" ]
}

list_pool_aliases() {
	ip -4 -o addr show dev "$UPLINK" 2>/dev/null | awk -v lo="$START_LAST" -v hi="$END_LAST" '
		$3 == "inet" {
			split($4, a, "/")
			if (a[2] == 32 && a[1] ~ /^10\.10\.10\.[0-9]+$/) {
				split(a[1], b, ".")
				n = b[4] + 0
				if (n >= lo && n <= hi) print a[1]
			}
		}'
}

# Print lines of $1 that are not present in $2.
# (FILENAME/ARGV is used instead of NR==FNR so an empty first file still works;
# busybox awk has no ARGIND.)
file_diff() {
	awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } !($0 in seen) { print }' "$2" "$1"
}

acquire_lock() {
	[ "${DEVPORTAL_NO_LOCK:-0}" = "1" ] && return 0
	command -v flock >/dev/null 2>&1 || return 0
	local dir
	dir=${LOCKFILE%/*}
	[ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || true
	if ! exec 9>>"$LOCKFILE"; then
		echo "devportal: cannot open lock file $LOCKFILE" >&2
		return 1
	fi
	if ! flock -x 9; then
		echo "devportal: cannot acquire lock $LOCKFILE" >&2
		return 1
	fi
	return 0
}

cmd_apply() {
	local nftfile="${1:-}"
	[ $# -gt 0 ] && shift
	local alias_label="$UPLINK:devportal"
	[ "${#alias_label}" -le 15 ] || alias_label="devportal"
	local desired="$TMP/desired" current="$TMP/current"
	local removals="$TMP/removals" additions="$TMP/additions"
	: > "$desired"

	local a
	for a in "$@"; do
		if ! valid_alias "$a"; then
			echo "devportal: invalid alias argument: $a" >&2
			return 2
		fi
		printf '%s\n' "$a" >> "$desired"
	done

	local dup
	dup=$(sort "$desired" | uniq -d | head -n 1)
	if [ -n "$dup" ]; then
		echo "devportal: duplicate alias argument: $dup" >&2
		return 2
	fi
	# busybox sort has no -o option; sort through a temp file.
	sort "$desired" > "$desired.sorted"
	mv "$desired.sorted" "$desired"
	local count
	count=$(wc -l < "$desired" | tr -d ' ')

	# Validate the ruleset BEFORE changing anything (nft -c never applies).
	if [ "$count" -gt 0 ]; then
		if [ "$nftfile" = "-" ] || [ -z "$nftfile" ]; then
			echo "devportal: apply with aliases requires an nft file" >&2
			return 2
		fi
		[ -f "$nftfile" ] || { echo "devportal: nft file not found: $nftfile" >&2; return 2; }
		if ! grep -q '^table inet devportal' "$nftfile"; then
			echo "devportal: nft file does not declare table inet devportal" >&2
			return 2
		fi
		if ! nft -c -f "$nftfile"; then
			echo "devportal: nft syntax check failed, nothing changed" >&2
			return 1
		fi
	fi

	list_pool_aliases | sort > "$current"
	file_diff "$current" "$desired" > "$removals"
	file_diff "$desired" "$current" > "$additions"

	# 1. Disable / stale addresses are removed before the rules change.
	while IFS= read -r a; do
		[ -n "$a" ] || continue
		if ! ip addr del "$a/32" dev "$UPLINK"; then
			echo "devportal: failed to delete $a/32 on $UPLINK" >&2
			return 1
		fi
	done < "$removals"

	# 2. Replace (or remove) the plugin-owned table.
	if [ "$count" -eq 0 ]; then
		if nft list table inet devportal >/dev/null 2>&1; then
			if ! nft delete table inet devportal; then
				echo "devportal: failed to delete table inet devportal" >&2
				return 1
			fi
		fi
	else
		if ! nft -f "$nftfile"; then
			echo "devportal: nft apply failed" >&2
			return 1
		fi
	fi

	# 3. Newly enabled addresses are added only after rules are live.
	while IFS= read -r a; do
		[ -n "$a" ] || continue
		if ! ip addr add "$a/32" dev "$UPLINK" label "$alias_label"; then
			echo "devportal: failed to add $a/32 on $UPLINK" >&2
			return 1
		fi
	done < "$additions"

	return 0
}

cmd_stop() {
	local current="$TMP/current"
	list_pool_aliases | sort > "$current"
	local failed=0 a
	while IFS= read -r a; do
		[ -n "$a" ] || continue
		if ! ip addr del "$a/32" dev "$UPLINK"; then
			echo "devportal: failed to delete $a/32 on $UPLINK" >&2
			failed=1
		fi
	done < "$current"
	if nft list table inet devportal >/dev/null 2>&1; then
		if ! nft delete table inet devportal; then
			echo "devportal: failed to delete table inet devportal" >&2
			failed=1
		fi
	fi
	return "$failed"
}

cmd_check() {
	local nftfile="${1:-}"
	[ -n "$nftfile" ] || { echo "devportal: check requires an nft file" >&2; return 2; }
	[ -f "$nftfile" ] || { echo "devportal: nft file not found: $nftfile" >&2; return 2; }
	grep -q '^table inet devportal' "$nftfile" || {
		echo "devportal: nft file does not declare table inet devportal" >&2
		return 2
	}
	nft -c -f "$nftfile"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
	case "$1" in
		--uplink) [ $# -ge 2 ] || { usage; exit 2; }; UPLINK="$2"; shift 2 ;;
		--lan) [ $# -ge 2 ] || { usage; exit 2; }; LAN="$2"; shift 2 ;;
		--pool-start) [ $# -ge 2 ] || { usage; exit 2; }; POOL_START="$2"; shift 2 ;;
		--pool-end) [ $# -ge 2 ] || { usage; exit 2; }; POOL_END="$2"; shift 2 ;;
		--lock) [ $# -ge 2 ] || { usage; exit 2; }; LOCKFILE="$2"; shift 2 ;;
		--) shift; break ;;
		-h|--help) usage; exit 0 ;;
		-*) echo "devportal: unknown option: $1" >&2; usage; exit 2 ;;
		*) break ;;
	esac
done

COMMAND="${1:-}"
[ $# -gt 0 ] && shift

case "$COMMAND" in
	apply|stop|check) ;;
	*) usage; exit 2 ;;
esac

# Validate pool/interface arguments before doing anything.
valid_ipv4 "$POOL_START" || die "invalid pool start: $POOL_START"
valid_ipv4 "$POOL_END" || die "invalid pool end: $POOL_END"
case "$POOL_START" in 10.10.10.*) ;; *) die "pool start must be in 10.10.10.0/24" ;; esac
case "$POOL_END" in 10.10.10.*) ;; *) die "pool end must be in 10.10.10.0/24" ;; esac
START_LAST="${POOL_START##*.}"
END_LAST="${POOL_END##*.}"
[ "$START_LAST" -ge 128 ] && [ "$END_LAST" -le 251 ] && [ "$START_LAST" -le "$END_LAST" ] \
	|| die "pool must stay within 10.10.10.128-251 (fixed .252-.254 are not allocatable)"
START_NUM=$(ip_to_int "$POOL_START")
END_NUM=$(ip_to_int "$POOL_END")

case "$UPLINK" in ''|*[!A-Za-z0-9_.:-]*) die "invalid uplink interface: $UPLINK" ;; esac
case "$LAN" in ''|*[!A-Za-z0-9_.:-]*) die "invalid lan interface: $LAN" ;; esac
[ "${#UPLINK}" -le 15 ] || die "uplink interface name too long: $UPLINK"
[ "${#LAN}" -le 15 ] || die "lan interface name too long: $LAN"

acquire_lock || exit 1

TMP=$(mktemp -d "${TMPDIR:-/tmp}/devportal-apply.XXXXXX") || die "cannot create temporary directory"
trap 'rm -rf "$TMP"' EXIT INT TERM

case "$COMMAND" in
	apply) cmd_apply "$@" ;;
	stop) cmd_stop ;;
	check) cmd_check "$@" ;;
esac
