#!/bin/bash
###############################################################################
# A second copy of the daemon must change nothing that the first copy controls.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# Run a second copy and make sure that it writes only its log line. The old file
# times also show a write of the same value and a file that existed for a moment.
assert_second_copy_changes_nothing() {
    local status=0
    local changed

    : >"$SANDBOX/syslog"
    touch "$SANDBOX/reference"
    find "$SANDBOX" -exec touch -t 200001010000 {} +
    touch -t 200101010000 "$SANDBOX/reference"

    timeout 20 bash "$FAN_CONTROL_SCRIPT" || status=$?

    changed=$(find "$SANDBOX" -newer "$SANDBOX/reference" ! -name syslog)
    assert_eq "$changed" "" "$1, files that the second copy changed: "
    assert_eq "$status" "1" "$1, exit status of the second copy: "
    assert_eq "$(cat "$SANDBOX/syslog")" \
        "-t fan-control ALERT: Another instance already holds the lock (PID ${DAEMON_PID})" \
        "$1, log of the second copy: "
    pid_file_valid || fail "$1: the PID file does not hold the PID of the first copy"
    daemon_alive || fail "$1: the first copy stopped"
}

setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
echo 1 >"$SANDBOX/hwmon/hwmon0/pwm1_enable"
start_daemon
run_loops 1

# Each of these files invites a start to write.
echo 2 >"$SANDBOX/hwmon/hwmon0/pwm1_enable"
echo "MIN_PWM=999" >"$SANDBOX/config"
assert_second_copy_changes_nothing "with a config to correct"
rm "$SANDBOX/config"
assert_second_copy_changes_nothing "without a config"
echo "  ✓ A second copy logs one ALERT line and writes no file"

echo "75" >"$SANDBOX/cputemp"
run_loops 2
assert_contains "$(cat "$SANDBOX/syslog")" "STATE: OFF→ACTIVE"
echo "  ✓ The first copy continues to control the fans"
stop_daemon
cleanup_sandbox

# A failed start of the only copy
setup_sandbox
rm "$SANDBOX/bin/ubnt-systool"
status=0
timeout 20 bash "$FAN_CONTROL_SCRIPT" || status=$?
assert_eq "$status" "1" "exit status of a failed start: "
assert_contains "$(cat "$SANDBOX/syslog")" "FATAL: ubnt-systool command not found"
assert_eq "$(get_pwm)" "173" "PWM after a failed start: "
[[ ! -e "$SANDBOX/pid" ]] || fail "a failed start left its PID file"
echo "  ✓ A failed start leaves the safe speed and no PID file"
