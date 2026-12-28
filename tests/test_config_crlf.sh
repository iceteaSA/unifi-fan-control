#!/bin/bash
###############################################################################
# A settings file that was written on Windows ends each line with a carriage
# return. It can also have a byte order mark before the first line, and no line
# end after the last one. The values of the user must reach the daemon and the
# safe-speed command, and after a restart the file must not have the defaults.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

declare -i scenario=0

# A config as a Windows editor writes it: each line ends with a carriage return.
write_windows_config() {
    printf 'MIN_PWM=100\r\nMAX_PWM=200\r\nMIN_TEMP=70\r\nMAX_TEMP=85\r\nHYSTERESIS=5\r\n' \
        >"$FAN_CONTROL_CONFIG_FILE"
}

# ── Scenario 1: the daemon keeps the values on a warm start ───────────────────
scenario=$((scenario + 1))
setup_sandbox
use_stepped_clock
write_windows_config
echo "72" >"$SANDBOX/cputemp" # Above the own MIN_TEMP 70, below the activation 75

start_daemon
run_loops 10

if grep -q "CONFIG: Invalid" "$SANDBOX/syslog"; then
    fail "the daemon corrected values that only carry a carriage return"
fi
assert_contains "$(cat "$SANDBOX/syslog")" "Config: MIN=70°C, MAX=85°C"
assert_eq "$(get_pwm)" "100" "speed from the own MIN_PWM=100 at 72°C: "
assert_eq "$(grep -c $'^MIN_PWM=100\r$' "$FAN_CONTROL_CONFIG_FILE")" "1" "the own line stays in the file: "

stop_daemon
assert_eq "$(get_pwm)" "150" "safe speed, the middle of MIN_PWM=100 and MAX_PWM=200: "
cleanup_sandbox
echo "  ✓ Scenario ${scenario}: Values with Windows line ends reach the daemon"

# ── Scenario 2: the safe-speed command keeps the values ───────────────────────
scenario=$((scenario + 1))
setup_sandbox
write_windows_config
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm1"

status=0
timeout 10 bash "$FAN_CONTROL_SCRIPT" --safe-speed || status=$?
assert_eq "$status" "0" "exit status of --safe-speed: "
assert_eq "$(get_pwm)" "150" "safe speed from MIN_PWM=100 and MAX_PWM=200: "
assert_contains "$(cat "$SANDBOX/syslog")" "Safe speed 150pwm"
cleanup_sandbox
echo "  ✓ Scenario ${scenario}: Values with Windows line ends reach the safe-speed command"

# ── Scenario 3: a byte order mark, and no line end after the last setting ─────
# The first start adds the missing settings to the file, and the second start
# reads the result.
scenario=$((scenario + 1))
setup_sandbox
use_stepped_clock
printf '\xef\xbb\xbfMIN_PWM=100\r\nMAX_PWM=200' >"$FAN_CONTROL_CONFIG_FILE"

for start in 1 2; do
    start_daemon
    run_loops 3
    stop_daemon
    assert_eq "$(get_pwm)" "150" "safe speed from the own values, start ${start}: "
done
if grep -qE 'CONFIG: (Invalid|Missing parameter detected: M(IN|AX)_PWM$)' "$SANDBOX/syslog"; then
    fail "the daemon did not find or did not accept the own values"
fi
assert_eq "$(grep -c '^MAX_PWM=200$' "$FAN_CONTROL_CONFIG_FILE")" "1" "the last own line stays alone: "
assert_eq "$(grep -c '^MIN_TEMP=60 ' "$FAN_CONTROL_CONFIG_FILE")" "1" "the first missing setting is added one time: "
cleanup_sandbox
echo "  ✓ Scenario ${scenario}: A byte order mark and a missing last line end lose no value"

echo "  All ${scenario} Windows line-ending scenarios passed."
