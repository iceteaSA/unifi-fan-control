#!/bin/bash
###############################################################################
# The daemon writes the wanted speed again in each loop, so that a channel that
# the driver or the firmware resets does not stay stopped.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

setup_sandbox
use_stepped_clock
echo "90" >"$SANDBOX/cputemp"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
start_daemon
run_loops 12
assert_eq "$(get_pwm)" "255" "PWM in EMERGENCY: "
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm1"
echo 40 >"$SANDBOX/hwmon/hwmon0/pwm2"
run_loops 1
assert_eq "$(get_pwm)" "255" "pwm1 one loop after a reset: "
assert_eq "$(read_pwm "$SANDBOX/hwmon/hwmon0/pwm2")" "255" "pwm2 one loop after a reset: "
echo "  ✓ A channel that was reset in EMERGENCY is corrected after one loop"

# A steady CPU in ACTIVE makes no speed decision, but the write must continue.
echo "70" >"$SANDBOX/cputemp"
run_loops 12
steady_pwm=$(get_pwm)
# A lower value would come back already during the pause.
echo 250 >"$SANDBOX/hwmon/hwmon0/pwm1"
: >"$SANDBOX/syslog"
run_loops 1
assert_eq "$(get_pwm)" "$steady_pwm" "PWM one loop after a reset in ACTIVE: "
if grep -q "SET:" "$SANDBOX/syslog"; then
    fail "the repeated write was logged as a speed change"
fi
echo "  ✓ A channel that was reset in ACTIVE is corrected without a log line"
stop_daemon
cleanup_sandbox

# ── One broken channel must not hold the good channels at the old speed ─────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
start_daemon
run_loops 1
rm "$SANDBOX/hwmon/hwmon0/pwm2"
mkdir "$SANDBOX/hwmon/hwmon0/pwm2"
echo "90" >"$SANDBOX/cputemp"
run_loops 1
first_pwm=$(get_pwm)
((first_pwm > 0)) || fail "the good channel got the old speed 0 again"
echo "  ✓ A broken channel does not return a good channel to the old speed"
stop_daemon
cleanup_sandbox
