#!/bin/bash
###############################################################################
# A cool-down must log one line for each minute, and not one for each loop.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

count_log() {
    grep -c "$1" "$SANDBOX/syslog" || true
}

setup_sandbox
use_stepped_clock
printf 'CHECK_INTERVAL=5\nTAPER_MINS=5\n' >>"$SANDBOX/config"
echo "66" >"$SANDBOX/cputemp"
start_daemon
run_loops 1

# ── A new taper that starts with the same number of minutes ─────────────────
for taper in 1 2; do
    echo "50" >"$SANDBOX/cputemp"
    run_loops 3
    assert_eq "$(count_log "STATE: ACTIVE→TAPER")" "$taper" "start of taper ${taper}: "
    assert_eq "$(count_log "TAPER: Remaining 4m | Current: 5[0-9]°C")" "$taper" "first line of taper ${taper}: "
    echo "75" >"$SANDBOX/cputemp"
    run_loops 1
    assert_contains "$(tail -n 5 "$SANDBOX/syslog")" "TAPER→ACTIVE" "end of taper ${taper}: "
done
echo "  ✓ Each taper logs a first line"

# ── A full taper: 60 loops of 5 seconds ─────────────────────────────────────
: >"$SANDBOX/syslog"
echo "50" >"$SANDBOX/cputemp"
run_loops 61
assert_eq "$(count_log "STATE: TAPER→OFF (5min elapsed)")" "1" "end of the full taper: "
assert_eq "$(sed -n 's/.*TAPER: Remaining \([0-9]*\)m.*/\1/p' "$SANDBOX/syslog" | tr '\n' ' ')" \
    "4 3 2 1 0 " "minutes in the lines of a full taper: "
echo "  ✓ A full taper logs one line for each minute"
stop_daemon
cleanup_sandbox
