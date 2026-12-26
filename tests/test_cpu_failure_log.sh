#!/bin/bash
###############################################################################
# A CPU sensor that fails for days must not use up the daily log limit.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

count_log() {
    grep -c "$1" "$SANDBOX/syslog" || true
}

pass_time() {
    local uptime
    read -r uptime _ <"$SANDBOX/uptime"
    echo "$((${uptime%%.*} + $1)).00 0.00" >"$SANDBOX/uptime"
}

# ── A sensor that fails all the time, then works again ──────────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
start_daemon
run_loops 1
echo "FAIL" >"$SANDBOX/cputemp"
run_loops 13
for attempt in 1 2 3; do
    assert_eq "$(count_log "ERROR: Failed to read temperature (attempt ${attempt})")" "1" "line of attempt ${attempt}: "
done
assert_eq "$(count_log "ERROR:")" "3" "error lines of 13 failures: "
assert_eq "$(count_log "Sensor fail-safe active (3 ")" "1" "fail-safe line: "
assert_eq "$(get_pwm)" "255" "fail-safe: "
echo "  ✓ The first three failures are logged, and then the log is quiet"

pass_time 3600
run_loops 3
assert_eq "$(count_log "ERROR:")" "4" "error lines after one hour: "
assert_eq "$(count_log "ERROR: Temperature reads still fail (attempt 14)")" "1" "hourly line: "
pass_time 3600
run_loops 3
assert_eq "$(count_log "ERROR: Temperature reads still fail (attempt 17)")" "1" "second hourly line: "
echo "  ✓ One line each hour reports the count"

echo "45" >"$SANDBOX/cputemp"
run_loops 3
assert_eq "$(count_log "FIXED: Temperature reads work again (failures: 19)")" "1" "recovery line: "
echo "  ✓ One line reports the first good read"

# ── A second failure soon after the first one is logged in full ─────────────
: >"$SANDBOX/syslog"
echo "FAIL" >"$SANDBOX/cputemp"
run_loops 3
assert_eq "$(count_log "ERROR: Failed to read temperature")" "3" "lines of a second failure: "
echo "  ✓ A second failure is logged in full"
stop_daemon
cleanup_sandbox

# ── A sensor that fails each second read ────────────────────────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
start_daemon
for ((i = 0; i < 80; i++)); do
    if ((i % 2 == 0)); then
        echo "FAIL" >"$SANDBOX/cputemp"
    else
        echo "45" >"$SANDBOX/cputemp"
    fi
    run_loops 1
done
assert_eq "$(count_log "ERROR: Failed to read temperature (attempt 1)")" "30" "failure lines of 40 failures in one hour: "
assert_eq "$(count_log "FIXED:")" "30" "recovery lines of 40 failures in one hour: "
assert_eq "$(count_log "(attempt 1) - no more failure lines for up to 1 hour")" "1" "the last line says that the log is quiet: "
assert_contains "$(grep "ERROR:" "$SANDBOX/syslog" | tail -n 1)" "no more failure lines" "last failure line: "
pass_time 3600
echo "FAIL" >"$SANDBOX/cputemp"
run_loops 1
assert_eq "$(count_log "ERROR: Failed to read temperature (attempt 1)")" "31" "failure lines after one hour: "
echo "  ✓ A sensor that fails each second read has an hourly limit"
stop_daemon
cleanup_sandbox
