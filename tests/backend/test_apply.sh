#!/bin/sh
# Tests for root/usr/share/devportal/apply.sh using mock `nft` / `ip` commands
# from tests/backend/mocks. No real nftables rule or network address is changed.
#
# Run through tests/backend/run-tests.sh (which sets PATH and work dirs), or:
#   DEVPORTAL_LIB_DIR=... DEVPORTAL_WORK=/tmp/x tests/backend/test_apply.sh

HERE=$(cd "$(dirname "$0")" && pwd)
LIBDIR="${DEVPORTAL_LIB_DIR:-$(cd "$HERE/../.." && pwd)/root/usr/share/devportal}"
WORK="${DEVPORTAL_WORK:?DEVPORTAL_WORK must be set}"
MOCK="$WORK/mock"
APPLY="$LIBDIR/apply.sh"
LOCK="$WORK/devportal.lock"

PATH="$HERE/mocks:$PATH"
export PATH
export MOCK_STATE="$MOCK"
export DEVPORTAL_LOG=0
mkdir -p "$MOCK"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

assert_eq() {
	if [ "$1" = "$2" ]; then pass; else fail "$3 (expected [$2], got [$1])"; fi
}
assert_ne() {
	if [ "$1" != "$2" ]; then pass; else fail "$3 (expected different from [$2])"; fi
}
assert_contains() {
	case "$1" in
		*"$2"*) pass ;;
		*) fail "$3 (missing [$2] in [$1])" ;;
	esac
}
assert_not_contains() {
	case "$1" in
		*"$2"*) fail "$3 (unexpected [$2])" ;;
		*) pass ;;
	esac
}

order_line() {
	grep -n -F "$1" "$MOCK/order.log" 2>/dev/null | head -n 1 | cut -d: -f1
}
assert_before() {
	local a b
	a=$(order_line "$1")
	b=$(order_line "$2")
	if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then
		pass
	else
		fail "$3 ($1 at line [$a], $2 at line [$b])"
	fi
}
assert_not_in_order() {
	if grep -F "$1" "$MOCK/order.log" >/dev/null 2>&1; then
		fail "$2 (unexpected [$1] in order log)"
	else
		pass
	fi
}
assert_in_order() {
	if grep -F "$1" "$MOCK/order.log" >/dev/null 2>&1; then
		pass
	else
		fail "$2 (missing [$1] in order log)"
	fi
}

reset_state() {
	rm -f "$MOCK/nft_table" "$MOCK/nft_check_fail" "$MOCK/nft_apply_fail" \
		"$MOCK/order.log" "$MOCK/ip.log" "$MOCK/nft.log" "$MOCK/uci.log"
	printf 'eth0 10.10.10.252/24 eth0\nbr-lan 192.168.1.252/24 br-lan\n' > "$MOCK/addresses"
	: > "$MOCK/neighbors"
}

run_apply() {
	sh "$APPLY" --uplink eth0 --lan br-lan \
		--pool-start 10.10.10.128 --pool-end 10.10.10.251 --lock "$LOCK" \
		apply "$@"
}

addr_has() {
	grep -F "$1" "$MOCK/addresses" >/dev/null 2>&1
}

N1="$WORK/one.nft"
N2="$WORK/two.nft"
lua "$HERE/helpers/render_fixture.lua" "$LIBDIR" "$N1" one >/dev/null || { echo "render one.nft failed"; exit 1; }
lua "$HERE/helpers/render_fixture.lua" "$LIBDIR" "$N2" two >/dev/null || { echo "render two.nft failed"; exit 1; }

echo "== apply.sh: fresh enable: check -> rules -> /32 =="
reset_state
out=$(run_apply "$N1" 10.10.10.128 2>&1)
rc=$?
assert_eq "$rc" "0" "fresh enable rc ($out)"
if cmp -s "$N1" "$MOCK/nft_table"; then pass; else fail "nft table content equals rendered rules"; fi
if addr_has "eth0 10.10.10.128/32 eth0:devportal"; then pass; else fail "alias /32 added with eth0:devportal label"; fi
assert_before "nft -c -f " "nft -f " "nft check before nft apply"
assert_before "nft -f " "ip addr add 10.10.10.128/32" "rules applied before /32 added"
assert_in_order "ip addr add 10.10.10.128/32 dev eth0 label eth0:devportal" "label argument passed to ip addr add"
assert_not_contains "$(cat "$MOCK/order.log")" "fw4" "fw4 never referenced"

echo "== apply.sh: disable last mapping: /32 removed before table delete =="
: > "$MOCK/order.log"
out=$(run_apply - 2>&1)
rc=$?
assert_eq "$rc" "0" "disable-to-zero rc ($out)"
if [ ! -f "$MOCK/nft_table" ]; then pass; else fail "table deleted when no enabled aliases"; fi
if addr_has "eth0 10.10.10.128/32"; then fail "/32 removed on disable"; else pass; fi
assert_before "ip addr del 10.10.10.128/32" "nft delete table inet devportal" "/32 deleted before table"
assert_not_in_order "nft -f " "no nft -f when disabling to zero"

echo "== apply.sh: disable one of two: /32 removed before rules replaced =="
reset_state
printf 'eth0 10.10.10.128/32 eth0:devportal\neth0 10.10.10.130/32 eth0:devportal\n' >> "$MOCK/addresses"
cp "$N2" "$MOCK/nft_table"
out=$(run_apply "$N2" 10.10.10.130 2>&1)
rc=$?
assert_eq "$rc" "0" "partial disable rc ($out)"
if addr_has "eth0 10.10.10.128/32"; then fail ".128 removed"; else pass; fi
if addr_has "eth0 10.10.10.130/32 eth0:devportal"; then pass; else fail ".130 kept"; fi
if cmp -s "$N2" "$MOCK/nft_table"; then pass; else fail "table replaced with N2"; fi
assert_before "nft -c -f " "ip addr del 10.10.10.128/32" "check runs before removals"
assert_before "ip addr del 10.10.10.128/32" "nft -f " "disabled /32 removed before rules replaced"
assert_not_in_order "ip addr add" "no /32 added for already-present alias"

echo "== apply.sh: fresh enable of two aliases =="
reset_state
out=$(run_apply "$N2" 10.10.10.130 10.10.10.128 2>&1)
rc=$?
assert_eq "$rc" "0" "two-alias enable rc ($out)"
if cmp -s "$N2" "$MOCK/nft_table"; then pass; else fail "N2 table applied"; fi
if addr_has "eth0 10.10.10.128/32 eth0:devportal" && addr_has "eth0 10.10.10.130/32 eth0:devportal"; then pass; else fail "both /32 added"; fi
assert_before "nft -f " "ip addr add 10.10.10.128/32" "N2 rules before .128 add"
assert_before "nft -f " "ip addr add 10.10.10.130/32" "N2 rules before .130 add"

echo "== apply.sh: stale pool /32 cleaned, existing desired /32 kept =="
reset_state
printf 'eth0 10.10.10.128/32 eth0:devportal\neth0 10.10.10.150/32 eth0:devportal\n' >> "$MOCK/addresses"
cp "$N1" "$MOCK/nft_table"
out=$(run_apply "$N1" 10.10.10.128 2>&1)
rc=$?
assert_eq "$rc" "0" "stale cleanup rc ($out)"
if addr_has "eth0 10.10.10.150/32"; then fail "stale .150 removed"; else pass; fi
if addr_has "eth0 10.10.10.128/32 eth0:devportal"; then pass; else fail "desired .128 kept"; fi
assert_before "ip addr del 10.10.10.150/32" "nft -f " "stale /32 removed before table apply"
assert_not_in_order "ip addr add" "existing desired alias not re-added"

echo "== apply.sh: stop removes all pool /32 on uplink and deletes table =="
reset_state
printf 'eth0 10.10.10.128/32 eth0:devportal\neth0 10.10.10.150/32 eth0:devportal\neth0 10.10.10.127/32 eth0:devportal\nbr-lan 10.10.10.160/32 eth0:devportal\n' >> "$MOCK/addresses"
cp "$N2" "$MOCK/nft_table"
out=$(sh "$APPLY" --uplink eth0 --lan br-lan --pool-start 10.10.10.128 --pool-end 10.10.10.251 --lock "$LOCK" stop 2>&1)
rc=$?
assert_eq "$rc" "0" "stop rc ($out)"
if addr_has "eth0 10.10.10.128/32" || addr_has "eth0 10.10.10.150/32"; then fail "pool /32 removed on stop"; else pass; fi
if addr_has "eth0 10.10.10.127/32"; then pass; else fail "non-pool .127 untouched"; fi
if addr_has "eth0 10.10.10.252/24"; then pass; else fail "eth0 management /24 untouched"; fi
if addr_has "br-lan 10.10.10.160/32 eth0:devportal"; then pass; else fail "aliases on other interfaces untouched"; fi
if [ ! -f "$MOCK/nft_table" ]; then pass; else fail "table deleted on stop"; fi
assert_before "ip addr del 10.10.10.128/32" "nft delete table inet devportal" "stop deletes /32 before table"
assert_not_in_order "nft -f " "stop never applies new rules"

echo "== apply.sh: nft -c failure changes nothing =="
reset_state
printf 'eth0 10.10.10.128/32 eth0:devportal\n' >> "$MOCK/addresses"
cp "$N1" "$MOCK/nft_table"
touch "$MOCK/nft_check_fail"
out=$(run_apply "$N2" 10.10.10.130 2>&1)
rc=$?
assert_ne "$rc" "0" "check failure nonzero rc"
assert_contains "$out" "syntax check failed" "check failure message"
if addr_has "eth0 10.10.10.128/32 eth0:devportal"; then pass; else fail "check failure leaves old /32"; fi
if cmp -s "$N1" "$MOCK/nft_table"; then pass; else fail "check failure leaves old table"; fi
assert_in_order "nft -c -f " "nft check attempted"
assert_not_in_order "nft -f " "no nft apply after check failure"
assert_not_in_order "ip addr del" "no /32 removal after check failure"
assert_not_in_order "ip addr add" "no /32 add after check failure"

echo "== apply.sh: nft -f failure after removal (rollback is core.lua's job) =="
reset_state
printf 'eth0 10.10.10.128/32 eth0:devportal\neth0 10.10.10.130/32 eth0:devportal\n' >> "$MOCK/addresses"
cp "$N2" "$MOCK/nft_table"
touch "$MOCK/nft_apply_fail"
out=$(run_apply "$N2" 10.10.10.130 2>&1)
rc=$?
assert_ne "$rc" "0" "apply failure nonzero rc"
assert_contains "$out" "nft apply failed" "apply failure message"
if addr_has "eth0 10.10.10.128/32"; then fail "disabled /32 removed before failed nft apply"; else pass; fi
if addr_has "eth0 10.10.10.130/32 eth0:devportal"; then pass; else fail "kept .130 untouched"; fi
if cmp -s "$N2" "$MOCK/nft_table"; then pass; else fail "old table unchanged by failed apply"; fi
assert_before "ip addr del 10.10.10.128/32" "nft -f " "removal precedes the failed apply (rollback trigger)"

echo "== apply.sh: input validation / command-injection safety =="
reset_state
bad="10.10.10.128;touch $WORK/pwned"
out=$(run_apply "$N1" "$bad" 2>&1)
rc=$?
assert_ne "$rc" "0" "injection alias rejected"
if [ -e "$WORK/pwned" ]; then fail "shell injection executed"; else pass; fi
if [ -f "$MOCK/order.log" ]; then fail "no nft/ip invoked for invalid alias"; else pass; fi

out=$(run_apply "$N1" 10.10.10.252 2>&1)
rc=$?
assert_ne "$rc" "0" "fixed .252 alias rejected"

out=$(run_apply "$N1" 10.10.10.127 2>&1)
rc=$?
assert_ne "$rc" "0" "below-pool .127 alias rejected"

out=$(run_apply "$N1" 10.10.10.128 10.10.10.128 2>&1)
rc=$?
assert_ne "$rc" "0" "duplicate aliases rejected"
assert_contains "$out" "duplicate alias" "duplicate alias message"

out=$(run_apply "$WORK/missing.nft" 10.10.10.128 2>&1)
rc=$?
assert_ne "$rc" "0" "missing nft file rejected"

printf 'table inet fw4 {\n}\n' > "$WORK/wrong-table.nft"
out=$(run_apply "$WORK/wrong-table.nft" 10.10.10.128 2>&1)
rc=$?
assert_ne "$rc" "0" "nft file without devportal table rejected"
assert_contains "$out" "does not declare table inet devportal" "wrong-table message"
if [ -f "$MOCK/order.log" ]; then fail "no nft/ip invoked for wrong-table file"; else pass; fi

out=$(sh "$APPLY" --uplink eth0 --lan br-lan --pool-start 10.10.10.127 --pool-end 10.10.10.251 --lock "$LOCK" apply "$N1" 10.10.10.128 2>&1)
rc=$?
assert_ne "$rc" "0" "out-of-bounds pool rejected at apply.sh layer"

if [ -f "$MOCK/nft_table" ]; then fail "no table after validation failures"; else pass; fi
if addr_has "10.10.10.128/32"; then fail "no alias after validation failures"; else pass; fi

echo "== apply.sh: check command =="
reset_state
out=$(sh "$APPLY" --lock "$LOCK" check "$N1" 2>&1)
assert_eq "$?" "0" "check valid nft file ($out)"
cp "$N1" "$WORK/syntax-bad.nft"
printf '\n# MOCK_NFT_SYNTAX_ERROR\n' >> "$WORK/syntax-bad.nft"
out=$(sh "$APPLY" --lock "$LOCK" check "$WORK/syntax-bad.nft" 2>&1)
assert_ne "$?" "0" "check invalid nft file"
out=$(sh "$APPLY" --lock "$LOCK" check "$WORK/wrong-table.nft" 2>&1)
assert_ne "$?" "0" "check rejects non-devportal table"

echo "== apply.sh: concurrent invocation is serialized by flock =="
reset_state
if command -v flock >/dev/null 2>&1; then
	ready="$WORK/lock.ready"
	rm -f "$ready"
	sh -c "exec 9>>'$LOCK'; flock -x 9; touch '$ready'; sleep 2" &
	holder=$!
	i=0
	while [ ! -f "$ready" ] && [ "$i" -lt 6 ]; do
		i=$((i + 1))
		sleep 1
	done
	if [ -f "$ready" ]; then pass; else fail "external flock holder became ready"; fi
	t0=$(date +%s)
	out=$(run_apply "$N1" 10.10.10.128 2>&1)
	rc=$?
	t1=$(date +%s)
	wait "$holder" 2>/dev/null
	assert_eq "$rc" "0" "apply succeeds after waiting for lock ($out)"
	if [ $((t1 - t0)) -ge 1 ]; then pass; else fail "apply waited for external flock holder (elapsed $((t1 - t0))s)"; fi
else
	echo "SKIP: flock not available"
fi

echo
echo "test_apply: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
