#!/bin/bash
###############################################################################
# Reader jobs: a hardware tool that does not come back must not stop the loop.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"

declare -i scenario=0

# Replace a tool by one that hangs while a request file exists.
#   hang_TOOL    no reply
#   child_TOOL   a good reply, but a child keeps the output open
make_tool_hang_on_request() {
    local tool="$1"
    mv "$SANDBOX/bin/$tool" "$SANDBOX/bin/$tool.real"
    cat >"$SANDBOX/bin/$tool" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$SANDBOX/starts_$tool"
while [[ -e "$SANDBOX/hang_$tool" ]]; do
    /bin/sleep 0.1
done
if [[ -e "$SANDBOX/child_$tool" ]]; then
    /bin/sleep 47 &
    echo "\$!" >>"$SANDBOX/children"
fi
exec "$SANDBOX/bin/$tool.real" "\$@"
STUB
    chmod +x "$SANDBOX/bin/$tool"
}

# A process that is stuck in the kernel does not react to SIGKILL. The daemon
# gets this function in place of its kill builtin, so no signal has an effect.
make_readers_unkillable() {
    # shellcheck disable=SC2317
    kill() {
        [[ "$1" == "-0" ]] || return 0
        builtin kill "$@"
    }
    export -f kill
}

begin() {
    scenario=$((scenario + 1))
    setup_sandbox
    use_stepped_clock
    touch "$SANDBOX/free_run"
    echo "45" >"$SANDBOX/cputemp"
}

cleanup_scenario() {
    # The fake kill also blocks the harness from stopping the daemon. Let the
    # simulated readers return before the harness waits for the daemon to stop.
    unset -f kill
    if [[ -d "$SANDBOX" ]]; then
        rm -f "$SANDBOX"/hang_* "$SANDBOX"/child_*
    fi
    cleanup_sandbox
}

teardown_reader_test() {
    local status=$?
    cleanup_scenario
    exit "$status"
}
trap teardown_reader_test EXIT

finish() {
    cleanup_scenario
    echo "  ✓ Scenario ${scenario}: $1"
}

# The daemon ends the child of a good read. Its next read fails while the child is
# still there. On a device, a minute is between two reads of a drive, but here only
# some milliseconds. Without this wait, a busy test host gives a failed read.
wait_for_end_of_children() {
    local pid try
    while read -r pid; do
        for ((try = 0; try < 200; try++)); do
            kill -0 "$pid" 2>/dev/null || continue 2
            /bin/sleep 0.05
        done
        fail "the child ${pid} of a tool is still there after 10s"
    done <"$SANDBOX/children"
}

count_starts() {
    wc -l <"$SANDBOX/starts_$1"
}

# The log has no line for each failure, but each loop writes the count to the status
# line. Sets CPU_FAILURES.
wait_for_cpu_failures() {
    local try
    for ((try = 0; try < 100; try++)); do
        CPU_FAILURES=$(sed -n 's/.* cpu_failures=\([0-9]*\).*/\1/p' "$FAN_CONTROL_STATUS_FILE")
        ((${CPU_FAILURES:-0} >= $1)) && return
        /bin/sleep 0.1
    done
    fail "the CPU failure count is '${CPU_FAILURES}' after 10s, expected at least $1"
}

# ── Four hung drives use one common limit, and the CPU control continues ───
begin
for device in sda sdb sdc sdd; do
    touch "$FAN_CONTROL_DRIVE_DEV_DIR/$device"
done
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
make_tool_hang_on_request smartctl
start_daemon
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148 10
started=$SECONDS
touch "$SANDBOX/hang_smartctl"
echo "90" >"$SANDBOX/cputemp"
wait_for_log "sdd read failed; keeping its last good temperature 57" 45
elapsed=$((SECONDS - started))
((elapsed <= 15)) || fail "the loop waited ${elapsed}s for four hung drives"
wait_for_log "→EMERGENCY" 40 || fail "hung drive reads froze the CPU control"
finish "four hung drives delay the loop by one common limit"

# ── A child of the tool keeps the output open ───────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
make_tool_hang_on_request smartctl
rm "$SANDBOX/free_run" # Only run_loops starts a loop
start_daemon
run_loops 0
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148 10
touch "$SANDBOX/child_smartctl"
for loop in {1..8}; do
    ((loop != 4)) || echo "90" >"$SANDBOX/cputemp"
    run_loops 1 || fail "a child that keeps the output open stopped the loop"
    wait_for_end_of_children
done
(($(wc -l <"$SANDBOX/children") >= 8)) || fail "not each read had a child"
wait_for_log "→EMERGENCY" 1 || fail "a child that keeps the output open froze the CPU control"
if grep -q "read failed" "$SANDBOX/syslog"; then
    fail "a good reply with a remaining child counted as a failed read"
fi
finish "a child that keeps the output open does not stop the loop"

# ── A drive reader that cannot be killed ────────────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
make_tool_hang_on_request smartctl
make_readers_unkillable
start_daemon
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148 10
touch "$SANDBOX/hang_smartctl"
wait_for_log "sda read failed" 20
starts=$(count_starts smartctl)
echo "90" >"$SANDBOX/cputemp"
wait_for_log "→EMERGENCY" 5 || fail "a stuck reader delayed the CPU control again"
wait_for_log "No drive gave a reading in 3 checks" 5
assert_eq "$(count_starts smartctl)" "$starts" "readers that start beside a stuck reader: "
rm "$SANDBOX/hang_smartctl"
wait_for_log "sda read recovered" 10 || fail "the drive did not recover after the stuck reader ended"
finish "a stuck drive reader stays the only one, and the drive recovers after it"

# ── A CPU reader that cannot be killed, then a restart ──────────────────────
begin
make_tool_hang_on_request ubnt-systool
make_readers_unkillable
start_daemon
touch "$SANDBOX/hang_ubnt-systool"
wait_for_log "Failed to read temperature (attempt 3)" 30 || fail "a stuck CPU read did not count as failures"
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 255 10
wait_for_cpu_failures 9
starts=$(count_starts ubnt-systool)
wait_for_cpu_failures $((CPU_FAILURES + 3)) # At least 12, from a newer status line
assert_eq "$(count_starts ubnt-systool)" "$starts" "CPU readers that start beside a stuck reader: "
builtin kill -KILL "$DAEMON_PID"
wait "$DAEMON_PID" 2>/dev/null || true
/bin/sleep 0.5
: >"$SANDBOX/syslog"
start_daemon
/bin/sleep 1
if grep -q "Another instance" "$SANDBOX/syslog"; then
    fail "the stuck reader of the old daemon held the instance lock"
fi
finish "a stuck CPU reader forces MAX_PWM and does not hold the instance lock"

# ── The limit does not need the timeout command ─────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response"
cat >"$SANDBOX/bin/timeout" <<'STUB'
#!/usr/bin/env bash
echo "timeout: unrecognized option: k" >&2
exit 1
STUB
chmod +x "$SANDBOX/bin/timeout"
start_daemon
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 148 10
finish "a timeout command without -k does not affect the reads"

# ── The second tool of an NVMe drive has its own time ───────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/nvme0n1"
echo '{"temperature":{"current":74}}' >"$SANDBOX/smartctl_response"
make_tool_hang_on_request nvme
touch "$SANDBOX/hang_nvme"
mv "$SANDBOX/bin/smartctl" "$SANDBOX/bin/smartctl.real"
printf '#!/usr/bin/env bash\n/bin/sleep 0.2\nexec "%s" "$@"\n' "$SANDBOX/bin/smartctl.real" >"$SANDBOX/bin/smartctl"
chmod +x "$SANDBOX/bin/smartctl"
start_daemon
wait_for_log "Detected .*nvme0n1 via smartctl | Temp=74°C" 25 || fail "smartctl got no time after a hung nvme"
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 255 10
finish "smartctl reads an NVMe drive after nvme hung"

echo "  All ${scenario} reader scenarios passed."
