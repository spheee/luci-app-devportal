#!/bin/sh
# luci-app-devportal backend test-suite.
#
# Run on the target iStoreOS (or any host with lua5.1, luci.jsonc, nixio,
# nftables and iproute2) from a copy of the repository, ideally under /tmp:
#
#   sh tests/backend/run-tests.sh
#
# Safety: all state/config/leases live under a fresh mktemp directory; `ip`,
# `nft` and `uci` are replaced by PATH mocks for every behavioural test. The
# only real nft invocation is `nft -c -f` (check-only) + `nft list tables`
# (read-only), which never applies rules. Nothing under /etc is modified.

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
LIBDIR="$ROOT/root/usr/share/devportal"

TMPBASE="${TMPDIR:-/tmp}"
TMP=$(mktemp -d "$TMPBASE/devportal-tests.XXXXXX") || { echo "mktemp failed"; exit 1; }
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM

export TMPDIR="$TMP/tmp"
mkdir -p "$TMPDIR" "$TMP/work"
export DEVPORTAL_LIB_DIR="$LIBDIR"
export DEVPORTAL_LOG=0

FAIL=0
TOTAL=0

echo "=============================================================="
echo "== static syntax checks"
echo "=============================================================="
for f in util config state devices rules core apply_cli; do
	if lua -e "assert(loadfile('$LIBDIR/$f.lua'))" 2>"$TMP/syntax.err"; then
		echo "ok lua $f.lua"
	else
		echo "FAIL lua $f.lua: $(cat "$TMP/syntax.err")"
		FAIL=$((FAIL + 1))
	fi
done
for f in "$LIBDIR/apply.sh" "$ROOT/root/etc/init.d/devportal"; do
	if sh -n "$f"; then
		echo "ok sh $f"
	else
		echo "FAIL sh $f"
		FAIL=$((FAIL + 1))
	fi
done

run_case() {
	name="$1"
	shift
	TOTAL=$((TOTAL + 1))
	work="$TMP/work/$name"
	mkdir -p "$work"
	echo
	echo "=============================================================="
	echo "== $name"
	echo "=============================================================="
	DEVPORTAL_WORK="$work" \
	DEVPORTAL_CONFIG="$work/config" \
	DEVPORTAL_STATE="$work/state/state.json" \
	DEVPORTAL_LOCK="$work/devportal.lock" \
	DEVPORTAL_NFT_FILE="$work/state/devportal.nft" \
	DEVPORTAL_APPLY_SH="$LIBDIR/apply.sh" \
	DEVPORTAL_DHCP_LEASES="$work/leases" \
	MOCK_STATE="$work/mock" \
	PATH="$HERE/mocks:$PATH" \
	"$@"
	rc=$?
	if [ "$rc" -ne 0 ]; then
		FAIL=$((FAIL + 1))
		echo "*** $name FAILED (rc=$rc)"
	fi
}

run_case test_util lua "$HERE/test_util.lua"
run_case test_state lua "$HERE/test_state.lua"
run_case test_devices lua "$HERE/test_devices.lua"
run_case test_rules lua "$HERE/test_rules.lua"
run_case test_core lua "$HERE/test_core.lua"
run_case test_cli sh "$HERE/test_cli.sh"
run_case test_apply sh "$HERE/test_apply.sh"

# Real `nft -c -f` check must NOT use the mock nft; run without the mock PATH.
TOTAL=$((TOTAL + 1))
work="$TMP/work/test_nft_syntax"
mkdir -p "$work"
echo
echo "=============================================================="
echo "== test_nft_syntax (real nft -c -f, check-only)"
echo "=============================================================="
DEVPORTAL_WORK="$work" DEVPORTAL_LIB_DIR="$LIBDIR" sh "$HERE/test_nft_syntax.sh"
rc=$?
if [ "$rc" -ne 0 ]; then
	FAIL=$((FAIL + 1))
	echo "*** test_nft_syntax FAILED (rc=$rc)"
fi

echo
echo "=============================================================="
echo "backend tests: $TOTAL suites run, $FAIL failed"
echo "=============================================================="
[ "$FAIL" -eq 0 ]
