#!/bin/bash
###############################################################################
# A drive whose device node appears after the start must get cooling.
# After a power cut, disks can come later than the daemon.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# ── No drive at the start, then a hot drive ─────────────────────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
start_daemon
run_loops 2
assert_eq "$(get_pwm)" "0" "no drive at the start: "
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 8
assert_eq "$(get_pwm)" "148" "hot drive that appears after the start: "
assert_contains "$(cat "$SANDBOX/syslog")" "Detected .*/sda via smartctl | Temp=57°C"
echo "  ✓ A drive that appears after a start without drives controls the floor"

# ── A second drive beside a known drive ─────────────────────────────────────
echo '{"temperature":{"current":65}}' >"$SANDBOX/smartctl_response_sdb"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sdb"
run_loops 8
assert_eq "$(get_pwm)" "214" "hotter drive that appears beside a known drive: "
assert_eq "$(grep -c 'Detected' "$SANDBOX/syslog")" "2" "each drive is detected one time: "
echo "  ✓ A hotter drive that appears beside a known drive controls the floor"
stop_daemon
cleanup_sandbox

# ── A late drive stays off when the feature is off ──────────────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
echo 'DRIVE_TEMP_ENABLED=false' >>"$SANDBOX/config"
start_daemon
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 3
[[ ! -e "$SANDBOX/drive_calls" ]] || fail "a disabled feature read a drive"
echo "  ✓ DRIVE_TEMP_ENABLED=false ignores a late drive"
stop_daemon
cleanup_sandbox
