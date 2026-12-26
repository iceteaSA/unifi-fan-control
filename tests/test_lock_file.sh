#!/bin/bash
###############################################################################
# Only a lock that a different process holds can stop the start. Without a usable
# lock file, the daemon must still cool the device.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

assert_control_without_lock() {
    use_stepped_clock
    echo "75" >"$SANDBOX/cputemp"
    start_daemon 2>"$SANDBOX/stderr"
    run_loops 3 || fail "$1: the daemon does not run"
    assert_eq "$(grep -c "WARNING: No instance lock" "$SANDBOX/syslog" || true)" "1" "$1, WARNING lines: "
    assert_eq "$(grep -c "ALERT: Another instance" "$SANDBOX/syslog" || true)" "0" "$1, ALERT lines: "
    assert_contains "$(cat "$SANDBOX/syslog")" "STATUS: State=ACTIVE"
    (($(get_pwm) >= 91)) || fail "$1: the fans do not turn"
    stop_daemon
    assert_eq "$(get_pwm)" "173" "$1, PWM after a stop: "
    assert_eq "$(cat "$SANDBOX/stderr")" "" "$1, error text for the journal: "
    cleanup_sandbox
    echo "  ✓ $1: one WARNING line, and the daemon controls the fans"
}

setup_sandbox
export FAN_CONTROL_PID_FILE="$SANDBOX/missing/pid"
assert_control_without_lock "missing folder"

setup_sandbox
mkdir "$SANDBOX/pid"
assert_control_without_lock "lock file that does not open"

# flock gives 1 only for a lock that a different process holds.
setup_sandbox
printf '#!/usr/bin/env bash\necho "flock: 200: No locks available" >&2\nexit 71\n' >"$SANDBOX/bin/flock"
chmod +x "$SANDBOX/bin/flock"
assert_control_without_lock "error of the flock tool"

# A full file system: the lock file opens, but the PID does not fit.
setup_sandbox
ln -s /dev/full "$SANDBOX/pid"
use_stepped_clock
start_daemon 2>"$SANDBOX/stderr"
run_loops 1 || fail "full file system: the daemon does not run"
assert_eq "$(cat "$SANDBOX/stderr")" "" "full file system, error text for the journal: "
echo "  ✓ full file system: the daemon runs without error text"
