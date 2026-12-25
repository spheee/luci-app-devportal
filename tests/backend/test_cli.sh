#!/bin/sh
# End-to-end CLI tests for apply_cli.lua (the entry point /etc/init.d/devportal
# invokes) using mock ip/nft/uci and isolated /tmp state. Never touches live
# network configuration.
HERE=$(cd "$(dirname "$0")" && pwd)
LIBDIR="${DEVPORTAL_LIB_DIR:-$(cd "$HERE/../.." && pwd)/root/usr/share/devportal}"
WORK="${DEVPORTAL_WORK:?DEVPORTAL_WORK must be set}"
MOCK="$WORK/mock"
CLI="$LIBDIR/apply_cli.lua"
PATH="$HERE/mocks:$PATH"
export PATH
export MOCK_STATE="$MOCK"
export DEVPORTAL_LOG=0

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
assert_eq() {
	if [ "$1" = "$2" ]; then pass; else fail "$3 (expected [$2], got [$1])"; fi
}
assert_ne() {
	if [ "$1" != "$2" ]; then pass; else fail "$3 (expected nonzero/different from [$2])"; fi
}
assert_contains() {
	case "$1" in
		*"$2"*) pass ;;
		*) fail "$3 (missing [$2] in [$1])" ;;
	esac
}

echo "== setup isolated mock state =="
rm -rf "$WORK"
mkdir -p "$MOCK" "$WORK/state"
cp "$HERE/fixtures/addresses.txt" "$MOCK/addresses"
cp "$HERE/fixtures/neighbors.txt" "$MOCK/neighbors"
cp "$HERE/fixtures/uci_dhcp.txt" "$MOCK/uci_dhcp"
cp "$HERE/fixtures/dhcp.leases" "${DEVPORTAL_DHCP_LEASES:?}"
cp "$HERE/../../root/etc/config/devportal" "${DEVPORTAL_CONFIG:?}"
rm -f "${DEVPORTAL_STATE:?}" "${DEVPORTAL_NFT_FILE:?}"

run_cli() {
	lua "$CLI" "$@"
}

echo "== snapshot (read-only, no state file created) =="
out=$(run_cli snapshot 2>&1)
rc=$?
assert_eq "$rc" "0" "snapshot rc ($out)"
assert_contains "$out" '"ok":true' "snapshot ok"
assert_contains "$out" '"total":124' "snapshot pool total"
assert_contains "$out" '"next_free":"10.10.10.128"' "snapshot next_free"
assert_contains "$out" '"name":"iStoreOS 管理口"' "snapshot system label"
if [ -f "${DEVPORTAL_STATE:?}" ]; then fail "snapshot created state file"; else pass; fi

echo "== toggle on -> state + nft + /32 =="
out=$(run_cli toggle 192.168.1.161 1 2>&1)
rc=$?
assert_eq "$rc" "0" "toggle on rc ($out)"
assert_contains "$out" '"alias":"10.10.10.128"' "toggle on alias"
assert_contains "$out" '"bound":true' "toggle on bound"
assert_contains "$out" '已绑定' "toggle on message"
assert_contains "$out" '"snapshot":{' "toggle JSON has non-null snapshot object"
# json-c turns a table referenced twice into null on the second occurrence:
# result and result.snapshot must be independently JSON-serialisable.
if printf '%s' "$out" | lua -e '
	local j = require "luci.jsonc"
	local d = j.parse(io.read("*a"))
	if type(d) ~= "table" then os.exit(1) end
	if type(d.devices) ~= "table" or #d.devices == 0 then os.exit(1) end
	if type(d.pool) ~= "table" or d.pool.start ~= "10.10.10.128" then os.exit(1) end
	if type(d.snapshot) ~= "table" then os.exit(1) end
	if type(d.snapshot.devices) ~= "table" or #d.snapshot.devices == 0 then os.exit(1) end
	if type(d.snapshot.pool) ~= "table" or d.snapshot.pool.start ~= "10.10.10.128" then os.exit(1) end
	os.exit(0)
'; then pass; else fail "toggle JSON has no nulled duplicate references in snapshot"; fi
if [ -f "${DEVPORTAL_STATE:?}" ]; then pass; else fail "toggle on created state file"; fi
if grep -F 'eth0 10.10.10.128/32 eth0:devportal' "$MOCK/addresses" >/dev/null 2>&1; then pass; else fail "toggle on added /32"; fi
if grep -F 'dnat ip to 192.168.1.161' "$MOCK/nft_table" >/dev/null 2>&1; then pass; else fail "toggle on applied nft"; fi

echo "== toggle off retains alias, removes /32 and table =="
out=$(run_cli toggle 192.168.1.161 0 2>&1)
rc=$?
assert_eq "$rc" "0" "toggle off rc ($out)"
assert_contains "$out" '"alias":"10.10.10.128"' "toggle off retains alias"
assert_contains "$out" '"bound":false' "toggle off bound false"
assert_contains "$out" '已解除绑定' "toggle off message"
if [ -f "$MOCK/nft_table" ]; then fail "toggle off removed nft table"; else pass; fi
if grep -F '10.10.10.128/32' "$MOCK/addresses" >/dev/null 2>&1; then fail "toggle off removed /32"; else pass; fi

echo "== invalid target rejected, state unchanged =="
pre=$(cat "${DEVPORTAL_STATE:?}")
if out=$(run_cli toggle 10.10.10.128 1 2>&1); then fail "invalid target should fail"; else pass; fi
assert_contains "$out" '192.168.1.1–254' "invalid target message"
post=$(cat "${DEVPORTAL_STATE:?}")
assert_eq "$post" "$pre" "invalid target leaves state unchanged"

echo "== boot path: toggle on -> stop -> apply-current restores =="
out=$(run_cli toggle 192.168.1.161 1 2>&1)
assert_eq "$?" "0" "re-enable for boot test ($out)"
out=$(run_cli stop 2>&1)
rc=$?
assert_eq "$rc" "0" "stop rc ($out)"
if [ -f "$MOCK/nft_table" ]; then fail "stop removed table"; else pass; fi
if grep -F '10.10.10.128/32' "$MOCK/addresses" >/dev/null 2>&1; then fail "stop removed /32"; else pass; fi
assert_contains "$(cat "${DEVPORTAL_STATE:?}")" '"enabled":true' "stop keeps state enabled"
out=$(run_cli apply-current 2>&1)
rc=$?
assert_eq "$rc" "0" "apply-current rc ($out)"
if grep -F 'dnat ip to 192.168.1.161' "$MOCK/nft_table" >/dev/null 2>&1; then pass; else fail "apply-current rebuilt rules"; fi
if grep -F 'eth0 10.10.10.128/32 eth0:devportal' "$MOCK/addresses" >/dev/null 2>&1; then pass; else fail "apply-current rebuilt /32"; fi
out=$(run_cli stop 2>&1)
assert_eq "$?" "0" "second stop idempotent ($out)"

echo "== corrupt state: apply-current / snapshot / toggle fail readably, table preserved =="
run_cli toggle 192.168.1.161 1 >/dev/null 2>&1
cp "$MOCK/nft_table" "$WORK/table.before"
cp "$MOCK/addresses" "$WORK/addr.before"
printf '{"version":1,"devices":{' > "${DEVPORTAL_STATE:?}"
if out=$(run_cli apply-current 2>&1); then fail "apply-current should fail on corrupt state"; else pass; fi
assert_contains "$out" '状态文件损坏' "apply-current corrupt message"
if cmp -s "$WORK/table.before" "$MOCK/nft_table"; then pass; else fail "apply-current corrupt preserves table"; fi
if cmp -s "$WORK/addr.before" "$MOCK/addresses"; then pass; else fail "apply-current corrupt preserves addresses"; fi
if out=$(run_cli snapshot 2>&1); then fail "snapshot should fail on corrupt state"; else pass; fi
assert_contains "$out" '状态文件损坏' "snapshot corrupt message"
if out=$(run_cli toggle 192.168.1.173 1 2>&1); then fail "toggle should fail on corrupt state"; else pass; fi
assert_contains "$out" '状态文件损坏' "toggle corrupt message"

echo "== usage / no args =="
if out=$(run_cli 2>&1); then fail "no args should be usage error"; else pass; fi
assert_contains "$out" 'usage:' "usage printed"
if out=$(run_cli toggle 192.168.1.161 nope 2>&1); then fail "bad enabled should fail"; else pass; fi
assert_contains "$out" 'enabled' "bad enabled message"

echo
echo "test_cli: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
