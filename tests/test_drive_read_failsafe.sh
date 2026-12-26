#!/bin/bash
###############################################################################
# Drive read failures: a failed read must not take cooling away from a drive.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

declare -i scenario=0
PWM_FILE=""

begin() {
    scenario=$((scenario + 1))
    setup_sandbox
    use_stepped_clock
    echo "45" >"$SANDBOX/cputemp"
    PWM_FILE="$SANDBOX/hwmon/hwmon0/pwm1"
}

finish() {
    echo "  ✓ Scenario ${scenario}: $1"
    stop_daemon
    cleanup_sandbox
}

add_drive() {
    touch "$FAN_CONTROL_DRIVE_DEV_DIR/$1"
    set_temperature "$1" "$2"
}

set_temperature() {
    printf '{"temperature":{"current":%s}}\n' "$2" >"$SANDBOX/smartctl_response_$1"
}

assert_pwm() {
    assert_eq "$(cat "$PWM_FILE")" "$1" "scenario ${scenario}, $2: "
}

# ── One drive: a failed read keeps the last good temperature ────────────────
begin
add_drive sda 57
start_daemon
run_loops 8
assert_pwm 148 "57°C floor before the failure"
touch "$SANDBOX/smartctl_fail_sda"
: >"$SANDBOX/syslog"
run_loops 2
assert_pwm 148 "floor after two failed reads"
if grep -q "SET:" "$SANDBOX/syslog"; then
    fail "a failed drive read changed the fan speed"
fi
assert_contains "$(cat "$SANDBOX/syslog")" "sda read failed; keeping its last good temperature 57°C"
rm "$SANDBOX/smartctl_fail_sda"
set_temperature sda 40
run_loops 1
assert_pwm 0 "a good cool reading replaces the kept temperature"
finish "one failed drive keeps its floor"

# ── Four drives: the hottest drive still counts after it fails ──────────────
begin
add_drive sda 65
add_drive sdb 55
add_drive sdc 44
add_drive sdd 43
start_daemon
run_loops 10
assert_pwm 214 "65°C floor before the failure"
touch "$SANDBOX/smartctl_fail_sda"
run_loops 6
assert_pwm 214 "floor while the hottest drive is unreadable"

# A drive that is gone needs no cooling, so the other drives control the floor.
rm "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 2
assert_pwm 132 "floor after the device node is gone"
finish "the hottest drive counts while unreadable, until its node is gone"

# ── A drive that never gave a reading does not count ────────────────────────
begin
add_drive sda 65
touch "$SANDBOX/smartctl_fail_sda"
start_daemon
run_loops 5
assert_pwm 0 "a drive that was never readable"
rm "$SANDBOX/smartctl_fail_sda"
run_loops 10
assert_pwm 214 "the drive is tried again at each check"
finish "a drive that was never readable is retried and does not count"

# ── Three checks without a reading raise the floor to the safe speed ────────
begin
add_drive sda 44
start_daemon
run_loops 2
assert_pwm 0 "cool drive"
touch "$SANDBOX/smartctl_fail_sda"
run_loops 2
assert_pwm 0 "two failed checks"
run_loops 1
assert_pwm 173 "the full safe speed at the third failed check"
run_loops 8
assert_pwm 173 "safe speed"
assert_eq "$(grep -c "No drive gave a reading in 3 checks" "$SANDBOX/syslog")" "1" "one fail-safe log line: "
rm "$SANDBOX/smartctl_fail_sda"
run_loops 1
assert_pwm 0 "the first good reading ends the safe speed"
touch "$SANDBOX/smartctl_fail_sda"
run_loops 2
assert_pwm 0 "the count starts again after a good reading"
finish "three checks without a reading give the safe speed"

# ── The safe speed is a minimum, not a replacement for a higher floor ───────
begin
add_drive sda 65
start_daemon
run_loops 10
touch "$SANDBOX/smartctl_fail_sda"
run_loops 5
assert_pwm 214 "floor above the safe speed"
finish "the safe speed does not lower a higher floor"

# ── The only drive node disappears ─────────────────────────────────────────
begin
add_drive sda 57
start_daemon
run_loops 8
rm "$FAN_CONTROL_DRIVE_DEV_DIR/sda" "$SANDBOX/smartctl_response_sda"
run_loops 2
assert_pwm 148 "the floor holds until the fail-safe"
run_loops 3
assert_pwm 173 "no device node is left"
finish "a drive that disappears does not stop the fan"

# ── One readable drive is sufficient ───────────────────────────────────────
begin
add_drive sda 44
add_drive sdb 43
start_daemon
touch "$SANDBOX/smartctl_fail_sda"
run_loops 6
assert_pwm 0 "one of two drives is readable"
finish "one failed drive beside a readable drive does not start the fail-safe"

# ── A drive without a sensor must not hold the fans at the safe speed ───────
begin
add_drive sda 0
echo '{"device":{"name":"x"}}' >"$SANDBOX/smartctl_response_sda"
start_daemon
run_loops 8
assert_pwm 0 "only a drive without a sensor"
finish "a drive without a sensor does not start the fail-safe"

echo "  All ${scenario} drive read fail-safe scenarios passed."
