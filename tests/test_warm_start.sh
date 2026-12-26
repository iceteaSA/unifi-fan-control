#!/bin/bash
###############################################################################
# The fans turn at once after a start on a warm device: above MIN_TEMP the daemon
# starts in ACTIVE, and not only from MIN_TEMP + HYSTERESIS.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# Arguments: CPU temperature, COLDSTART text, state, PWM
assert_start() {
    setup_sandbox
    use_stepped_clock
    echo "$1" >"$SANDBOX/cputemp"
    start_daemon
    run_loops 0
    assert_eq "$(grep "COLDSTART:" "$SANDBOX/syslog")" "-t fan-control COLDSTART: Initial temp $2" "start at $1°C: "
    assert_contains "$(cat "$SANDBOX/syslog")" "STATUS: State=$3 | PWM=$4 |"
    assert_eq "$(get_pwm)" "$4" "PWM after a start at $1°C: "
    run_loops 3
    assert_eq "$(grep -c "STATE:" "$SANDBOX/syslog" || true)" "0" "state changes at a steady $1°C: "
    assert_eq "$(get_pwm)" "$4" "PWM after three loops at $1°C: "
    stop_daemon
    cleanup_sandbox
    echo "  ✓ A start at $1°C stays in $3 with PWM $4"
}

assert_start 60 "60°C - Fans off" OFF 0
assert_start 61 "61°C > 60°C - Fans on" ACTIVE 91
assert_start 64 "64°C > 60°C - Fans on" ACTIVE 91
assert_start 65 "65°C ≥ 65°C" ACTIVE 91

# ── The second read fails, and the saved value is lower than the first one ──
setup_sandbox
use_stepped_clock
echo "54" >"$FAN_CONTROL_TEMP_STATE_FILE"
cat >"$SANDBOX/bin/ubnt-systool" <<'STUB'
#!/usr/bin/env bash
echo "read" >>"$SANDBOX/cpu_reads"
(($(wc -l <"$SANDBOX/cpu_reads") == 2)) && exit 1
echo "63"
STUB
start_daemon
run_loops 2
assert_contains "$(cat "$SANDBOX/syslog")" "Failed to read temperature (attempt 1)"
assert_eq "$(grep "COLDSTART:" "$SANDBOX/syslog")" "-t fan-control COLDSTART: Initial temp 63°C > 60°C - Fans on" "start with a lower saved value: "
assert_eq "$(get_pwm)" "91" "PWM after a start with a lower saved value: "
echo "  ✓ A lower saved value and a failed read do not keep the fans off"
