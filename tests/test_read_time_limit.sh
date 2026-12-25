#!/bin/bash
###############################################################################
# Time limits: a hardware tool that hangs must not freeze the control loop.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

declare -i scenario=0
REAL_TIMEOUT=$(command -v timeout)

# Replace a tool by one that hangs on request, before or after a good reply.
make_tool_hang_on_request() {
    local tool="$1"
    mv "$SANDBOX/bin/$tool" "$SANDBOX/bin/$tool.real"
    cat >"$SANDBOX/bin/$tool" <<STUB
#!/usr/bin/env bash
if [[ -e "$SANDBOX/hang_silent_$tool" ]]; then
    exec /bin/sleep 60
fi
"$SANDBOX/bin/$tool.real" "\$@"
status=\$?
if [[ -e "$SANDBOX/hang_$tool" ]]; then
    exec /bin/sleep 60
fi
exit \$status
STUB
    chmod +x "$SANDBOX/bin/$tool"
}

# Record the arguments of timeout and shorten the limit to one second.
install_short_timeout() {
    cat >"$SANDBOX/bin/timeout" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$SANDBOX/timeout_calls"
shift 3
exec "$REAL_TIMEOUT" -k 1 1 "\$@"
STUB
    chmod +x "$SANDBOX/bin/timeout"
}

begin() {
    scenario=$((scenario + 1))
    setup_sandbox
    use_stepped_clock
    touch "$SANDBOX/free_run"
    echo "45" >"$SANDBOX/cputemp"
}

finish() {
    echo "  ✓ Scenario ${scenario}: $1"
    rm -f "$SANDBOX"/hang_*
    stop_daemon
    cleanup_sandbox
}

# ── The real time limit ends a hung drive read ──────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
make_tool_hang_on_request smartctl
start_daemon
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148 10
touch "$SANDBOX/hang_smartctl"
/bin/sleep 1
echo "90" >"$SANDBOX/cputemp"
wait_for_log "sda read failed; keeping its last good temperature 57" 20 ||
    fail "a hung drive read did not count as a failed read"
wait_for_log "→EMERGENCY" 20 || fail "a hung drive read froze the CPU control"
finish "a hung drive read ends after the limit and counts as a failure"

# ── A hung CPU read reaches the sensor fail-safe ────────────────────────────
begin
make_tool_hang_on_request ubnt-systool
install_short_timeout
start_daemon
touch "$SANDBOX/hang_silent_ubnt-systool"
wait_for_log "Failed to read temperature (attempt 3)" 20 || fail "hung CPU reads did not count as failures"
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 255 10
finish "hung CPU reads force MAX_PWM"

# ── Each tool runs under the documented limit ───────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/nvme0n1" "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":330,"wctemp":356}' >"$SANDBOX/nvme_response"
echo '{"temperature":{"current":47}}' >"$SANDBOX/smartctl_response"
install_short_timeout
start_daemon
/bin/sleep 1
calls=$(cat "$SANDBOX/timeout_calls" 2>/dev/null || true)
for call in "ubnt-systool cputemp" "smartctl -j -a" "nvme smart-log" "nvme id-ctrl"; do
    assert_contains "$calls" "^-k 2 10 ${call}" "time limit of ${call}: "
done
limited=$(grep -cE '^-k 2 10 (nvme|smartctl)' <<<"$calls" || true)
made=$(wc -l <"$SANDBOX/drive_calls")
if ((made > limited + 1)); then
    fail "${made} drive calls, but only ${limited} had a time limit"
fi
finish "each hardware tool runs under timeout -k 2 10"

# ── Without the timeout command the reads still work ────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
mkdir "$SANDBOX/no-timeout"
for tool in awk basename bash cat cp date dirname env flock grep mkdir mv readlink rm sed sleep wc; do
    ln -s "$(PATH="${PATH#"$SANDBOX/bin:"}" command -v "$tool")" "$SANDBOX/no-timeout/$tool"
done
saved_path=$PATH
export PATH="$SANDBOX/bin:$SANDBOX/no-timeout"
start_daemon
export PATH="$saved_path"
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148 10
assert_eq "$(grep -c 'timeout command not found' "$SANDBOX/syslog" || true)" "1" "missing timeout is logged one time: "
finish "a missing timeout command is logged and the reads continue"

echo "  All ${scenario} time limit scenarios passed."
