#!/bin/bash
###############################################################################
# smartctl exit status: only bits 0 and 1 mean that there is no reading.
# The higher bits report faults in the drive logs beside a good temperature.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# 124 is bits 2 to 6 together, and also the exit status of timeout.
declare -A expected=(
    [0]=accepted [1]=refused [2]=refused [4]=accepted
    [64]=accepted [66]=refused [124]=accepted [192]=accepted
)
declare -A device_status=()

setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"

letters=(a b c d e f g h)
index=0
for status in "${!expected[@]}"; do
    device="sd${letters[$index]}"
    index=$((index + 1))
    device_status[$status]=$device
    touch "$FAN_CONTROL_DRIVE_DEV_DIR/$device"
    echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response_${device}"
    echo "$status" >"$SANDBOX/smartctl_exit_${device}"
done

start_daemon
run_loops 1
logs=$(cat "$SANDBOX/syslog")
for status in 0 1 2 4 64 66 124 192; do
    device=${device_status[$status]}
    if [[ "${expected[$status]}" == accepted ]]; then
        assert_contains "$logs" "Detected .*/${device} via smartctl | Temp=44°C" "exit status ${status} with a good temperature: "
    else
        assert_contains "$logs" "/${device} read failed" "exit status ${status} must be refused: "
    fi
    echo "  ✓ Exit status ${status} is ${expected[$status]}"
done

# A log fault that appears later must not freeze the temperature of the drive.
device=${device_status[0]}
echo 64 >"$SANDBOX/smartctl_exit_${device}"
echo '{"temperature":{"current":57}}' >"$SANDBOX/smartctl_response_${device}"
run_loops 8
assert_eq "$(get_pwm)" "148" "floor from a drive that starts to end with 64: "
echo "  ✓ A drive that starts to end with 64 still controls the floor"

# A good exit status does not make a reply without a temperature a reading.
echo '{"device":{"name":"x"}}' >"$SANDBOX/smartctl_response_${device}"
run_loops 1
assert_contains "$(cat "$SANDBOX/syslog")" "/${device} read failed" "reply without a temperature: "
echo "  ✓ A reply without a temperature is refused"

stop_daemon
cleanup_sandbox
