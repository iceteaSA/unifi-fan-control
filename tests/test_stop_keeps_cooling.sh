#!/bin/bash
###############################################################################
# A stop or a failed start must leave the fans at the safe speed.
# Nothing else cools the device while the daemon does not run.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

declare -i scenario=0
SAFE_PWM=173 # The middle between the defaults MIN_PWM=91 and MAX_PWM=255

begin() {
    scenario=$((scenario + 1))
    setup_sandbox
    echo "45" >"$SANDBOX/cputemp"
}

finish() {
    echo "  ✓ Scenario ${scenario}: $1"
    stop_daemon
    cleanup_sandbox
}

assert_fatal_start() {
    local expected_log="$1"
    local status=0
    timeout 20 bash "$FAN_CONTROL_SCRIPT" || status=$?
    assert_eq "$status" "1" "scenario ${scenario}, exit status: "
    assert_contains "$(cat "$SANDBOX/syslog")" "FATAL: ${expected_log}"
}

# ── A stop leaves each controlled channel at the safe speed ─────────────────
begin
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
start_daemon
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 0 10
stop_daemon
assert_eq "$(get_pwm)" "$SAFE_PWM" "pwm1 after a stop: "
assert_eq "$(cat "$SANDBOX/hwmon/hwmon0/pwm2")" "$SAFE_PWM" "pwm2 after a stop: "
finish "a stop from the OFF state leaves the fans at the safe speed"

# ── The safe speed follows the configured limits ────────────────────────────
begin
printf 'MIN_PWM=100\nMAX_PWM=200\n' >"$SANDBOX/config"
start_daemon
wait_for_log "STATUS:" 10
stop_daemon
assert_eq "$(get_pwm)" "150" "PWM after a stop with MIN_PWM=100 and MAX_PWM=200: "
finish "the safe speed is the middle between MIN_PWM and MAX_PWM"

# ── With a configured device, other channels stay alone ─────────────────────
begin
echo 7 >"$SANDBOX/hwmon/hwmon0/pwm2"
printf 'FAN_PWM_AUTODETECT=false\nFAN_PWM_DEVICE="%s"\n' "$SANDBOX/hwmon/hwmon0/pwm1" >"$SANDBOX/config"
start_daemon
wait_for_log "STATUS:" 10
stop_daemon
assert_eq "$(get_pwm)" "$SAFE_PWM" "configured channel after a stop: "
assert_eq "$(cat "$SANDBOX/hwmon/hwmon0/pwm2")" "7" "channel that the daemon does not control: "
: >"$SANDBOX/syslog"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm1"
rm "$SANDBOX/bin/ubnt-systool"
assert_fatal_start "ubnt-systool command not found"
assert_eq "$(get_pwm)" "$SAFE_PWM" "configured channel after a failed start: "
assert_eq "$(cat "$SANDBOX/hwmon/hwmon0/pwm2")" "7" "other channel after a failed start: "
finish "only the configured channel gets the safe speed"

# ── A missing ubnt-systool, class-level PWM files ───────────────────────────
begin
rm "$SANDBOX/bin/ubnt-systool"
assert_fatal_start "ubnt-systool command not found"
assert_eq "$(get_pwm)" "$SAFE_PWM" "class-level PWM after a failed start: "
finish "a start without ubnt-systool leaves a class-level fan at the safe speed"

# ── A missing ubnt-systool, PWM files only at the raw device path ───────────
begin
rm "$SANDBOX/bin/ubnt-systool" "$SANDBOX/hwmon/hwmon0/pwm1"
mkdir "$SANDBOX/raw-device"
ln -s "$SANDBOX/raw-device" "$SANDBOX/hwmon/hwmon0/device"
echo 0 >"$SANDBOX/raw-device/pwm1"
assert_fatal_start "ubnt-systool command not found"
assert_eq "$(cat "$SANDBOX/raw-device/pwm1")" "$SAFE_PWM" "raw device PWM after a failed start: "
finish "a start without ubnt-systool leaves a raw-device fan at the safe speed"

# ── A config directory that cannot be created ───────────────────────────────
begin
: >"$SANDBOX/blocker"
export FAN_CONTROL_CONFIG_FILE="$SANDBOX/blocker/config"
assert_fatal_start "Failed to create config directory"
assert_eq "$(get_pwm)" "$SAFE_PWM" "PWM after a failed config creation: "
finish "a failed config creation leaves the fan at the safe speed"

# ── A state directory that cannot be created, after the PWM detection ───────
begin
: >"$SANDBOX/blocker"
export FAN_CONTROL_TEMP_STATE_FILE="$SANDBOX/blocker/temp_state"
assert_fatal_start "Failed to create required directories"
assert_eq "$(get_pwm)" "$SAFE_PWM" "PWM after a failed state directory: "
finish "a failed state directory leaves the fan at the safe speed"

# ── A second instance does not slow the fans of the first instance ──────────
begin
echo "90" >"$SANDBOX/cputemp"
start_daemon
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 255 15
timeout 20 bash "$FAN_CONTROL_SCRIPT" || true
assert_contains "$(cat "$SANDBOX/syslog")" "Another instance"
assert_eq "$(get_pwm)" "255" "PWM in EMERGENCY after a second instance exits: "
finish "a second instance does not lower the fan speed"

# ── A stop during the start ─────────────────────────────────────────────────
# The start waits in a stub, so that the signal comes at a known step: first
# before the config exists, then in the PWM probe after the detection. The last step
# is the first one again, with a second signal while the cleanup reads the PWM mode.
for step in config probe config-twice; do
    begin
    if [[ "$step" == config-twice ]]; then
        echo 0 >"$SANDBOX/hwmon/hwmon0/pwm1"
        echo 2 >"$SANDBOX/hwmon/hwmon0/pwm1_enable"
        real_cat=$(command -v cat)
        cat >"$SANDBOX/bin/cat" <<STUB
#!/usr/bin/env bash
if [[ "\$*" == *_enable ]]; then
    kill -TERM "\$("$real_cat" "$FAN_CONTROL_PID_FILE")"
    touch "$SANDBOX/second_signal"
    /bin/sleep 0.2
fi
exec "$real_cat" "\$@"
STUB
        chmod +x "$SANDBOX/bin/cat"
    fi
    if [[ "$step" != probe ]]; then
        mv "$SANDBOX/bin/logger" "$SANDBOX/bin/logger.real"
        cat >"$SANDBOX/bin/logger" <<STUB
#!/usr/bin/env bash
touch "$SANDBOX/waiting"
while [[ -d "$SANDBOX" && ! -e "$SANDBOX/go" ]]; do /bin/sleep 0.05; done
exec "$SANDBOX/bin/logger.real" "\$@"
STUB
        chmod +x "$SANDBOX/bin/logger"
    else
        cat >"$SANDBOX/bin/sleep" <<STUB
#!/usr/bin/env bash
touch "$SANDBOX/waiting"
while [[ -d "$SANDBOX" && ! -e "$SANDBOX/go" ]]; do /bin/sleep 0.05; done
STUB
    fi
    start_daemon
    for ((i = 0; i < 100; i++)); do
        [[ -e "$SANDBOX/waiting" ]] && break
        /bin/sleep 0.05
    done
    [[ -e "$SANDBOX/waiting" ]] || fail "the start did not reach the step ${step}"
    kill -TERM "$DAEMON_PID"
    touch "$SANDBOX/go"
    status=0
    wait "$DAEMON_PID" 2>/dev/null || status=$?
    DAEMON_PID=""
    assert_eq "$status" "143" "exit status after TERM in step ${step}: "
    assert_eq "$(get_pwm)" "$SAFE_PWM" "PWM after TERM in step ${step}: "
    [[ "$step" != config-twice || -e "$SANDBOX/second_signal" ]] || fail "no second signal was sent"
    finish "a stop in the start step ${step} leaves the fan at the safe speed"
done

echo "  All ${scenario} stop and failed start scenarios passed."
