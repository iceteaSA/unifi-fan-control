#!/bin/bash
###############################################################################
# ALPHA can make the reaction slow, but it must not hide a hot CPU.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

begin() {
    setup_sandbox
    use_stepped_clock
    echo "ALPHA=$1" >>"$SANDBOX/config"
    echo "$2" >"$SANDBOX/cputemp"
    start_daemon
}

finish() {
    echo "  ✓ $1"
    stop_daemon
    cleanup_sandbox
}

status_field() {
    sed -n "s/.* $1=\([^ ]*\).*/\1/p" "$FAN_CONTROL_STATUS_FILE"
}

count_log() {
    grep -c "$1" "$SANDBOX/syslog" || true
}

# ── The highest ALPHA: 60 → 80°C must start the fans ────────────────────────
begin 99 60
run_loops 1
echo "80" >"$SANDBOX/cputemp"
run_loops 40
assert_contains "$(cat "$SANDBOX/syslog")" "OFF→ACTIVE (65°C ≥ 65°C)" "ALPHA=99, 40 loops at 80°C: "
[[ "$(cat "$FAN_CONTROL_TEMP_STATE_FILE")" =~ ^[0-9]+$ ]] || fail "the state file must keep an integer"
finish "ALPHA=99 follows a CPU at 80°C"

# ── The smoothed value reaches the reading, up and down ─────────────────────
begin 80 60
for reading in 70 62; do
    echo "$reading" >"$SANDBOX/cputemp"
    run_loops 20
    assert_eq "$(status_field cpu)" "$reading" "ALPHA=80 after 20 loops at ${reading}°C: "
done
finish "ALPHA=80 reaches the reading in both directions"

# ── A reading at MAX_TEMP is an emergency in the same loop ──────────────────
for alpha in 1 20 99; do
    begin "$alpha" 70
    run_loops 1
    echo "84" >"$SANDBOX/cputemp"
    run_loops 1
    assert_eq "$(count_log "→EMERGENCY")" "0" "ALPHA=${alpha} at 84°C: "
    echo "85.0" >"$SANDBOX/cputemp"
    : >"$SANDBOX/syslog"
    run_loops 1
    logs=$(cat "$SANDBOX/syslog")
    assert_contains "$logs" "STATE: →EMERGENCY (85°C ≥ 85°C)" "ALPHA=${alpha}: "
    assert_contains "$logs" "255pwm | Reason: EMERGENCY: Temp 85°C ≥ 85°C" "ALPHA=${alpha}: "
    assert_eq "$(get_pwm)" "255" "ALPHA=${alpha}, first loop at 85°C: "
    assert_eq "$(status_field state) $(status_field cpu)" "EMERGENCY 85" "ALPHA=${alpha}, status line: "

    # The emergency must hold while the reading moves around MAX_TEMP.
    for reading in 84 85 83 86 82 85 84; do
        echo "$reading" >"$SANDBOX/cputemp"
        run_loops 1
        assert_eq "$(status_field state) $(get_pwm)" "EMERGENCY 255" "ALPHA=${alpha} at ${reading}°C: "
    done
    assert_eq "$(count_log "STATE:")" "1" "ALPHA=${alpha}, state changes around MAX_TEMP: "
    finish "ALPHA=${alpha}: 85°C is an emergency in the same loop and does not flutter"
done

# ── A jump of more than 20°C resets the value one time ──────────────────────
begin 99 60
run_loops 1
echo "84" >"$SANDBOX/cputemp"
run_loops 4
assert_eq "$(status_field cpu)" "84" "ALPHA=99 after a jump to 84°C: "
assert_eq "$(count_log "ALERT: Large temp difference")" "1" "resets after one jump: "
finish "A large jump resets the smoothed value one time"

# ── A higher smoothed value stays when the reading falls toward MAX_TEMP ────
begin 80 100
run_loops 1
echo "90" >"$SANDBOX/cputemp"
run_loops 1
assert_eq "$(status_field cpu)" "98" "ALPHA=80 from 100 to 90°C: "
finish "The smoothing continues above MAX_TEMP"
