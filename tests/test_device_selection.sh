#!/bin/bash
###############################################################################
# A drive outside the list must never get a reader job. A PWM channel outside
# the list must stay as it is, also during the probe and safe-speed writes.
###############################################################################
set -euo pipefail

# shellcheck source=tests/lib/harness.sh
source "$(dirname "$0")/lib/harness.sh"
trap teardown_sandbox EXIT

# A drive outside the list must not start the fans or hide a failed read.
setup_sandbox
use_stepped_clock
drives=$FAN_CONTROL_DRIVE_DEV_DIR
echo DRIVE_TEMP_ENABLED=true >>"$SANDBOX/config"
echo "    DRIVE_TEMP_DEVICES=\"$drives/sdb\"" >>"$SANDBOX/config"
touch "$drives/sda" "$drives/nvme0n1"
echo '{"temperature":{"current":80}}' >"$SANDBOX/smartctl_response"
echo '{"temperature":353}' >"$SANDBOX/nvme_response"
start_daemon
run_loops 1
[[ ! -e "$SANDBOX/drive_calls" ]] || fail "read a drive outside the list"
assert_eq "$(get_pwm)" 0 "before the selected drive appears: "

echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response_sdb"
touch "$drives/sdb"
run_loops 1
assert_eq "$(get_pwm)" 148 "selected drive that appeared late: "
touch "$SANDBOX/smartctl_fail_sdb"
run_loops 3
assert_eq "$(get_pwm)" 173 "no reading from the selected drive in three checks: "
assert_contains "$(cat "$SANDBOX/status")" 'drive_failures=3'
if grep -vF "smartctl -j -a $drives/sdb" "$SANDBOX/drive_calls"; then
    fail "a drive outside the list got a reader job"
fi
cleanup_sandbox
echo "  ✓ Only the selected drive counts for the floor and the fail-safe"

setup_sandbox
use_stepped_clock
drives=$FAN_CONTROL_DRIVE_DEV_DIR
echo DRIVE_TEMP_ENABLED=true >>"$SANDBOX/config"
echo "DRIVE_TEMP_DEVICES=\"$drives/sdb, $drives/nvme0n1, sda, $drives/sda1, $drives/sdb\"" >>"$SANDBOX/config"
touch "$drives/sda" "$drives/sda1" "$drives/sdb" "$drives/nvme0n1"
echo '{"temperature":{"current":80}}' >"$SANDBOX/smartctl_response_sda"
echo '{"temperature":{"current":55}}' >"$SANDBOX/smartctl_response_sdb"
echo '{"temperature":333}' >"$SANDBOX/nvme_response"
start_daemon
run_loops 0
assert_eq "$(get_pwm)" 173 "selected NVMe drive at 60°C: "
assert_eq "$(grep -c '/sdb$' "$SANDBOX/drive_calls")" 1 "duplicate drive read: "
echo '{"temperature":{"current":65}}' >"$SANDBOX/smartctl_response_sdb"
run_loops 1
assert_eq "$(get_pwm)" 214 "selected SATA drive at 65°C: "
grep -q '/sda' "$SANDBOX/drive_calls" && fail "read the unselected SATA drive"
cleanup_sandbox
echo "  ✓ The hottest selected drive sets the floor"

# Only an old config without the new key migrates true to auto.
setup_sandbox
echo DRIVE_TEMP_ENABLED=true >"$SANDBOX/config"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
for _ in 1 2; do
    start_daemon
    wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148
    stop_daemon
done
grep -q '^DRIVE_TEMP_ENABLED=auto' "$SANDBOX/config" || fail "legacy drive mode did not migrate"
assert_eq "$(grep -c 'MIGRATE: DRIVE_TEMP_ENABLED' "$SANDBOX/syslog")" 1 "migration count: "
cleanup_sandbox
echo "  ✓ An old true setting keeps checking all drives across restarts"

for mode in auto false true; do
    setup_sandbox
    use_stepped_clock
    drives=$FAN_CONTROL_DRIVE_DEV_DIR
    echo "DRIVE_TEMP_ENABLED=$mode" >>"$SANDBOX/config"
    if [[ "$mode" == true ]]; then
        echo 'DRIVE_TEMP_DEVICES=""' >>"$SANDBOX/config"
    else
        echo "DRIVE_TEMP_DEVICES=\"$drives/sdb\"" >>"$SANDBOX/config"
    fi
    touch "$drives/sda" "$drives/sdb"
    echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response_sda"
    echo '{"temperature":{"current":45}}' >"$SANDBOX/smartctl_response_sdb"
    start_daemon
    run_loops 1
    if [[ "$mode" == auto ]]; then
        assert_eq "$(get_pwm)" 148 "auto ignores the list: "
    else
        [[ ! -e "$SANDBOX/drive_calls" ]] || fail "unexpected drive read in mode $mode"
    fi
    cleanup_sandbox
done
echo "  ✓ Automatic, disabled and explicitly empty drive selections are distinct"

# The same PWM name can appear on several controllers. A manual list can
# include both class and raw paths, even when one is missing at the start.
setup_sandbox
use_stepped_clock
hwmon="$FAN_CONTROL_HWMON_BASE/hwmon0"
raw="$SANDBOX/raw-device"
mkdir "$raw"
ln -s "$raw" "$hwmon/device"
echo 37 >"$raw/pwm1"
echo 2 >"$raw/pwm1_enable"
echo 38 >"$hwmon/pwm2"
echo 2 >"$hwmon/pwm2_enable"
printf 'FAN_PWM_AUTODETECT=false\r\nFAN_PWM_DEVICE="%s"\r\n  FAN_PWM_DEVICES="%s, %s, %s"\r\n' \
    "$raw/pwm1" "$hwmon/pwm1" "$raw/pwm2" "$hwmon/pwm1" >>"$SANDBOX/config"
echo 90 >"$SANDBOX/cputemp"
start_daemon
run_loops 0
assert_eq "$(get_pwm)" 255 "first channel in an emergency: "
assert_contains "$(cat "$SANDBOX/syslog")" "Controlling 1 fan(s)"
grep -Fq "FAN_PWM_DEVICE=\"$hwmon/pwm1\"" "$SANDBOX/config" || fail "legacy path missing"
echo 0 >"$raw/pwm2"
echo 2 >"$raw/pwm2_enable"
run_loops 10
assert_eq "$(cat "$raw/pwm2_enable")" 1 "periodic detection: "
assert_eq "$(cat "$raw/pwm2")" 255 "late channel in an emergency: "
stop_daemon
for channel in "$hwmon/pwm1" "$raw/pwm2"; do
    assert_eq "$(cat "$channel")" 173 "safe speed after a stop: "
    echo 0 >"$channel"
done
bash "$FAN_CONTROL_SCRIPT" --safe-speed
for channel in "$hwmon/pwm1" "$raw/pwm2"; do
    assert_eq "$(cat "$channel")" 173 "safe speed from ExecStopPost: "
    echo 0 >"$channel"
done
rm "$SANDBOX/bin/ubnt-systool"
status=0
timeout 10 bash "$FAN_CONTROL_SCRIPT" || status=$?
assert_eq "$status" 1 "failed start: "
assert_eq "$(get_pwm)" 173 "first channel after a failed start: "
assert_eq "$(cat "$raw/pwm2")" 173 "second channel after a failed start: "
assert_eq "$(cat "$raw/pwm1")" 37 "unused legacy device: "
assert_eq "$(cat "$hwmon/pwm2")" 38 "unselected class channel: "
assert_eq "$(cat "$raw/pwm1_enable")" 2 "legacy mode: "
assert_eq "$(cat "$hwmon/pwm2_enable")" 2 "unselected class mode: "
cleanup_sandbox
echo "  ✓ The probe, periodic check, emergency and safe speed use the exact PWM paths"

setup_sandbox
hwmon="$FAN_CONTROL_HWMON_BASE/hwmon0"
echo 7 >"$hwmon/pwm1"
echo 2 >"$hwmon/pwm1_enable"
cat >"$SANDBOX/config" <<CONFIG
FAN_PWM_AUTODETECT=false
FAN_PWM_DEVICE="$hwmon/pwm1"
FAN_PWM_DEVICES="pwm1,$hwmon/pwm*,$hwmon/pwm1_enable,$hwmon/pwm8"
CONFIG
status=0
timeout 10 bash "$FAN_CONTROL_SCRIPT" || status=$?
assert_eq "$status" 1 "no usable manual channel: "
assert_contains "$(cat "$SANDBOX/syslog")" "FATAL: No writable PWM devices"
bash "$FAN_CONTROL_SCRIPT" --safe-speed
assert_eq "$(get_pwm)" 7 "a bad list must not select the legacy channel: "
assert_eq "$(cat "$hwmon/pwm1_enable")" 2 "invalid path was written: "
[[ ! -e "$hwmon/pwm8" ]] || fail "created a missing channel"
cleanup_sandbox
echo "  ✓ A manual list never falls back to another channel"

setup_sandbox
hwmon="$FAN_CONTROL_HWMON_BASE/hwmon0"
echo "FAN_PWM_DEVICES=\"$hwmon/pwm8\"" >"$SANDBOX/config"
echo 90 >"$SANDBOX/cputemp"
start_daemon
wait_for_log "STATUS:"
assert_eq "$(get_pwm)" 255 "automatic detection with a saved list: "
echo "  ✓ Automatic detection ignores the manual PWM list"
