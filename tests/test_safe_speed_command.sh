#!/bin/bash
###############################################################################
# A daemon that dies without its EXIT trap leaves the fans as they are. systemd
# then runs `fan-control.sh --safe-speed`, which must set the safe speed.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

begin() {
    setup_sandbox
    echo "45" >"$SANDBOX/cputemp"
    PWM1="$SANDBOX/hwmon/hwmon0/pwm1"
}

# End the daemon with a signal, by default without its trap. Its last sleep holds the lock for a moment;
# systemd ends such children before it runs ExecStopPost.
kill_daemon() {
    kill -"${1:-KILL}" "$DAEMON_PID"
    DAEMON_STATUS=0
    wait "$DAEMON_PID" 2>/dev/null || DAEMON_STATUS=$?
    DAEMON_PID=""
    for ((i = 0; i < 100; i++)); do
        flock -n "$SANDBOX/pid" true && break
        /bin/sleep 0.05
    done
    # A signal between the two parts of a write leaves an empty file. In sysfs, a file
    # keeps its value.
    for pwm_file in "$SANDBOX"/hwmon/hwmon*/pwm[1-9] "$SANDBOX"/raw-device/pwm[1-9]; do
        [[ ! -f "$pwm_file" || -s "$pwm_file" ]] || echo 0 >"$pwm_file"
    done
    : >"$SANDBOX/syslog"
}

# Run the command. It must end with status 0 and change only PWM files.
run_safe_speed() {
    local status=0
    local changed

    touch "$SANDBOX/reference"
    find "$SANDBOX" -exec touch -h -t 200001010000 {} +
    touch -t 200101010000 "$SANDBOX/reference"
    timeout 10 bash "$FAN_CONTROL_SCRIPT" --safe-speed || status=$?
    assert_eq "$status" "0" "exit status of --safe-speed: "
    changed=$(find "$SANDBOX" -newer "$SANDBOX/reference" ! -name syslog ! -name stderr ! -name 'pwm[1-9]*')
    assert_eq "$changed" "" "files that --safe-speed changed: "
}

# ── Detected channels ───────────────────────────────────────────────────────
begin
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
start_daemon
wait_for_log "STATUS:" 10
wait_for_file_value "$PWM1" 0 10
kill_daemon
assert_eq "$(get_pwm)" "0" "PWM after SIGKILL: "
echo 2 >"${PWM1}_enable"
rm "$SANDBOX/bin/ubnt-systool"
run_safe_speed
assert_eq "$(get_pwm)" "173" "pwm1: "
assert_eq "$(read_pwm "$SANDBOX/hwmon/hwmon0/pwm2")" "173" "pwm2: "
assert_eq "$(cat "${PWM1}_enable")" "1" "mode of pwm1: "
assert_eq "$(cat "$SANDBOX/syslog")" \
    "-t fan-control SET: Safe speed 173pwm after the end of the daemon: ${PWM1} (was 0pwm) $SANDBOX/hwmon/hwmon0/pwm2 (was 0pwm)" "log: "
: >"$SANDBOX/syslog"
run_safe_speed
assert_eq "$(get_pwm)" "173" "PWM after the second run: "
assert_eq "$(cat "$SANDBOX/syslog")" "" "log of the second run: "
cleanup_sandbox
echo "  ✓ After SIGKILL, detected channels get the safe speed with one log line"

# ── An abort ────────────────────────────────────────────────────────────────
# bash runs the EXIT trap for a SIGABRT from outside, but not always when it aborts
# itself. The test restores what such an abort leaves: the PWM and the PID file.
begin
ulimit -c 0
start_daemon
wait_for_log "STATUS:" 10
wait_for_file_value "$PWM1" 0 10
kill_daemon ABRT
assert_eq "$DAEMON_STATUS" "134" "exit status of the daemon after SIGABRT: "
echo 0 >"$PWM1"
echo 1234 >"$SANDBOX/pid"
run_safe_speed
assert_eq "$(get_pwm)" "173" "PWM after an abort: "
cleanup_sandbox
echo "  ✓ After an abort that left the fans off, the command sets the safe speed"

# ── A configured channel and configured limits ──────────────────────────────
begin
echo 7 >"$SANDBOX/hwmon/hwmon0/pwm2"
printf 'MIN_PWM=100\nMAX_PWM=200\nFAN_PWM_AUTODETECT=false\nFAN_PWM_DEVICE="%s"\n' "$PWM1" >"$SANDBOX/config"
start_daemon
wait_for_log "STATUS:" 10
kill_daemon
assert_eq "$(get_pwm)" "0" "configured channel after SIGKILL: "
run_safe_speed
assert_eq "$(get_pwm)" "150" "configured channel: "
assert_eq "$(cat "$SANDBOX/hwmon/hwmon0/pwm2")" "7" "channel that is not configured: "

# A normal stop gives the same speed, so the command after it has nothing to report.
start_daemon
wait_for_log "STATUS:" 10
stop_daemon
assert_eq "$(get_pwm)" "150" "PWM after a normal stop: "
: >"$SANDBOX/syslog"
run_safe_speed
assert_eq "$(get_pwm)" "150" "PWM after a normal stop and the command: "
assert_eq "$(cat "$SANDBOX/syslog")" "" "log after a normal stop: "
cleanup_sandbox
echo "  ✓ The command uses the configured channel and limits, as a normal stop does"

# ── Raw device channels ─────────────────────────────────────────────────────
begin
rm "$PWM1"
mkdir "$SANDBOX/raw-device"
ln -s "$SANDBOX/raw-device" "$SANDBOX/hwmon/hwmon0/device"
echo 0 >"$SANDBOX/raw-device/pwm1"
start_daemon
wait_for_log "STATUS:" 10
kill_daemon
assert_eq "$(read_pwm "$SANDBOX/raw-device/pwm1")" "0" "raw channel after SIGKILL: "
run_safe_speed
assert_eq "$(read_pwm "$SANDBOX/raw-device/pwm1")" "173" "raw channel: "
cleanup_sandbox
echo "  ✓ After SIGKILL, a raw device channel gets the safe speed"

# ── Configs without usable values ───────────────────────────────────────────
for config in "" "MIN_PWM=999" "MIN_PWM=abc" "MAX_PWM=50" "MIN_PWM='"; do
    begin
    [[ -z "$config" ]] || echo "$config" >"$SANDBOX/config"
    run_safe_speed
    assert_eq "$(get_pwm)" "173" "PWM with the config '${config}': "
    cleanup_sandbox
done
echo "  ✓ A missing or invalid config gives the default safe speed and stays as it is"

# ── A driver that rounds the value, and a channel that refuses it ───────────
begin
rm "$PWM1"
ln -s /dev/null "$PWM1" # Never reads back the written value
run_safe_speed
assert_eq "$(cat "$SANDBOX/syslog")" "" "log for a value that the write does not change: "
mkdir "$SANDBOX/hwmon/hwmon0/pwm2"
run_safe_speed
assert_eq "$(cat "$SANDBOX/syslog")" \
    "-t fan-control SET: Safe speed 173pwm after the end of the daemon: $SANDBOX/hwmon/hwmon0/pwm2 (write failed)" "log: "
cleanup_sandbox
echo "  ✓ A rounded value is not reported, and a refused write is"

# ── The instance lock ───────────────────────────────────────────────────────
begin
use_stepped_clock
start_daemon
run_loops 1
: >"$SANDBOX/syslog"
run_safe_speed
assert_eq "$(get_pwm)" "0" "PWM while a daemon runs: "
assert_eq "$(cat "$SANDBOX/syslog")" "" "log while a daemon runs: "
pid_file_valid || fail "the PID file does not hold the PID of the daemon"
stop_daemon
cleanup_sandbox
echo "  ✓ While a daemon runs, the command writes nothing"

begin
echo 1234 >"$SANDBOX/pid"
printf '#!/usr/bin/env bash\necho "flock: error" >&2\nexit 71\n' >"$SANDBOX/bin/flock"
chmod +x "$SANDBOX/bin/flock"
run_safe_speed 2>"$SANDBOX/stderr"
assert_eq "$(get_pwm)" "173" "PWM without a check of the lock: "
assert_eq "$(cat "$SANDBOX/stderr")" "" "error text: "
cleanup_sandbox
echo "  ✓ Without a check of the lock, the command writes"

# ── Arguments and the unit ──────────────────────────────────────────────────
begin
for arguments in "--unknown" "--safe-speed extra" "start"; do
    status=0
    # shellcheck disable=SC2086
    timeout 10 bash "$FAN_CONTROL_SCRIPT" $arguments 2>"$SANDBOX/stderr" || status=$?
    assert_eq "$status" "2" "exit status with '${arguments}': "
    assert_eq "$(cat "$SANDBOX/stderr")" "Usage: ${FAN_CONTROL_SCRIPT##*/} [--safe-speed]" "usage: "
done
[[ ! -e "$SANDBOX/config" && ! -e "$SANDBOX/pid" ]] || fail "an unknown argument started a daemon"
assert_contains "$(cat "$REPO_ROOT/fan-control.service")" \
    "^ExecStopPost=/data/fan-control/fan-control.sh --safe-speed$"
echo "  ✓ An unknown argument gives the usage, and the unit has the command"
