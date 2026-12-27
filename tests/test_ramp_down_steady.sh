#!/bin/bash
###############################################################################
# The fans must come down again when a temporary demand ends and the CPU is steady.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

count_set_lines() {
    grep -c "SET:" "$SANDBOX/syslog" || true
}

setup_sandbox
use_stepped_clock
echo "66" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":70}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 12
assert_eq "$(get_pwm)" "255" "hot drive with a steady CPU: "

# The CPU target at 66°C is 91, and the drive floor is 0 below 50°C.
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"
run_loops 1
assert_eq "$(get_pwm)" "230" "first step down: "
run_loops 1
assert_eq "$(get_pwm)" "205" "second step down: "
run_loops 10
low_pwm=$(get_pwm)
((low_pwm <= 116)) || fail "the fan stayed at ${low_pwm}, more than one step above the target 91"
echo "  ✓ The fan ramps down after a drive cools"

# ── The drive floor limits the way down ─────────────────────────────────────
echo '{"temperature":{"current":70}}' >"$SANDBOX/smartctl_response"
run_loops 10
assert_eq "$(get_pwm)" "255" "the drive is hot again: "
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
run_loops 12
pwm=$(get_pwm)
((pwm >= 148 && pwm <= 173)) || fail "PWM ${pwm} is not within one step above the drive floor 148"
echo "  ✓ The ramp stops at the drive floor"

# ── A CPU fail-safe that ends ───────────────────────────────────────────────
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"
echo "FAIL" >"$SANDBOX/cputemp"
run_loops 4
assert_eq "$(get_pwm)" "255" "CPU fail-safe: "
echo "66" >"$SANDBOX/cputemp"
run_loops 12
pwm=$(get_pwm)
((pwm <= 116)) || fail "the fan stayed at ${pwm} after the CPU fail-safe"
echo "  ✓ The fan ramps down after the CPU fail-safe"
stop_daemon
cleanup_sandbox

# ── No hunting at 1°C, also with a small step on the steep part of the curve ─
for step in 25 2; do
    setup_sandbox
    use_stepped_clock
    echo "MAX_PWM_STEP=${step}" >>"$SANDBOX/config"
    echo "ALPHA=1" >>"$SANDBOX/config"
    echo "76" >"$SANDBOX/cputemp"
    start_daemon
    # With step 2, the fan needs 60 loops to its speed.
    for ((i = 0; i < 80; i++)); do
        echo "$((76 + i % 2))" >"$SANDBOX/cputemp"
        run_loops 1
    done
    settled=$(count_set_lines)
    for ((i = 0; i < 20; i++)); do
        echo "$((76 + i % 2))" >"$SANDBOX/cputemp"
        run_loops 1
    done
    assert_eq "$(($(count_set_lines) - settled))" "0" "speed changes at a flutter of 1°C with step ${step}: "
    echo "  ✓ No speed change at a flutter of 1°C with MAX_PWM_STEP=${step}"
    stop_daemon
    cleanup_sandbox
done
