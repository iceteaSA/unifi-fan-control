#!/bin/bash
###############################################################################
# The drive floor must raise the fan speed while the CPU temperature is steady.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

setup_sandbox
use_stepped_clock
echo "70" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"

start_daemon
run_loops 8
steady_pwm=$(get_pwm)
assert_eq "$steady_pwm" "111" "CPU curve at a steady 70°C: "

echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
run_loops 1
assert_eq "$(get_pwm)" "136" "first ramp step to the drive floor: "
run_loops 3
assert_eq "$(get_pwm)" "148" "drive floor with a steady CPU: "

echo "  ✓ A hotter drive raises the fan while the CPU is steady"

stop_daemon
cleanup_sandbox
