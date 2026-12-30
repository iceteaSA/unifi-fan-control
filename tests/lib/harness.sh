#!/bin/bash
###############################################################################
# Test harness for fan-control.sh — sandboxed, no root, no device needed.
# Source this file from every test script.
#
# Usage:
#   source "$(dirname "$0")/lib/harness.sh"
#   setup_sandbox
#   trap teardown_sandbox EXIT
#   start_daemon
#   ... assertions ...
#   # For multi-scenario tests, call cleanup_sandbox between scenarios
#   # (cleanup_sandbox removes the daemon + tmp dir and returns;
#   #  teardown_sandbox is the EXIT-trap handler that exits with the saved code).
###############################################################################

set -euo pipefail

# ── Paths ────────────────────────────────────────────────────────────────────
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FAN_CONTROL_SCRIPT="${FAN_CONTROL_SCRIPT:-$REPO_ROOT/fan-control.sh}"

# ── Sandbox ──────────────────────────────────────────────────────────────────
# All state lives here.  Created by setup_sandbox, destroyed by teardown_sandbox.
SANDBOX=""
DAEMON_PID=""

setup_sandbox() {
    SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/fanctl-test.XXXXXX")
    export SANDBOX

    # Override all device paths to point into the sandbox
    export FAN_CONTROL_CONFIG_FILE="$SANDBOX/config"
    export FAN_CONTROL_TEMP_STATE_FILE="$SANDBOX/temp_state"
    export FAN_CONTROL_PID_FILE="$SANDBOX/pid"
    export FAN_CONTROL_OPTIMAL_PWM_FILE="$SANDBOX/optimal_pwm"
    export FAN_CONTROL_HWMON_BASE="$SANDBOX/hwmon"
    export FAN_CONTROL_VERSION_FILE="$SANDBOX/VERSION"
    export FAN_CONTROL_DRIVE_DEV_DIR="$SANDBOX/drives"
    export FAN_CONTROL_STATUS_FILE="$SANDBOX/status"
    export FAN_CONTROL_READ_DIR="$SANDBOX/read"
    unset FAN_CONTROL_UPTIME_FILE # Only use_stepped_clock replaces the uptime

    mkdir -p "$FAN_CONTROL_DRIVE_DEV_DIR"

    # Build fake hwmon tree — one device with one PWM channel
    local hwmon_dir="$SANDBOX/hwmon/hwmon0"
    mkdir -p "$hwmon_dir"
    echo 0 >"$hwmon_dir/pwm1"
    echo 3000 >"$hwmon_dir/fan1_input" # RPM — fan spinning by default
    echo "fake-driver" >"$hwmon_dir/name"

    # Create stub bin directory PREPENDED to PATH
    mkdir -p "$SANDBOX/bin"
    local real_sleep_path
    real_sleep_path=$(command -v sleep)
    export PATH="$SANDBOX/bin:$PATH"

    # Stub: ubnt-systool — reads $SANDBOX/cputemp; exits 1 on missing or FAIL
    cat >"$SANDBOX/bin/ubnt-systool" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" != "cputemp" ]]; then
    echo "unknown arg: $*" >&2
    exit 1
fi
cputemp_file="${SANDBOX:-/tmp}/cputemp"
if [[ ! -f "$cputemp_file" ]]; then
    exit 1
fi
val=$(cat "$cputemp_file" 2>/dev/null || true)
if [[ -z "$val" || "$val" == "FAIL" ]]; then
    exit 1
fi
echo "$val"
STUB
    chmod +x "$SANDBOX/bin/ubnt-systool"

    # Stub: logger — appends arguments to $SANDBOX/syslog
    cat >"$SANDBOX/bin/logger" <<'STUB'
#!/usr/bin/env bash
echo "$@" >> "${SANDBOX:-/tmp}/syslog"
STUB
    chmod +x "$SANDBOX/bin/logger"

    # Stubs: drive tools select per-device fixtures and failures when requested.
    cat >"$SANDBOX/bin/nvme" <<'STUB'
#!/usr/bin/env bash
echo "nvme $*" >> "${SANDBOX:-/tmp}/drive_calls"
device="${!#}"
device_name="${device##*/}"
if [[ -f "${SANDBOX:-/tmp}/nvme_fail" || -f "${SANDBOX:-/tmp}/nvme_fail_${device_name}" ]]; then
    exit 1
fi
response_file="${SANDBOX:-/tmp}/nvme_response_${device_name}"
if [[ ! -f "$response_file" ]]; then
    response_file="${SANDBOX:-/tmp}/nvme_response"
fi
[[ -f "$response_file" ]] || exit 1
cat "$response_file"
STUB
    chmod +x "$SANDBOX/bin/nvme"

    cat >"$SANDBOX/bin/smartctl" <<'STUB'
#!/usr/bin/env bash
echo "smartctl $*" >> "${SANDBOX:-/tmp}/drive_calls"
device="${!#}"
device_name="${device##*/}"
if [[ -f "${SANDBOX:-/tmp}/smartctl_standby_${device_name}" ]]; then
    echo "Device is in STANDBY mode, exit(2)" >&2
    exit 2
fi
if [[ -f "${SANDBOX:-/tmp}/smartctl_fail" || -f "${SANDBOX:-/tmp}/smartctl_fail_${device_name}" ]]; then
    exit 1
fi
response_file="${SANDBOX:-/tmp}/smartctl_response_${device_name}"
if [[ ! -f "$response_file" ]]; then
    response_file="${SANDBOX:-/tmp}/smartctl_response"
fi
[[ -f "$response_file" ]] || exit 1
cat "$response_file"
exit_file="${SANDBOX:-/tmp}/smartctl_exit_${device_name}"
if [[ -f "$exit_file" ]]; then
    exit "$(cat "$exit_file")"
fi
STUB
    chmod +x "$SANDBOX/bin/smartctl"

    # Stub: sleep — accelerates daemon loop by sleeping 0.05s
    # The pause between two loops has steps of one second.
    cat >"$SANDBOX/bin/sleep" <<STUB
#!/usr/bin/env bash
[[ "\$1" != "1" ]] || exec "$real_sleep_path" 0.003
exec "$real_sleep_path" 0.05
STUB
    chmod +x "$SANDBOX/bin/sleep"

    # Create the cputemp control file (tests write temperatures here)
    echo "50" >"$SANDBOX/cputemp"

    # Clean syslog
    : >"$SANDBOX/syslog"
}

# Replace the clock and the loop sleep, so that a test controls each loop and
# each drive check. Call after setup_sandbox and before start_daemon.
# One loop adds CHECK_INTERVAL to the clock and to the uptime. With DRIVE_CHECK_INTERVAL=15, each
# loop after the first one does one drive check.
use_stepped_clock() {
    local real_date_path
    local real_sleep_path
    real_date_path=$(command -v date)
    real_sleep_path=$(PATH="${PATH#"$SANDBOX/bin:"}" command -v sleep)

    echo 1000000 >"$SANDBOX/clock"
    echo "5000.00 0.00" >"$SANDBOX/uptime"
    export FAN_CONTROL_UPTIME_FILE="$SANDBOX/uptime"
    echo 0 >"$SANDBOX/steps"
    : >"$SANDBOX/ticks"
    cat >>"$SANDBOX/config" <<'CONFIG'
CHECK_INTERVAL=15
DRIVE_CHECK_INTERVAL=15
CONFIG

    cat >"$SANDBOX/bin/date" <<STUB
#!/usr/bin/env bash
if [[ "\$*" == "+%s" ]]; then
    exec cat "$SANDBOX/clock"
fi
exec "$real_date_path" "\$@"
STUB
    chmod +x "$SANDBOX/bin/date"

    # The two-second sleep is the PWM probe at startup, not a loop.
    cat >"$SANDBOX/bin/sleep" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "2" || "\$1" == "0.05" ]]; then
    exec "$real_sleep_path" 0.05
fi
# The pause has steps of one second. The last step is the loop.
seconds=\$1
if [[ "\$1" == "1" ]]; then
    seconds=\$(sed -n 's/^CHECK_INTERVAL=\([0-9]*\).*/\1/p' "\$FAN_CONTROL_CONFIG_FILE" 2>/dev/null | tail -n 1)
    [[ -d "$SANDBOX" ]] || exit 0
    seconds=\${seconds:-15} # A test can remove the config while the daemon runs
    echo step >>"$SANDBOX/pause_steps"
    ((\$(wc -l <"$SANDBOX/pause_steps") >= seconds)) || exit 0
    : >"$SANDBOX/pause_steps"
fi
echo \$((\$(cat "$SANDBOX/clock") + seconds)) >"$SANDBOX/clock"
read -r uptime _ <"$SANDBOX/uptime"
echo "\$((\${uptime%%.*} + seconds)).00 0.00" >"$SANDBOX/uptime"
echo tick >>"$SANDBOX/ticks"
while [[ -d "$SANDBOX" && ! -e "$SANDBOX/free_run" ]] &&
    ((\$(wc -l <"$SANDBOX/ticks") > \$(cat "$SANDBOX/steps"))); do
    "$real_sleep_path" 0.02
done
STUB
    chmod +x "$SANDBOX/bin/sleep"
}

# Wait until the daemon completed its first loop and then the given number of
# additional loops.
run_loops() {
    local count="$1"
    local target
    local elapsed=0
    target=$(($(cat "$SANDBOX/steps") + count))
    # The sleep stub can read this file at any moment, so it must never be empty.
    echo "$target" >"$SANDBOX/steps.tmp"
    mv -f "$SANDBOX/steps.tmp" "$SANDBOX/steps"
    while (($(wc -l <"$SANDBOX/ticks") < target + 1)); do
        if ((elapsed >= 600)); then
            echo "TIMEOUT: run_loops ${count} after 30s" >&2
            cat "$SANDBOX/syslog" >&2
            return 1
        fi
        /bin/sleep 0.05
        elapsed=$((elapsed + 1))
    done
}

# Kill daemon + remove sandbox tmp dir.  Returns (does not exit) so multi-scenario
# test files can call it between scenarios without terminating the test.
cleanup_sandbox() {
    if [[ -n "${DAEMON_PID:-}" ]]; then
        kill "$DAEMON_PID" 2>/dev/null || true
        touch "$SANDBOX/free_run"
        wait "$DAEMON_PID" 2>/dev/null || true
    fi
    DAEMON_PID=""
    if [[ -n "${SANDBOX:-}" && -d "$SANDBOX" ]]; then
        rm -rf "$SANDBOX"
    fi
    SANDBOX=""
}

# EXIT-trap handler: clean up and exit with the saved exit code.
teardown_sandbox() {
    local ret=$?
    cleanup_sandbox
    exit $ret
}

# ── Daemon lifecycle ─────────────────────────────────────────────────────────
start_daemon() {
    # shellcheck disable=SC2086
    bash "$FAN_CONTROL_SCRIPT" &
    DAEMON_PID=$!
    # Give the daemon a moment to bootstrap and enter the main loop. A busy test host
    # needs more time, and some tests stop the start before the loop.
    /bin/sleep 0.5
    local tries
    for ((tries = 0; tries < 50; tries++)); do
        if grep -q "STATUS:" "$SANDBOX/syslog" 2>/dev/null || ! daemon_alive; then
            break
        fi
        /bin/sleep 0.1
    done
}

stop_daemon() {
    if [[ -n "${DAEMON_PID:-}" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
        kill -TERM "$DAEMON_PID" 2>/dev/null || true
        touch "$SANDBOX/free_run"
        wait "$DAEMON_PID" 2>/dev/null || true
    fi
    DAEMON_PID=""
}

# ── Wait helpers ─────────────────────────────────────────────────────────────
# Poll syslog until a grep pattern matches or timeout expires
wait_for_log() {
    local pattern="$1"
    local timeout_s="${2:-10}"
    local elapsed=0
    while ((elapsed < timeout_s * 10)); do
        if grep -q "$pattern" "$SANDBOX/syslog" 2>/dev/null; then
            return 0
        fi
        /bin/sleep 0.1
        elapsed=$((elapsed + 1))
    done
    echo "TIMEOUT: wait_for_log '${pattern}' after ${timeout_s}s" >&2
    echo "--- syslog contents ---" >&2
    cat "$SANDBOX/syslog" >&2
    return 1
}

# Poll a file until its content equals the expected value or timeout expires
wait_for_file_value() {
    local file="$1"
    local expected="$2"
    local timeout_s="${3:-15}"
    local elapsed=0
    while ((elapsed < timeout_s * 10)); do
        local val
        val=$(cat "$file" 2>/dev/null || echo "")
        if [[ "$val" == "$expected" ]]; then
            return 0
        fi
        /bin/sleep 0.1
        elapsed=$((elapsed + 1))
    done
    local actual
    actual=$(cat "$file" 2>/dev/null || echo "<unreadable>")
    echo "TIMEOUT: wait_for_file_value '${file}' expected='${expected}' got='${actual}' after ${timeout_s}s" >&2
    return 1
}

# Poll a file until its value is greater than expected, or timeout
wait_for_file_gt() {
    local file="$1"
    local expected="$2"
    local timeout_s="${3:-15}"
    local elapsed=0
    while ((elapsed < timeout_s * 10)); do
        local val
        val=$(cat "$file" 2>/dev/null || echo "0")
        if ((val > expected)); then
            return 0
        fi
        /bin/sleep 0.1
        elapsed=$((elapsed + 1))
    done
    local actual
    actual=$(cat "$file" 2>/dev/null || echo "<unreadable>")
    echo "TIMEOUT: wait_for_file_gt '${file}' expected >${expected} got='${actual}' after ${timeout_s}s" >&2
    return 1
}

# ── Assertions ───────────────────────────────────────────────────────────────
assert_eq() {
    local got="$1"
    local expected="$2"
    local msg="${3:-}"
    if [[ "$got" != "$expected" ]]; then
        echo "FAIL: ${msg}expected '${expected}', got '${got}'" >&2
        exit 1
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-}"
    if ! grep -q "$needle" <<<"$haystack"; then
        echo "FAIL: ${msg}expected to contain '${needle}'" >&2
        echo "--- haystack ---" >&2
        echo "$haystack" >&2
        exit 1
    fi
}

fail() {
    local msg="$1"
    echo "FAIL: $msg" >&2
    exit 1
}

# ── Helpers ──────────────────────────────────────────────────────────────────
# Read a PWM file. The daemon writes with `>`, which empties the file first, so a
# read at that moment gives no text. The real files in /sys do not have this gap.
read_pwm() {
    local value="" try
    for ((try = 0; try < 50; try++)); do
        value=$(cat "$1" 2>/dev/null || echo "0")
        [[ -z "$value" ]] || break
        /bin/sleep 0.02
    done
    echo "$value"
}

# Get the current PWM value from pwm1
get_pwm() {
    read_pwm "$SANDBOX/hwmon/hwmon0/pwm1"
}

# Check if the daemon process is still alive
daemon_alive() {
    if [[ -n "${DAEMON_PID:-}" ]]; then
        kill -0 "$DAEMON_PID" 2>/dev/null
    else
        return 1
    fi
}

# Check if PID file exists and contains the daemon's PID
pid_file_valid() {
    local pid_file="${FAN_CONTROL_PID_FILE:-$SANDBOX/pid}"
    [[ -f "$pid_file" ]] && [[ "$(cat "$pid_file" 2>/dev/null)" == "${DAEMON_PID:-}" ]]
}
