#!/bin/bash
###############################################################################
# A clock that jumps back must not stop the drive checks.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 2
assert_eq "$(get_pwm)" "0" "cool drive: "

echo 990000 >"$SANDBOX/clock"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
run_loops 8
assert_eq "$(get_pwm)" "148" "hot drive after the clock went back: "
assert_contains "$(cat "$FAN_CONTROL_STATUS_FILE")" "^time=9901" "the status line keeps the clock: "
echo "  ✓ Drive checks continue after the clock goes back"
stop_daemon
cleanup_sandbox
