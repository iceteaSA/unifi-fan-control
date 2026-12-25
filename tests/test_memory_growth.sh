#!/bin/bash
###############################################################################
# The daemon runs for months, so the memory must not grow with the loops.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

WARM_UP_LOOPS=60
MEASURED_LOOPS=300
MAX_GROWTH_KB=150 # A loss of 240 bytes for each read gives more than 300

memory_kb() {
    awk '/^VmRSS:/ { print $2 }' "/proc/$DAEMON_PID/status"
}

wait_for_loops() {
    local count="$1"
    local elapsed=0
    while (($(wc -l <"$SANDBOX/ticks") < count)); do
        ((elapsed < 1800)) || fail "${count} loops took more than 180s"
        /bin/sleep 0.1
        elapsed=$((elapsed + 1))
    done
}

setup_sandbox
use_stepped_clock
touch "$SANDBOX/free_run"
echo "45" >"$SANDBOX/cputemp"
for device in sda sdb sdc sdd; do
    touch "$FAN_CONTROL_DRIVE_DEV_DIR/$device"
done
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"

start_daemon
wait_for_loops "$WARM_UP_LOOPS"
before=$(memory_kb)
wait_for_loops "$((WARM_UP_LOOPS + MEASURED_LOOPS))"
growth=$(($(memory_kb) - before))
((growth <= MAX_GROWTH_KB)) || fail "the memory grew by ${growth} KB in ${MEASURED_LOOPS} loops"
echo "  ✓ The memory grew by ${growth} KB in ${MEASURED_LOOPS} loops"
stop_daemon
cleanup_sandbox
