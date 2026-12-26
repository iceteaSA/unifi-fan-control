#!/bin/bash
###############################################################################
# A good CPU reading must count although the smoothing calculation fails.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

status_field() {
    sed -n "s/.* $1=\([^ ]*\).*/\1/p" "$FAN_CONTROL_STATUS_FILE"
}

# An awk that fails, one that gives no output, and one that gives no number.
for awk_body in 'exit 127' 'exit 0' 'echo "nan nan"'; do
    setup_sandbox
    use_stepped_clock
    echo "60" >"$SANDBOX/cputemp"
    start_daemon
    run_loops 1
    printf '#!/bin/bash\n%s\n' "$awk_body" >"$SANDBOX/bin/awk"
    chmod +x "$SANDBOX/bin/awk"

    echo "78.9" >"$SANDBOX/cputemp"
    run_loops 1
    assert_eq "$(status_field cpu)" "78" "awk '${awk_body}' at 78.9°C: "
    assert_contains "$(cat "$SANDBOX/syslog")" "OFF→ACTIVE (78°C" "awk '${awk_body}': "
    echo "90" >"$SANDBOX/cputemp"
    run_loops 1
    assert_eq "$(status_field state) $(status_field cpu) $(get_pwm)" "EMERGENCY 90 255" "awk '${awk_body}' at 90°C: "

    if grep -q "Large temp difference" "$SANDBOX/syslog"; then
        fail "awk '${awk_body}': the failed result was used as a temperature"
    fi

    # The calculation starts again from the last reading.
    rm "$SANDBOX/bin/awk"
    echo "80" >"$SANDBOX/cputemp"
    run_loops 1
    assert_eq "$(status_field cpu)" "82" "the calculation works again: "
    echo "  ✓ awk '${awk_body}': the CPU reading replaces the smoothed value"
    stop_daemon
    cleanup_sandbox
done

# ── The start value 50 does not count when the first good reading is higher ─
setup_sandbox
use_stepped_clock
echo "ALPHA=99" >>"$SANDBOX/config"
echo "FAIL" >"$SANDBOX/cputemp"
start_daemon
run_loops 0
assert_eq "$(status_field cpu)" "none" "no reading since the start: "
echo "69" >"$SANDBOX/cputemp"
run_loops 1
assert_eq "$(status_field cpu)" "69" "first good reading: "
assert_contains "$(cat "$SANDBOX/syslog")" "OFF→ACTIVE (69°C"
echo "  ✓ The first good reading replaces the start value"
stop_daemon
cleanup_sandbox
