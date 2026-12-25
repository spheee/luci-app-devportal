#!/bin/sh
# Validate the rendered ruleset with the REAL `nft -c -f` (check-only; never
# applies anything). Run on iStoreOS / any host with nftables >= 1.0.
# Confirms the preamble (declare + delete + define) and empty-chain script are
# accepted, and that `nft list tables` is unchanged afterwards.
HERE=$(cd "$(dirname "$0")" && pwd)
LIBDIR="${DEVPORTAL_LIB_DIR:-$(cd "$HERE/../.." && pwd)/root/usr/share/devportal}"
WORK="${DEVPORTAL_WORK:?DEVPORTAL_WORK must be set}"
mkdir -p "$WORK"

if ! command -v nft >/dev/null 2>&1; then
	echo "SKIP test_nft_syntax: nft not available"
	exit 0
fi

FAIL=0
PASS=0
pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

for mode in one two zero; do
	lua "$HERE/helpers/render_fixture.lua" "$LIBDIR" "$WORK/$mode.nft" "$mode" >/dev/null || {
		fail "render $mode.nft failed"
		continue
	}
done

before=$(nft list tables 2>&1)
had_devportal=0
case "$before" in
	*"table inet devportal"*) had_devportal=1 ;;
esac
echo "nft version: $(nft --version 2>&1)"
for mode in one two zero; do
	if nft -c -f "$WORK/$mode.nft" 2>"$WORK/$mode.err"; then
		pass
	else
		fail "nft -c -f $mode.nft rejected: $(cat "$WORK/$mode.err")"
	fi
done
after=$(nft list tables 2>&1)
if [ "$before" = "$after" ]; then pass; else fail "nft list tables changed after check-only runs"; fi
if [ "$had_devportal" = 1 ]; then
	# A live devportal table is expected on a configured iStoreOS. The
	# before/after equality check above is the real leak check in that case.
	echo "note: pre-existing devportal table present; skipping empty-ruleset assumption"
	pass
else
	case "$after" in
		*"table inet devportal"*) fail "devportal table leaked into live ruleset" ;;
		*) pass ;;
	esac
fi

echo
echo "test_nft_syntax: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
