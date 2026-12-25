#!/bin/bash
###############################################################################
# Status line: one current line for a watch that runs outside of the daemon.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

assert_status() {
    local status
    status=$(cat "$FAN_CONTROL_STATUS_FILE" 2>/dev/null || echo "<missing>")
    assert_eq "${status#time=* }" "$1" "$2: "
}

# ── Normal values, then failures ────────────────────────────────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
echo "1.2.3" >"$SANDBOX/VERSION"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda" "$FAN_CONTROL_DRIVE_DEV_DIR/sdb"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response_sda"
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response_sdb"

start_daemon
run_loops 8
assert_status "version=1.2.3 state=OFF pwm=148 cpu=45 drive=57 floor=148 cpu_failures=0 drive_failures=0" "normal operation"
assert_eq "$(wc -l <"$FAN_CONTROL_STATUS_FILE")" "1" "number of lines: "
[[ ! -e "${FAN_CONTROL_STATUS_FILE}.tmp" ]] || fail "the temporary file stayed after the write"

# The clock advanced by one loop after the write, before the daemon waits.
time_before=$(sed 's/^time=\([0-9]*\) .*/\1/' "$FAN_CONTROL_STATUS_FILE")
assert_eq "$time_before" "$(($(cat "$SANDBOX/clock") - 15))" "time of the line: "
run_loops 1
time_after=$(sed 's/^time=\([0-9]*\) .*/\1/' "$FAN_CONTROL_STATUS_FILE")
assert_eq "$((time_after - time_before))" "15" "each loop writes a new line: "
echo "  ✓ Each loop writes one current line"

# One failed drive must be visible although the other drive is readable.
touch "$SANDBOX/smartctl_fail_sda"
echo "FAIL" >"$SANDBOX/cputemp"
run_loops 2
assert_status "version=1.2.3 state=OFF pwm=148 cpu=45 drive=57 floor=148 cpu_failures=2 drive_failures=2" "two failed checks"
run_loops 1
assert_status "version=1.2.3 state=ACTIVE pwm=255 cpu=45 drive=57 floor=148 cpu_failures=3 drive_failures=3" "sensor fail-safe"
echo "  ✓ The counters show failed CPU and drive reads"
stop_daemon
cleanup_sandbox

# ── Unknown values are the word none ────────────────────────────────────────
setup_sandbox
use_stepped_clock
echo "FAIL" >"$SANDBOX/cputemp"
start_daemon
run_loops 0
assert_status "version=none state=OFF pwm=0 cpu=none drive=none floor=0 cpu_failures=2 drive_failures=0" "nothing is known"
echo "  ✓ Unknown values are none"
stop_daemon
cleanup_sandbox

# ── A failed write is ignored ───────────────────────────────────────────────
setup_sandbox
use_stepped_clock
export FAN_CONTROL_STATUS_FILE="$SANDBOX/missing-directory/status"
start_daemon 2>"$SANDBOX/stderr"
run_loops 5
daemon_alive || fail "the daemon stopped because it could not write the status line"
if grep -q "status" "$SANDBOX/syslog" "$SANDBOX/stderr"; then
    fail "a failed write of the status line was logged"
fi
echo "  ✓ A failed write does not stop the daemon and is silent"
stop_daemon
cleanup_sandbox
