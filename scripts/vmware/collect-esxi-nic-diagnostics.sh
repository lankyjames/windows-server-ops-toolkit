#!/bin/sh
# shellcheck shell=sh
#
# collect-esxi-nic-diagnostics.sh - gather physical NIC diagnostics on an ESXi host.
#
# Collects host version, NIC inventory, per-NIC details, two samples of NIC statistics with the
# counter deltas between them, NIC driver VIBs, vSwitch uplink mapping, and matching hostd,
# vmkernel and vobd log lines into one timestamped text file. Use it when monitoring reports
# packet drops, errors or link flaps on a vmnic.
#
# Read-only: it changes nothing on the host. Written for the ESXi shell (BusyBox ash), so it uses
# POSIX sh rather than bash.

set -eu

PROG=$(basename "$0")
NICS=""
INTERVAL=60
OUTPUT_DIR=/tmp
LOG_DIR=""
DRIVER_PATTERN='bnxt|qfle|qedentv|ixg|i40|icen|igbn|ne1000|ntg3|nmlx|mlx|nenic|elxnet'
LOG_TAIL=200
DRY_RUN=0
OUTPUT_FILE=""
TMP_DIR=""

usage() {
  cat <<EOF
Usage: $PROG [options]

Collect physical NIC diagnostics on an ESXi host into a timestamped text file.

Options:
  -n, --nic NAME           vmnic to investigate in detail (repeatable). Default: all vmnics.
  -i, --interval SECONDS   Seconds between the two statistics samples (0-3600). Default: $INTERVAL.
  -o, --output-dir DIR     Directory for the report. Default: $OUTPUT_DIR.
  -l, --log-dir DIR        Directory holding hostd.log, vmkernel.log, vobd.log and their rotated
                           copies. Default: /var/run/log if present, else /var/log.
  -p, --driver-pattern RE  Extended regex for NIC driver VIB names. Default: $DRIVER_PATTERN
  -t, --tail LINES         Maximum log lines kept per log search (1-5000). Default: $LOG_TAIL.
      --dry-run            Print the commands that would run; collect nothing.
  -h, --help               Show this help.

Example:
  $PROG --nic vmnic2 --nic vmnic3 --interval 120
EOF
}

die() {
  printf '%s: %s\n' "$PROG" "$1" >&2
  exit "${2:-1}"
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

valid_nic() {
  case "$1" in
    vmnic[0-9] | vmnic[0-9][0-9] | vmnic[0-9][0-9][0-9]) return 0 ;;
    *) return 1 ;;
  esac
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -n | --nic)
        [ $# -ge 2 ] || die "option $1 needs a value" 2
        valid_nic "$2" || die "invalid NIC name '$2' (expected vmnicN)" 2
        NICS="${NICS:+$NICS }$2"
        shift 2
        ;;
      -i | --interval)
        [ $# -ge 2 ] || die "option $1 needs a value" 2
        is_uint "$2" && [ "$2" -le 3600 ] || die "interval must be 0-3600 seconds" 2
        INTERVAL=$2
        shift 2
        ;;
      -o | --output-dir)
        [ $# -ge 2 ] || die "option $1 needs a value" 2
        OUTPUT_DIR=$2
        shift 2
        ;;
      -l | --log-dir)
        [ $# -ge 2 ] || die "option $1 needs a value" 2
        LOG_DIR=$2
        shift 2
        ;;
      -p | --driver-pattern)
        [ $# -ge 2 ] || die "option $1 needs a value" 2
        DRIVER_PATTERN=$2
        shift 2
        ;;
      -t | --tail)
        [ $# -ge 2 ] || die "option $1 needs a value" 2
        is_uint "$2" && [ "$2" -ge 1 ] && [ "$2" -le 5000 ] || die "tail must be 1-5000 lines" 2
        LOG_TAIL=$2
        shift 2
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        die "unknown option: $1" 2
        ;;
    esac
  done
}

cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

on_signal() {
  cleanup
  if [ -n "$OUTPUT_FILE" ]; then
    printf '%s: interrupted; partial report left at %s\n' "$PROG" "$OUTPUT_FILE" >&2
  fi
  exit 130
}

section() {
  printf '\n===== %s =====\n' "$1"
}

# Run a command, keeping its output and noting a non-zero exit status instead of aborting.
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '+ %s\n' "$*"
    return 0
  fi
  "$@" 2>&1 || printf '(command exited with status %s: %s)\n' "$?" "$*"
}

# List vmnic names from "esxcli network nic list" output on stdin.
parse_nic_names() {
  awk '$1 ~ /^vmnic[0-9]+$/ { print $1 }'
}

# Print numeric "Name: value" counters from "esxcli network nic stats get" output on stdin.
parse_stats() {
  awk -F: 'NF >= 2 {
    key = $1; sub(/^[ \t]+/, "", key); sub(/[ \t]+$/, "", key)
    val = $2; gsub(/[ \t]/, "", val)
    if (key != "" && val ~ /^[0-9]+$/) print key "\t" val
  }'
}

# Compare two parsed counter files and print each counter with its change.
stats_delta() {
  awk -F'\t' '
    NR == FNR { before[$1] = $2; next }
    ($1 in before) {
      d = $2 - before[$1]
      flag = ""
      if (d > 0 && $1 ~ /([Dd]ropped|[Ee]rror|CRC|FIFO|[Mm]issed|[Ff]rame)/) flag = "   <-- increasing"
      printf "%-40s %15s -> %15s  delta %s%s\n", $1, before[$1], $2, d, flag
    }
  ' "$1" "$2"
}

# Search current and rotated logs (plain or gzip) for an extended regex; keep the last lines.
# ESXi rotates vmkernel.log to vmkernel.0.gz, vmkernel.1.gz, ... in the same directory.
search_logs() {
  pattern=$1
  shift
  for base in "$@"; do
    stem=${base%.log}
    for f in "$LOG_DIR/$stem".[0-9]*.gz "$LOG_DIR/$base".* "$LOG_DIR/$base"; do
      [ -f "$f" ] || continue
      case "$f" in
        *.gz) gzip -dc "$f" 2>/dev/null | grep -iE -- "$pattern" | sed "s|^|$(basename "$f"): |" || true ;;
        *) grep -iE -- "$pattern" "$f" | sed "s|^|$(basename "$f"): |" || true ;;
      esac
    done
  done | tail -n "$LOG_TAIL"
}

collect() {
  section "HOST"
  run hostname
  run date -u
  run vmware -vl

  section "NIC LIST"
  run esxcli network nic list

  if [ -z "$NICS" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      NICS="vmnic0"
      printf '(dry run: NIC list would come from esxcli; using %s as a placeholder)\n' "$NICS"
    else
      NICS=$(esxcli network nic list 2>/dev/null | parse_nic_names | tr '\n' ' ' | sed 's/ *$//')
    fi
  fi
  [ -n "$NICS" ] || printf '(no vmnics found)\n'

  for nic in $NICS; do
    section "$nic DETAILS"
    run esxcli network nic get -n "$nic"
  done

  section "NIC STATISTICS SAMPLE 1"
  for nic in $NICS; do
    printf -- '--- %s ---\n' "$nic"
    if [ "$DRY_RUN" -eq 1 ]; then
      run esxcli network nic stats get -n "$nic"
    else
      esxcli network nic stats get -n "$nic" 2>&1 | tee "$TMP_DIR/$nic.1" || true
    fi
  done

  if [ "$INTERVAL" -gt 0 ]; then
    printf '\n(waiting %s seconds before the second sample)\n' "$INTERVAL"
    [ "$DRY_RUN" -eq 1 ] || sleep "$INTERVAL"
  fi

  section "NIC STATISTICS SAMPLE 2 AND DELTA"
  for nic in $NICS; do
    printf -- '--- %s ---\n' "$nic"
    if [ "$DRY_RUN" -eq 1 ]; then
      run esxcli network nic stats get -n "$nic"
      continue
    fi
    esxcli network nic stats get -n "$nic" >"$TMP_DIR/$nic.2" 2>&1 || true
    parse_stats <"$TMP_DIR/$nic.1" >"$TMP_DIR/$nic.1.kv"
    parse_stats <"$TMP_DIR/$nic.2" >"$TMP_DIR/$nic.2.kv"
    stats_delta "$TMP_DIR/$nic.1.kv" "$TMP_DIR/$nic.2.kv"
  done

  section "NIC DRIVER VIBS (pattern: $DRIVER_PATTERN)"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '+ esxcli software vib list | grep -iE %s\n' "$DRIVER_PATTERN"
  else
    esxcli software vib list 2>&1 | grep -iE -- "$DRIVER_PATTERN" || printf '(no matching VIBs)\n'
  fi

  section "VSWITCH UPLINK MAPPING"
  run esxcfg-vswitch -l

  section "HOSTD PNIC STATISTICS ERRORS"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '+ search %s/hostd.log* for "Error stats for pnic"\n' "$LOG_DIR"
  else
    search_logs 'Error stats for pnic' hostd.log
  fi

  nic_regex=$(printf '%s' "$NICS" | sed 's/^ *//; s/ *$//; s/  */|/g')
  section "VMKERNEL EVENTS FOR: $NICS"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '+ search %s/vmkernel.log* for link/reset/watchdog/timeout/error lines on (%s)\n' "$LOG_DIR" "$nic_regex"
  else
    search_logs "($nic_regex).*(link|down|up|reset|watchdog|timeout|firmware|hang|error|drop|crc|pci|queue)" vmkernel.log
  fi

  section "VOBD EVENTS FOR: $NICS"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '+ search %s/vobd.log* for (%s)\n' "$LOG_DIR" "$nic_regex"
  else
    search_logs "($nic_regex)" vobd.log
  fi
}

main() {
  parse_args "$@"
  if [ -z "$LOG_DIR" ]; then
    if [ -d /var/run/log ]; then LOG_DIR=/var/run/log; else LOG_DIR=/var/log; fi
  fi
  trap on_signal INT TERM
  trap cleanup EXIT

  if [ "$DRY_RUN" -eq 1 ]; then
    collect
    return 0
  fi

  [ "$(id -u)" -eq 0 ] || printf '%s: warning: not running as root; some logs may be unreadable\n' "$PROG" >&2
  command -v esxcli >/dev/null 2>&1 || die "esxcli not found; run this on an ESXi host" 1
  [ -d "$OUTPUT_DIR" ] && [ -w "$OUTPUT_DIR" ] || die "output directory '$OUTPUT_DIR' is not writable" 1

  TMP_DIR=$(mktemp -d "${OUTPUT_DIR%/}/.nicdiag.XXXXXX")
  OUTPUT_FILE="${OUTPUT_DIR%/}/esxi-nic-diag-$(hostname 2>/dev/null || echo host)-$(date -u +%Y%m%d-%H%M%S).txt"
  collect >"$OUTPUT_FILE" 2>&1
  printf 'Report saved to %s\n' "$OUTPUT_FILE"
}

main "$@"
