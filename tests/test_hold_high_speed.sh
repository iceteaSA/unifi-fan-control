#!/bin/bash
###############################################################################
# A high speed holds against a second program. UniFi's own fan control on a UNVR
# writes its value each 5 seconds: a 255 of the daemon was 210 for 10 of 15 seconds.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# Each second of the pause between two loops gives one line with the fan speed.
# The other program writes 210 at each fifth second.
use_second_program() {
    mv "$SANDBOX/bin/sleep" "$SANDBOX/bin/sleep.step"
    : >"$SANDBOX/seconds"
    : >"$SANDBOX/pauses"
    cat >"$SANDBOX/bin/sleep" <<STUB
#!/usr/bin/env bash
if [[ "\$1" != 2 && "\$1" != 0.05 ]]; then
    for ((second = 0; second < \$1; second++)); do
        if ((\$(wc -l <"$SANDBOX/seconds") % 5 == 4)); then
            echo 210 >"$SANDBOX/hwmon/hwmon0/pwm1"
        fi
        cat "$SANDBOX/hwmon/hwmon0/pwm1" >>"$SANDBOX/seconds"
    done
    echo "\$1" >>"$SANDBOX/pauses"
fi
exec "$SANDBOX/bin/sleep.step" "\$@"
STUB
    chmod +x "$SANDBOX/bin/sleep"

    # Each loop reads the CPU one time. The line is the second in which it did so.
    mv "$SANDBOX/bin/ubnt-systool" "$SANDBOX/bin/ubnt-systool.real"
    cat >"$SANDBOX/bin/ubnt-systool" <<STUB
#!/usr/bin/env bash
wc -l <"$SANDBOX/seconds" >>"$SANDBOX/loop_starts"
exec "$SANDBOX/bin/ubnt-systool.real" "\$@"
STUB
    chmod +x "$SANDBOX/bin/ubnt-systool"
}

# Count the seconds of the next 4 loops in which the speed is below 255.
count_low_seconds() {
    local before
    before=$(wc -l <"$SANDBOX/seconds")
    run_loops 4
    tail -n +"$((before + 1))" "$SANDBOX/seconds" | grep -vc '^255$' || true
}

# Without this, a reason could use the full speed of the reason before it.
cool_down() {
    local try
    echo "66" >"$SANDBOX/cputemp"
    echo '{"temperature":{"current":40}}' >"$SANDBOX/smartctl_response"
    for ((try = 0; try < 40; try++)); do
        run_loops 1
        (($(sed -n 's/.* pwm=\([0-9]*\).*/\1/p' "$FAN_CONTROL_STATUS_FILE") > 173)) || return 0
    done
    fail "the speed stayed high after the reason ended"
}

setup_sandbox
use_stepped_clock
use_second_program
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":40}}' >"$SANDBOX/smartctl_response"
echo "66" >"$SANDBOX/cputemp"
start_daemon
run_loops 2

# ── A normal speed costs one process for each loop, as before ───────────────
: >"$SANDBOX/pauses"
run_loops 4
assert_eq "$(sort -u "$SANDBOX/pauses")" "15" "pauses at a normal speed: "
echo "  ✓ A normal speed is written one time for each loop"

# ── Each reason for full speed ──────────────────────────────────────────────
# 4 loops are 60 seconds, and the other program writes in 12 of them.
for reason in emergency failsafe drive; do
    cool_down
    case $reason in
        emergency) echo "90" >"$SANDBOX/cputemp" ;;
        failsafe) echo "FAIL" >"$SANDBOX/cputemp" ;;
        drive) echo '{"temperature":{"current":75}}' >"$SANDBOX/smartctl_response" ;;
    esac
    run_loops 4
    : >"$SANDBOX/loop_starts"
    low=$(count_low_seconds)
    lengths=$(awk 'NR > 1 { print $1 - last } { last = $1 }' "$SANDBOX/loop_starts" | sort -u)
    assert_eq "$lengths" "15" "seconds from loop to loop, reason ${reason}: "
    ((low <= 13)) || fail "${reason}: the speed was too low in ${low} of 60 seconds"
    echo "  ✓ Full speed holds, reason ${reason}: too low in ${low} of 60 seconds"
done

# ── A stop during the pause ─────────────────────────────────────────────────
touch "$SANDBOX/free_run"
status=0
kill -TERM "$DAEMON_PID"
wait "$DAEMON_PID" 2>/dev/null || status=$?
DAEMON_PID=""
assert_eq "$status" "143" "exit status of a stop at full speed: "
assert_eq "$(get_pwm)" "173" "safe speed after a stop at full speed: "
echo "  ✓ A stop at full speed leaves the safe speed"
