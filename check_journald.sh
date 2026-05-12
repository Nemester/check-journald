#!/usr/bin/env bash

#
# check_journald.sh - Icinga/Nagios check of systemd journal error entries
#
# Repository:
# https://github.com/Nemester/check-journald
#
# Description:
# Counts log entries at or above a configurable priority level in systemd journald
# over a fixed lookback window and alerts based on count thresholds.
# Supports optional filtering by systemd unit and exclusion patterns.
#
# Usage:
# ./check_journald.sh [--since <timespec>] [--unit <unit>] [--priority <level>]
#                            [--warn <n>] [--crit <n>] [--show-lines <n>]
#                            [--exclude <pattern>]
#
# Return codes:
# OK       (0)  Entry count below warning threshold
# WARNING  (1)  Entry count exceeds warning threshold
# CRITICAL (2)  Entry count exceeds critical threshold
# UNKNOWN  (3)  Invalid input or missing dependency
#
# Changelog:
# 1.0  Init
#

Author="Manuel Sonder"
Version="1.0"

set -o nounset
set -o pipefail

. /usr/lib/nagios/plugins/utils.sh

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
SINCE="1h"
WARN_COUNT=1
CRIT_COUNT=10
# journald priority levels: 0=emerg 1=alert 2=crit 3=err 4=warning 5=notice 6=info 7=debug
MIN_PRIORITY=3        # err and above by default
SHOW_LINES=3          # number of matching log lines to include in output
EXCLUDE_PATTERN=""    # optional grep -E pattern to exclude from matches

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
die_unknown() {
    printf '[UNKNOWN]: %s\n' "$1"
    exit "$STATE_UNKNOWN"
}

die_critical() {
    printf '[CRITICAL]: %s\n' "$1"
    exit "$STATE_CRITICAL"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die_unknown "Required command not found: $1"
}

is_integer() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

# ---------------------------------------------------------------------------
# Priority helpers
# ---------------------------------------------------------------------------
priority_name() {
    case "$1" in
        0) echo "emerg"   ;;
        1) echo "alert"   ;;
        2) echo "crit"    ;;
        3) echo "err"     ;;
        4) echo "warning" ;;
        5) echo "notice"  ;;
        6) echo "info"    ;;
        7) echo "debug"   ;;
        *) echo "unknown" ;;
    esac
}

priority_from_name() {
    case "${1,,}" in
        emerg|emergency) echo 0 ;;
        alert)           echo 1 ;;
        crit|critical)   echo 2 ;;
        err|error)       echo 3 ;;
        warning|warn)    echo 4 ;;
        notice)          echo 5 ;;
        info)            echo 6 ;;
        debug)           echo 7 ;;
        *)               die_unknown "Invalid priority name '$1'. Valid: emerg, alert, crit, err, warning, notice, info, debug" ;;
    esac
}

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Version $Version

Usage:
  $0 [--since <timespec>] [--unit <unit>] [--priority <level>]
     [--warn <n>] [--crit <n>] [--show-lines <n>] [--exclude <pattern>]

Description:
  Counts log entries at or above a configurable priority level in systemd journald
  over a fixed lookback window and alerts based on count thresholds.

Threshold semantics:
  --warn    alert if entry count is >= threshold
  --crit    alert if entry count is >= threshold

Options:
  --since <timespec>    Lookback window passed to journalctl --since (default: 1h)
                        e.g. 30m, 1h, 2h, 1d
  --unit <unit>         Filter by systemd unit; can be repeated for multiple units
  --priority <level>    Minimum severity to count (default: err)
                        Levels (most to least severe): emerg, alert, crit, err, warning, notice, info, debug
  --warn <n>            Warning threshold for matching entry count (default: 1)
  --crit <n>            Critical threshold for matching entry count (default: 10)
  --show-lines <n>      Recent matching lines to append for triage (default: 3, 0 to disable)
  --exclude <pattern>   Extended regex (grep -E) to exclude lines from the count

Return codes:
  OK       (0)  Entry count below warning threshold
  WARNING  (1)  Entry count exceeds warning threshold
  CRITICAL (2)  Entry count exceeds critical threshold
  UNKNOWN  (3)  Invalid input or missing dependency

EOF
    exit 0
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
fi

if [[ "${1:-}" == "--version" || "${1:-}" == "-v" ]]; then
    echo "$Version"
    exit 0
fi

UNITS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --since)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            SINCE="$2"
            shift 2
            ;;
        --unit)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            UNITS+=("$2")
            shift 2
            ;;
        --priority)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            MIN_PRIORITY=$(priority_from_name "$2")
            shift 2
            ;;
        --warn)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            WARN_COUNT="$2"
            shift 2
            ;;
        --crit)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            CRIT_COUNT="$2"
            shift 2
            ;;
        --show-lines)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            SHOW_LINES="$2"
            shift 2
            ;;
        --exclude)
            [[ $# -ge 2 ]] || die_unknown "Missing value for $1"
            EXCLUDE_PATTERN="$2"
            shift 2
            ;;
        --help|-h)
            usage
            ;;
        --version|-v)
            echo "$Version"
            exit 0
            ;;
        *)
            die_unknown "Unknown parameter: $1"
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Validate thresholds
# ---------------------------------------------------------------------------
is_integer "$WARN_COUNT"  || die_unknown "Invalid value for --warn: '$WARN_COUNT' (must be a non-negative integer)"
is_integer "$CRIT_COUNT"  || die_unknown "Invalid value for --crit: '$CRIT_COUNT' (must be a non-negative integer)"
is_integer "$SHOW_LINES"  || die_unknown "Invalid value for --show-lines: '$SHOW_LINES' (must be a non-negative integer)"

(( WARN_COUNT <= CRIT_COUNT )) || die_unknown "Invalid thresholds: --warn ($WARN_COUNT) must be <= --crit ($CRIT_COUNT)"

# ---------------------------------------------------------------------------
# Dependency check
# ---------------------------------------------------------------------------
require_cmd journalctl

# ---------------------------------------------------------------------------
# Build journalctl command
# ---------------------------------------------------------------------------
JCT_ARGS=(
    "--since" "${SINCE} ago"
    "--priority" "$MIN_PRIORITY"
    "--no-pager"
    "--output" "short-iso"
    "--quiet"
)

for u in "${UNITS[@]}"; do
    JCT_ARGS+=("--unit" "$u")
done

# ---------------------------------------------------------------------------
# Run journalctl
# ---------------------------------------------------------------------------
RAW_OUTPUT=""
if ! RAW_OUTPUT=$(journalctl "${JCT_ARGS[@]}" 2>&1); then
    die_unknown "journalctl failed: $RAW_OUTPUT"
fi

# ---------------------------------------------------------------------------
# Apply exclude filter
# ---------------------------------------------------------------------------
FILTERED_OUTPUT="$RAW_OUTPUT"
if [[ -n "$EXCLUDE_PATTERN" ]]; then
    FILTERED_OUTPUT=$(echo "$RAW_OUTPUT" | grep -Ev "$EXCLUDE_PATTERN" || true)
fi

# ---------------------------------------------------------------------------
# Count matching lines
# ---------------------------------------------------------------------------
if [[ -z "$FILTERED_OUTPUT" ]]; then
    COUNT=0
else
    COUNT=$(echo "$FILTERED_OUTPUT" | grep -c . || true)
fi

# ---------------------------------------------------------------------------
# Determine state
# ---------------------------------------------------------------------------
exit_code=$STATE_OK
status="OK"

if (( COUNT >= CRIT_COUNT )); then
    exit_code=$STATE_CRITICAL
    status="CRITICAL"
elif (( COUNT >= WARN_COUNT )); then
    exit_code=$STATE_WARNING
    status="WARNING"
fi

# ---------------------------------------------------------------------------
# Build output
# ---------------------------------------------------------------------------
PRIO_LABEL=$(priority_name "$MIN_PRIORITY")

SCOPE="system-wide"
if (( ${#UNITS[@]} == 1 )); then
    SCOPE="unit=${UNITS[0]}"
elif (( ${#UNITS[@]} > 1 )); then
    SCOPE="units=$(IFS=','; echo "${UNITS[*]}")"
fi

EXCLUDE_NOTE=""
[[ -n "$EXCLUDE_PATTERN" ]] && EXCLUDE_NOTE=" (exclude: ${EXCLUDE_PATTERN})"

SUMMARY="${COUNT} ${PRIO_LABEL}+ log entries in last ${SINCE} [${SCOPE}]${EXCLUDE_NOTE}"
PERFDATA="log_errors=${COUNT};${WARN_COUNT};${CRIT_COUNT};0;"

CONTEXT_LINES=""
if (( SHOW_LINES > 0 )) && (( COUNT > 0 )); then
    CONTEXT_LINES=$(echo "$FILTERED_OUTPUT" | tail -n "$SHOW_LINES" | sed 's/^/  /')
fi

printf '[%s]: %s | %s\n' "$status" "$SUMMARY" "$PERFDATA"
[[ -n "$CONTEXT_LINES" ]] && echo "$CONTEXT_LINES"

exit "$exit_code"