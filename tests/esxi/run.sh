#!/usr/bin/env bash
# Tests for scripts/vmware/collect-esxi-nic-diagnostics.sh.
# Runs the collector with POSIX sh (dash on Ubuntu) against mock esxcli/vmware/esxcfg-vswitch
# commands and synthetic logs. No network access and no real ESXi host are needed.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/../../scripts/vmware/collect-esxi-nic-diagnostics.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

pass=0
fail=0
check() {
  local name=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
    printf 'ok   - %s\n' "$name"
  else
    fail=$((fail + 1))
    printf 'FAIL - %s\n' "$name"
  fi
}

export PATH="$here/mocks:$PATH"
export MOCK_STATE_DIR="$work/state"
mkdir -p "$MOCK_STATE_DIR" "$work/out" "$work/logs"

# Synthetic logs, including a rotated gzip file.
printf '2026-11-27T10:00:00Z hostd: Error stats for pnic vmnic1 rx dropped\n' >"$work/logs/hostd.log"
printf '2026-11-27T10:00:01Z vmkernel: vmnic1: link down\n2026-11-27T10:00:02Z vmkernel: vmnic0: unrelated info\n' >"$work/logs/vmkernel.log"
printf '2026-11-26T09:00:00Z vmkernel: vmnic1: watchdog timeout\n' | gzip >"$work/logs/vmkernel.0.gz"
printf '2026-11-27T10:00:03Z vobd: vmnic1 lost uplink redundancy\n' >"$work/logs/vobd.log"

# 1. Help and argument validation.
check "help exits 0" sh "$script" --help >/dev/null
set +e
sh "$script" --bogus >/dev/null 2>&1
rc_unknown=$?
sh "$script" --nic eth0 >/dev/null 2>&1
rc_nic=$?
sh "$script" --interval abc >/dev/null 2>&1
rc_interval=$?
sh "$script" --tail 0 >/dev/null 2>&1
rc_tail=$?
set -e
check "unknown option exits 2" test "$rc_unknown" -eq 2
check "invalid NIC name rejected" test "$rc_nic" -eq 2
check "non-numeric interval rejected" test "$rc_interval" -eq 2
check "zero tail rejected" test "$rc_tail" -eq 2

# 2. Dry run prints commands and writes nothing.
dry=$(sh "$script" --dry-run --nic vmnic1 --interval 5 --output-dir "$work/out" --log-dir "$work/logs")
check "dry run prints esxcli commands" grep -q '^+ esxcli network nic stats get -n vmnic1' <<<"$dry"
check "dry run creates no report" test -z "$(ls -A "$work/out")"
check "dry run does not call esxcli" test -z "$(ls -A "$MOCK_STATE_DIR")"

# 3. Full collection against mocks.
out=$(sh "$script" --interval 0 --output-dir "$work/out" --log-dir "$work/logs")
report=$(ls "$work"/out/esxi-nic-diag-*.txt)
check "report path printed" grep -q "Report saved to $report" <<<"$out"
check "report has host section" grep -q '===== HOST =====' "$report"
check "all vmnics discovered" grep -q '===== vmnic1 DETAILS =====' "$report"
check "drop counter delta flagged" grep -Eq 'Receive packets dropped +100 -> +200  delta 100   <-- increasing' "$report"
check "unchanged counter not flagged" grep -Eq 'Packets sent +5000 -> +5000  delta 0$' "$report"
check "driver VIB listed" grep -q '^bnxtnet' "$report"
check "hostd errors collected" grep -q 'hostd.log: .*Error stats for pnic vmnic1' "$report"
check "rotated gzip log searched" grep -q 'vmkernel.0.gz: .*watchdog timeout' "$report"
check "vobd events collected" grep -q 'vobd.log: .*lost uplink redundancy' "$report"
check "temporary files removed" test -z "$(find "$work/out" -name '.nicdiag.*')"

# 4. Selected NIC only.
rm -f "$MOCK_STATE_DIR"/* "$work"/out/*.txt
sh "$script" --nic vmnic1 --interval 0 --output-dir "$work/out" --log-dir "$work/logs" >/dev/null
report=$(ls "$work"/out/esxi-nic-diag-*.txt)
not_in_report() { ! grep -q -- "$1" "$report"; }
check "selected NIC is detailed" grep -q '===== vmnic1 DETAILS' "$report"
check "other NICs are not detailed" not_in_report '===== vmnic0 DETAILS'
check "vmkernel search limited to selected NIC" not_in_report 'vmnic0: unrelated'

# 5. Unwritable output directory.
set +e
sh "$script" --interval 0 --output-dir "$work/does-not-exist" >/dev/null 2>&1
rc_dir=$?
set -e
check "missing output directory rejected" test "$rc_dir" -eq 1

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
