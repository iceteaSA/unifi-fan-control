#!/bin/bash
###############################################################################
# Each channel must be in manual mode before the daemon writes a speed. In the
# automatic mode, lm63 refuses a write, and adt7475 accepts it without an effect.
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
    PWM1="$SANDBOX/hwmon/hwmon0/pwm1"
}

finish() {
    echo "  ✓ Scenario ${scenario}: $1"
    stop_daemon
    cleanup_sandbox
}

mode_log_count() {
    grep -c "DETECT: .*_enable was" "$SANDBOX/syslog" || true
}

# ── Detected channels, also after a change while the daemon runs ────────────
begin
use_stepped_clock
echo 2 >"${PWM1}_enable"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
echo 1 >"$SANDBOX/hwmon/hwmon0/pwm2_enable"
start_daemon
run_loops 1
assert_eq "$(cat "${PWM1}_enable")" "1" "pwm1 mode after the start: "
assert_contains "$(cat "$SANDBOX/syslog")" "DETECT: ${PWM1}_enable was 2, set to 1"
assert_eq "$(mode_log_count)" "1" "log lines for one changed channel: "
echo 2 >"${PWM1}_enable"
run_loops 11
assert_eq "$(cat "${PWM1}_enable")" "1" "pwm1 mode after the periodic detection: "
assert_eq "$(mode_log_count)" "2" "log lines after the second change: "
finish "detected channels go to manual mode, with one log line for each change"

# ── A configured device ─────────────────────────────────────────────────────
begin
echo 2 >"${PWM1}_enable"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
echo 2 >"$SANDBOX/hwmon/hwmon0/pwm2_enable"
printf 'FAN_PWM_AUTODETECT=false\nFAN_PWM_DEVICE="%s"\n' "$PWM1" >"$SANDBOX/config"
start_daemon
wait_for_log "STATUS:" 10
assert_eq "$(cat "${PWM1}_enable")" "1" "mode of the configured channel: "
assert_eq "$(cat "$SANDBOX/hwmon/hwmon0/pwm2_enable")" "2" "mode of a channel that the daemon does not control: "
finish "only the configured channel goes to manual mode"

# ── A stop after the mode changed ───────────────────────────────────────────
begin
start_daemon
wait_for_log "STATUS:" 10
if [[ -e "${PWM1}_enable" ]]; then
    fail "the daemon created a mode file that the driver does not have"
fi
echo 2 >"${PWM1}_enable"
stop_daemon
assert_eq "$(cat "${PWM1}_enable")" "1" "mode after a stop: "
assert_eq "$(get_pwm)" "$SAFE_PWM" "PWM after a stop: "
finish "a stop sets manual mode for the safe speed"

# ── A failed start before the detection ─────────────────────────────────────
begin
echo 2 >"${PWM1}_enable"
rm "$SANDBOX/bin/ubnt-systool"
status=0
timeout 20 bash "$FAN_CONTROL_SCRIPT" || status=$?
assert_eq "$status" "1" "exit status: "
assert_eq "$(cat "${PWM1}_enable")" "1" "mode after a failed start: "
assert_eq "$(get_pwm)" "$SAFE_PWM" "PWM after a failed start: "
finish "a failed start sets manual mode for the safe speed"
