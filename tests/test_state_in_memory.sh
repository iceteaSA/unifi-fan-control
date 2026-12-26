#!/bin/bash
###############################################################################
# The saved temperature is in memory, next to the output of the reader jobs, and
# the loop does not write to the folder of the config, which is flash storage.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

begin() {
    setup_sandbox
    use_stepped_clock
    mkdir "$SANDBOX/data"
    mv "$SANDBOX/config" "$SANDBOX/data/config"
    export FAN_CONTROL_CONFIG_FILE="$SANDBOX/data/config"
    export FAN_CONTROL_OPTIMAL_PWM_FILE="$SANDBOX/data/optimal_pwm"
    STATE_FILE="$FAN_CONTROL_READ_DIR/temp_state"
    echo "50" >"$SANDBOX/cputemp"
}

restart_daemon() {
    rm "$SANDBOX/free_run"
    echo 0 >"$SANDBOX/steps"
    : >"$SANDBOX/ticks"
    : >"$SANDBOX/syslog"
    start_daemon
    run_loops 0
}

# ── The default path ────────────────────────────────────────────────────────
begin
unset FAN_CONTROL_TEMP_STATE_FILE
echo "58" >"$SANDBOX/data/temp_state"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/nvme0n1"
echo '{"temperature": 313}' >"$SANDBOX/nvme_response"
start_daemon
run_loops 0
[[ ! -e "$SANDBOX/data/temp_state" ]] || fail "the old state file stays in the data folder"
assert_contains "$(cat "$SANDBOX/syslog")" "INIT: No saved temp, using raw=50°C"
assert_eq "$(stat -c %a "$FAN_CONTROL_READ_DIR")" "700" "mode of the folder: "

find "$SANDBOX/data" -exec touch -t 200001010000 {} +
touch -t 200101010000 "$SANDBOX/reference"
echo "56" >"$SANDBOX/cputemp"
run_loops 4
assert_eq "$(cat "$STATE_FILE")" "56" "saved temperature after the drive and CPU reads: "
assert_contains "$(cat "$SANDBOX/syslog")" "DRIVE: Detected"
assert_eq "$(find "$SANDBOX/data" -newer "$SANDBOX/reference")" "" "writes of the loop to the data folder: "
echo "  ✓ The loop saves the temperature in memory and does not write to the data folder"

# ── A restart keeps the value, and a reboot does not ────────────────────────
stop_daemon
restart_daemon
assert_contains "$(cat "$SANDBOX/syslog")" "INIT: Loaded saved temp=56°C"
stop_daemon
rm -r "$FAN_CONTROL_READ_DIR"
echo "062.7" >"$SANDBOX/cputemp"
restart_daemon
assert_contains "$(cat "$SANDBOX/syslog")" "INIT: No saved temp, using raw=62°C"
echo "50" >"$SANDBOX/cputemp"
run_loops 4
assert_eq "$(cat "$STATE_FILE")" "50" "saved temperature after a reboot: "
stop_daemon
cleanup_sandbox
echo "  ✓ A restart finds the value, and a start after a reboot uses the first reading"

# ── A configured path ───────────────────────────────────────────────────────
begin
echo "58" >"$SANDBOX/data/temp_state"
export FAN_CONTROL_TEMP_STATE_FILE="$SANDBOX/own/temp_state"
echo "0" >"$SANDBOX/cputemp"
start_daemon
run_loops 0
assert_contains "$(cat "$SANDBOX/syslog")" "INIT: No saved temp, using raw=50°C"
echo "56" >"$SANDBOX/cputemp"
run_loops 4
assert_eq "$(cat "$SANDBOX/data/temp_state")" "58" "file that the daemon does not own: "
assert_eq "$(cat "$SANDBOX/own/temp_state")" "56" "saved temperature at the configured path: "
stop_daemon
cleanup_sandbox
echo "  ✓ With a configured path, the daemon removes no file"

# ── A folder in memory that cannot be created ───────────────────────────────
begin
unset FAN_CONTROL_TEMP_STATE_FILE
: >"$SANDBOX/blocker"
export FAN_CONTROL_READ_DIR="$SANDBOX/blocker/read"
start_daemon
run_loops 4 || fail "the daemon does not run without its folder in memory"
assert_contains "$(cat "$SANDBOX/syslog")" "ALERT: Sensor fail-safe active"
assert_eq "$(get_pwm)" "255" "PWM without the folder: "
stop_daemon
cleanup_sandbox
echo "  ✓ Without the folder, the daemon runs and the fail-safe sets MAX_PWM"
