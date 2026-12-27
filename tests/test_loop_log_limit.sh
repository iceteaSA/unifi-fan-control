#!/bin/bash
###############################################################################
# The lines that can come in each loop have a limit. The unit permits 10,000 lines
# a day, and after that the important lines are lost too.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

count_log() {
    grep -cE "$1" "$SANDBOX/syslog" || true
}

LOOP_TAGS=" (TEMP|CALC|DEADBAND|TAPER|SET):"

# ── A steady temperature below the last speed change ────────────────────────
# At 66°C and at 62°C the speed is 91, so no change resets the comparison.
setup_sandbox
use_stepped_clock
echo "66" >"$SANDBOX/cputemp"
start_daemon
run_loops 4
echo "62" >"$SANDBOX/cputemp"
run_loops 12
before=$(count_log "$LOOP_TAGS")
run_loops 40
lines=$(($(count_log "$LOOP_TAGS") - before))
((lines == 0)) || fail "a steady temperature gave ${lines} lines in 40 loops"
echo "  ✓ A steady temperature gives no line in each loop"
stop_daemon
cleanup_sandbox

# ── A flutter of 2°C, as on a recorder with a changing load ─────────────────
setup_sandbox
use_stepped_clock
echo "66" >"$SANDBOX/cputemp"
start_daemon
run_loops 4
before=$(count_log " (CALC|DEADBAND):")
sets=$(count_log " SET:")
for ((i = 0; i < 40; i++)); do
    echo "$((66 + i % 2 * 2))" >"$SANDBOX/cputemp"
    run_loops 1
done
lines=$(($(count_log " (CALC|DEADBAND):") - before))
((lines == 0)) || fail "a flutter of 2°C gave ${lines} CALC and DEADBAND lines in 40 loops"
(($(count_log " SET:") > sets)) || fail "the speed changes of the flutter are not in the log"
echo "  ✓ A flutter of 2°C logs the speed changes and not their calculation"
stop_daemon
cleanup_sandbox

# ── The limit for each hour ─────────────────────────────────────────────────
# One loop is 15 seconds, so one hour is 240 loops. Each loop moves by 12°C.
setup_sandbox
use_stepped_clock
echo "66" >"$SANDBOX/cputemp"
start_daemon
for ((i = 0; i < 230; i++)); do
    echo "$((66 + i % 2 * 12))" >"$SANDBOX/cputemp"
    run_loops 1
done
assert_eq "$(count_log "$LOOP_TAGS")" "180" "loop lines in the first hour: "
assert_eq "$(count_log "no more lines of this kind for up to 1 hour")" "1" "notes about the limit: "

# The state changes and the regular status line are not in the limit.
status=$(count_log " STATUS:")
echo "95" >"$SANDBOX/cputemp"
run_loops 1
assert_eq "$(count_log "STATE: →EMERGENCY")" "1" "emergency after the limit: "
assert_eq "$(get_pwm)" "255" "speed after the limit: "
run_loops 20
(($(count_log " STATUS:") >= status + 2)) || fail "no STATUS line after the limit"
assert_eq "$(count_log "$LOOP_TAGS")" "180" "loop lines until the next hour: "
echo "72" >"$SANDBOX/cputemp"
run_loops 2
(($(count_log "$LOOP_TAGS") > 180)) || fail "no loop lines in the next hour"
echo "  ✓ At most 180 loop lines in one hour, and the important lines still come"
stop_daemon
cleanup_sandbox

# ── State changes and drive failures have their own limits ───────────────────
setup_sandbox
use_stepped_clock
echo "ALPHA=80" >>"$SANDBOX/config"
echo "66" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":40}}' >"$SANDBOX/smartctl_response"
start_daemon
for ((i = 0; i < 100; i++)); do
    echo "$((66 + i % 2 * 28))" >"$SANDBOX/cputemp"
    if ((i % 2)); then
        echo "FAIL" >"$SANDBOX/smartctl_response"
    else
        echo '{"temperature":{"current":40}}' >"$SANDBOX/smartctl_response"
    fi
    run_loops 1
done
assert_eq "$(count_log " (STATE|ALERT):")" "40" "state lines in one hour: "
lines=$(count_log " (DRIVE: .*(Detected|read)|DETECT: (Controlling|.*excluding))")
assert_eq "$lines" "40" "device lines in one hour: "

# The watch of a user reads this line, so no limit can hide it.
rm -f "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 12
assert_eq "$(count_log "DRIVE: .*/sda is gone for 10 checks")" "1" "a drive that is gone, after the limit: "
echo "  ✓ Repeated trouble has a limit, and a drive that is gone is always logged"
stop_daemon
cleanup_sandbox

# ── Failed writes ───────────────────────────────────────────────────────────
# An error text of bash goes to the journal too, and no limit counts it.
setup_sandbox
use_stepped_clock
echo "66" >"$SANDBOX/cputemp"
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
start_daemon 2>"$SANDBOX/stderr"
run_loops 1
rm "$SANDBOX/hwmon/hwmon0/pwm2"
mkdir "$SANDBOX/hwmon/hwmon0/pwm2" "$SANDBOX/temp_state.tmp"
for temp in 72 78 90 FAIL FAIL FAIL FAIL; do
    echo "$temp" >"$SANDBOX/cputemp"
    run_loops 1
done
(($(count_log "ERROR: Failed to write to PWM device") > 0)) || fail "no write to a fan channel failed"
(($(count_log "ERROR: Failed to write to temporary file") > 0)) || fail "no write of the temperature failed"
assert_eq "$(cat "$SANDBOX/stderr")" "" "error text of bash: "
echo "  ✓ A failed write gives no other text than its log line"
stop_daemon
cleanup_sandbox

# ── A device whose fans are only in the raw device folder ───────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
raw="$SANDBOX/raw_device"
mkdir -p "$raw"
mv "$SANDBOX/hwmon/hwmon0"/pwm* "$raw/"
mv "$SANDBOX/hwmon/hwmon0"/fan*_input "$raw/" 2>/dev/null || true
rm -rf "$SANDBOX/hwmon/hwmon0/device"
ln -s "$raw" "$SANDBOX/hwmon/hwmon0/device"
start_daemon
run_loops 35
assert_eq "$(count_log "falling back to raw device paths")" "1" "lines about the raw device paths: "
echo "  ✓ The search in the raw device folder is logged one time"
