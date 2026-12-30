#!/bin/bash
###############################################################################
# No speed goes below the wanted one for more than a second. UniFi's own fan control
# on a UNVR writes its value each 5 seconds: a 255 of the daemon was 210 for 10 of 15
# seconds, and a 107 was about 70. A higher value of that program stays, for the air.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# Each second of the pause between two loops gives one line with the fan speed.
# The other program writes the value in the file "other" at each fifth second. Without
# that file, it does nothing. The file "writes" has the time of the last write.
use_second_program() {
    mv "$SANDBOX/bin/sleep" "$SANDBOX/bin/sleep.step"
    : >"$SANDBOX/seconds"
    cat >"$SANDBOX/bin/sleep" <<STUB
#!/usr/bin/env bash
if [[ "\$1" != 2 && "\$1" != 0.05 ]]; then
    for ((second = 0; second < \$1; second++)); do
        if [[ -e "$SANDBOX/other" ]] && ((\$(wc -l <"$SANDBOX/seconds") % 5 == 4)); then
            cat "$SANDBOX/other" >"$SANDBOX/hwmon/hwmon0/pwm1"
        fi
        cat "$SANDBOX/hwmon/hwmon0/pwm1" >>"$SANDBOX/seconds"
        stat -c %y "$SANDBOX/hwmon/hwmon0/pwm1" >>"$SANDBOX/writes"
    done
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

# Count the seconds of the next 4 loops in which the speed is not the given one.
count_other_seconds() {
    local before
    before=$(wc -l <"$SANDBOX/seconds")
    run_loops 4
    tail -n +"$((before + 1))" "$SANDBOX/seconds" | grep -vc "^$1\$" || true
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

# ── A normal speed, set by a drive ──────────────────────────────────────────
echo '{"temperature":{"current":52}}' >"$SANDBOX/smartctl_response"
run_loops 8
wanted=$(sed -n 's/.* pwm=\([0-9]*\).*/\1/p' "$FAN_CONTROL_STATUS_FILE")
assert_eq "$wanted" "107" "speed for a drive at 52 °C: "
: >"$SANDBOX/writes"
run_loops 4
writes=$(sort -u "$SANDBOX/writes" | wc -l)
((writes >= 4 && writes <= 5)) || fail "${writes} writes in 4 loops without a second program"
echo "  ✓ Without a second program, each loop writes one time"

echo 70 >"$SANDBOX/other"
low=$(count_other_seconds "$wanted")
((low >= 11 && low <= 13)) || fail "a normal speed was lower in ${low} of 60 seconds"
echo "  ✓ A normal speed holds: too low in ${low} of 60 seconds"

echo 210 >"$SANDBOX/other"
more=$(count_other_seconds "$wanted")
((more >= 40)) || fail "the higher speed of the other program stayed for only ${more} of 60 seconds"
echo "  ✓ A higher speed of the other program stays until the next loop: ${more} of 60 seconds"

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
    low=$(count_other_seconds 255)
    lengths=$(awk 'NR > 1 { print $1 - last } { last = $1 }' "$SANDBOX/loop_starts" | sort -u)
    assert_eq "$lengths" "15" "seconds from loop to loop, reason ${reason}: "
    ((low <= 13)) || fail "${reason}: the speed was too low in ${low} of 60 seconds"
    # The value in the file can be correct although the chip did not get it.
    mv "$SANDBOX/other" "$SANDBOX/other.off"
    : >"$SANDBOX/writes"
    run_loops 4
    writes=$(sort -u "$SANDBOX/writes" | wc -l)
    mv "$SANDBOX/other.off" "$SANDBOX/other"
    ((writes >= 55)) || fail "${reason}: only ${writes} writes in 60 seconds at full speed"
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
