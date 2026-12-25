#!/bin/bash
###############################################################################
# A sensor that answers 0 is broken: readings below 5°C are failed reads.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# ── CPU: 0 and 4 count as failures and reach the sensor fail-safe ───────────
for reading in 0 4.9; do
    setup_sandbox
    use_stepped_clock
    echo "70" >"$SANDBOX/cputemp"
    start_daemon
    run_loops 6
    echo "$reading" >"$SANDBOX/cputemp"
    run_loops 3
    assert_eq "$(get_pwm)" "255" "CPU reading ${reading} three times: "
    assert_contains "$(cat "$SANDBOX/syslog")" "Failed to read temperature (attempt 3)"

    echo "5" >"$SANDBOX/cputemp"
    : >"$SANDBOX/syslog"
    run_loops 1
    if grep -q "Failed to read temperature" "$SANDBOX/syslog"; then
        fail "CPU reading 5 must count as a temperature"
    fi
    echo "  ✓ CPU reading ${reading} counts as a failed read"
    stop_daemon
    cleanup_sandbox
done

# ── CPU: 0 at the start does not become the first smoothed temperature ──────
setup_sandbox
use_stepped_clock
echo "0" >"$SANDBOX/cputemp"
start_daemon
run_loops 2
assert_eq "$(get_pwm)" "255" "CPU reading 0 from the start: "
echo "  ✓ CPU reading 0 from the start forces MAX_PWM"
stop_daemon
cleanup_sandbox

# ── Drives: 0°C is a failed read for SATA and for NVMe (273 K) ──────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/nvme0n1" "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":330}' >"$SANDBOX/nvme_response"
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 8
assert_eq "$(get_pwm)" "148" "floor before the readings of 0: "
echo '{"temperature":273}' >"$SANDBOX/nvme_response"
echo '{"temperature":{"current":0}}' >"$SANDBOX/smartctl_response"
run_loops 2
assert_eq "$(get_pwm)" "148" "floor after the readings of 0: "
logs=$(cat "$SANDBOX/syslog")
assert_contains "$logs" "nvme0n1 read failed" "NVMe 273 K: "
assert_contains "$logs" "sda read failed" "SATA 0°C: "
echo "  ✓ Drive readings of 0°C count as failed reads"
stop_daemon
cleanup_sandbox

# ── A drive that answers 0 for ever does not hold the fans at the safe speed ─
# It also does not hide a real failure of the drive beside it.
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda" "$FAN_CONTROL_DRIVE_DEV_DIR/sdb"
echo '{"temperature":{"current":0}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 8
assert_eq "$(get_pwm)" "0" "drives that answer 0 since the start: "
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response_sdb"
run_loops 8
assert_eq "$(get_pwm)" "0" "a drive that answers 0 beside a cool drive: "
touch "$SANDBOX/smartctl_fail_sdb"
run_loops 12
assert_eq "$(get_pwm)" "173" "the only drive with a sensor fails: "
echo "  ✓ A drive that answers 0 for ever does not count"
stop_daemon
cleanup_sandbox
