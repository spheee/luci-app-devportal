# Backend tests (luci-app-devportal)

Tests for `root/usr/share/devportal/` (Lua + `apply.sh`) and
`root/etc/init.d/devportal`. They are written for the target environment:
Lua 5.1, `luci.jsonc`, `nixio`, busybox `sh`/`flock`, nftables and iproute2.

Fixtures use locally administered MAC addresses. Keep repeated addresses consistent across DHCP leases, client IDs, neighbors, static hosts and assertions. Do not commit raw device exports.

## Run on the target (recommended, isolated `/tmp` copy)

```sh
# copy the repo (or just root/ + tests/) to a temp dir on iStoreOS, then:
sh tests/backend/run-tests.sh
```

On the home iStoreOS box (add the same `-J <jump>` option to every `ssh`
command if the router is reached through a jump host):

```sh
ssh root@10.10.10.252 \
  'rm -rf /tmp/devportal-tests && mkdir -p /tmp/devportal-tests'
tar -czf - root tests | ssh root@10.10.10.252 \
  'tar -xzf - -C /tmp/devportal-tests'
ssh root@10.10.10.252 \
  'cd /tmp/devportal-tests && sh tests/backend/run-tests.sh'
```

`run-tests.sh` creates a fresh `mktemp -d` work tree and removes it on exit.
All state/config/lease files are under that work tree; `DEVPORTAL_*` env
variables point the production modules at them.

## Safety / mocks

* `mocks/ip`, `mocks/nft`, `mocks/uci` are prepended to `PATH` for every
  behavioural test, so the real network configuration is never touched.
  * `ip` simulates `-4 -o addr show`, `-4 neigh show`, `addr add/del` against
    a text file.
  * `nft` simulates `-c -f`, `-f`, `list table inet devportal` and
    `delete table inet devportal` against a text file; it can be told to fail
    via `nft_check_fail*` / `nft_apply_fail*` marker files to exercise rollback.
  * `uci` returns fixture `show dhcp` output.
* `test_nft_syntax.sh` is the only test that uses the real `nft`; it runs
  `nft -c -f` (check-only, no rules are applied) on the rendered scripts and
  compares `nft list tables` before/after. It requires `nft` >= 1.0 (verified
  with nftables 1.1.1 on iStoreOS 24.10).
* Nothing under `/etc`, `/var/lock` or live nft/ip state is written. State
  files/locks/nft backups live in the temp work dir.

## What is covered

| file | focus |
| --- | --- |
| `test_util.lua` | IPv4 validation/conversion, ranges, bool parsing, ISO-8601, UCI unquote/parse, shell capture |
| `test_state.lua` | missing state, schema, 0700/0600 permissions, atomic save (no temp leftovers), `devices:{}` object, alias retention, corrupt-file errors, duplicate/self/fixed-alias validation, re-entrant + cross-process lock timeout |
| `test_devices.lua` | lease/static/neighbour/address parsers, merge precedence, ghost exclusion (FAILED/INCOMPLETE with/without lease), STALE/online semantics, 192.168.1.252 self row non-bindable, state-only manual bindings, sorting |
| `test_rules.lua` | pool 128–251 and fixed .252–.254 protection, alias/target validation, allocation skips state aliases (incl. disabled) and host addresses, pool exhaustion, nft rendering (enabled only, SNAT target set, zero-enabled empty chains, no fw4) |
| `test_core.lua` | snapshot shape (devices/system/pool/config/counts), toggle bind/disable/re-enable/rebind/requested alias, invalid params, pool exhaustion, apply-failure rollback (nft check / nft apply, enable / disable / persistent failure), corrupt state, global disabled cleanup, apply-current rebuild + stale /32 cleanup, stop fallback, topology errors |
| `test_cli.sh` | `apply_cli.lua snapshot/toggle/stop/apply-current`, corrupt state behaviour, usage errors — the same entry points `/etc/init.d/devportal` uses |
| `test_apply.sh` | `apply.sh` ordering via mock logs: check → /32 del → rules → /32 add, stale cleanup, stop scope (only uplink pool /32 + devportal table), nft check/apply failure, argv injection rejection, flock serialization |
| `test_nft_syntax.sh` | real `nft -c -f` accepts rendered one/two/zero-device scripts (atomic preamble + empty chains) |

## Notes

* `apply.sh` is invoked with explicit `--uplink/--lan/--pool-start/--pool-end`
  by `rules.lua`; direct CLI use defaults to `eth0 / br-lan / 10.10.10.128–251`.
* `DEVPORTAL_*` overrides (`CONFIG`, `STATE`, `LOCK`, `NFT_FILE`, `APPLY_SH`,
  `DHCP_LEASES`) exist for tests; production code uses the documented `/etc`,
  `/var/lock` and `/usr/share/devportal` paths.
* `core.toggle()` returns top-level snapshot fields plus `result.snapshot`.
  The nested copy is deep-copied because `luci.jsonc`/json-c serialises the
  second reference to a shared Lua table as `null`; both views can therefore
  be passed to `luci.jsonc.stringify()` independently.
