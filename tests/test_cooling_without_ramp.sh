#!/bin/bash
###############################################################################
# The ramp limit is only for noise. It must not delay an emergency or the drive
# floor, and the SET line must give the correct reason.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

begin() {
    setup_sandbox
    use_stepped_clock
    echo "MAX_PWM_STEP=$1" >>"$SANDBOX/config"
    echo "$2" >"$SANDBOX/cputemp"
}

finish() {
    echo "  ✓ $1"
    stop_daemon
    cleanup_sandbox
}

assert_last_set() {
    assert_eq "$(grep "SET:" "$SANDBOX/syslog" | tail -n 1)" "-t fan-control SET: $1" "$2: "
}

# ── An emergency from the ACTIVE state, and the way down after it ───────────
begin 1 66
start_daemon
run_loops 2
assert_eq "$(get_pwm)" "91" "steady CPU at 66°C: "
echo "92" >"$SANDBOX/cputemp"
run_loops 1
assert_contains "$(cat "$SANDBOX/syslog")" "STATE: →EMERGENCY"
assert_last_set "91→255pwm | Reason: EMERGENCY: Temp 87°C ≥ 85°C" "first write of an emergency"
assert_eq "$(get_pwm)" "255" "first loop of an emergency: "
echo "66" >"$SANDBOX/cputemp"
run_loops 1
assert_contains "$(cat "$SANDBOX/syslog")" "EMERGENCY→ACTIVE"
assert_last_set "255→254pwm | Reason: Ramp-down limited: 255→254pwm" "first step down"
finish "An emergency gives MAX_PWM in one write, and the way down has a ramp"

# ── An emergency at the start ───────────────────────────────────────────────
begin 1 90
start_daemon
assert_eq "$(grep -m 1 "SET:" "$SANDBOX/syslog")" \
    "-t fan-control SET: -1→255pwm | Reason: EMERGENCY: Temp 90°C ≥ 85°C" "first write at 90°C: "
finish "A start at 90°C writes MAX_PWM first"

# With these limits, the fans start at 95°C, which is above MAX_TEMP.
begin 25 82
printf 'MIN_TEMP=80\nMAX_TEMP=80\nHYSTERESIS=15\n' >>"$SANDBOX/config"
start_daemon
assert_eq "$(grep -m 1 "SET:" "$SANDBOX/syslog")" \
    "-t fan-control SET: -1→255pwm | Reason: EMERGENCY: Temp 82°C ≥ 80°C" "first write in the OFF state: "
finish "A start above MAX_TEMP in the OFF state writes MAX_PWM first"

# ── A write that succeeds late, after the temperature went below MAX_TEMP ───
begin 25 66
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
start_daemon
run_loops 1
rm "$SANDBOX/hwmon/hwmon0/pwm2"
mkdir "$SANDBOX/hwmon/hwmon0/pwm2"
echo "92" >"$SANDBOX/cputemp"
run_loops 1
echo "83" >"$SANDBOX/cputemp"
run_loops 3
rmdir "$SANDBOX/hwmon/hwmon0/pwm2"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
run_loops 1
assert_last_set "91→255pwm | Reason: EMERGENCY: Temp 83°C > 80°C" "late write in EMERGENCY"
finish "The reason is EMERGENCY until the state ends"

# ── The CPU curve keeps its ramp ────────────────────────────────────────────
begin 5 45
start_daemon
echo "66" >"$SANDBOX/cputemp"
run_loops 2
assert_last_set "0→91pwm | Reason: Normal operation" "start of the fan"
echo "82" >"$SANDBOX/cputemp"
run_loops 1
assert_last_set "91→96pwm | Reason: Ramp-up limited: 91→96pwm" "first step up"
run_loops 1
assert_eq "$(get_pwm)" "101" "second step up: "
finish "The CPU curve goes up with a ramp"

# ── The drive floor ─────────────────────────────────────────────────────────
begin 1 45
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 1
assert_eq "$(get_pwm)" "0" "cool drive and cool CPU: "
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
run_loops 1
assert_last_set "0→148pwm | Reason: Drive temperature floor: 57°C" "hot drive in the OFF state"
touch "$SANDBOX/smartctl_fail"
run_loops 2
assert_eq "$(get_pwm)" "148" "two failed drive checks: "
run_loops 1
assert_last_set "148→173pwm | Reason: Drive read fail-safe" "third failed drive check"
finish "The drive floor and the safe speed apply in full in one loop"

# ── A floor above the safe speed while the drive reads fail ─────────────────
begin 25 45
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":65}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 1
touch "$SANDBOX/smartctl_fail"
echo "92" >"$SANDBOX/cputemp"
run_loops 4
assert_eq "$(get_pwm)" "255" "emergency beside failed drive reads: "
echo "62" >"$SANDBOX/cputemp"
run_loops 1
assert_last_set "255→230pwm | Reason: Ramp-down limited: 255→230pwm" "way down above the floor"
run_loops 1
assert_last_set "230→214pwm | Reason: Drive temperature floor: 65°C" "way down to the floor"
finish "The reason is the temperature when it gives a higher floor than the safe speed"
