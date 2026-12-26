#!/bin/bash
###############################################################################
# A stop at each moment of the timed read in the reader wait: the daemon must
# still write the safe speed. Bash crashed in the EXIT trap after such a stop.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

PWM_FILE=""

# Bash loads this file before the daemon. It makes the timed read one second long and
# sends the signal at an exact moment of it, one time. The bash stubs load it too, but
# they do not use this read.
write_read_hook() {
    cat >"$SANDBOX/read_hook" <<'HOOK'
read() {
    if [[ "$*" != "-r -t 0.05 "* || ! -e "$SANDBOX/armed" || "$STOP_MOMENT" == outside ]]; then
        builtin read "$@"
        return
    fi
    rm "$SANDBOX/armed"
    : >"$SANDBOX/stopping"
    case "$STOP_MOMENT" in
        before) kill -s "$STOP_SIGNAL" $$ ;;
        during) (/bin/sleep 0.2 && kill -s "$STOP_SIGNAL" $$) & ;;
    esac
    builtin read -r -t 1 -u "$READER_WAIT_FD" _
    [[ "$STOP_MOMENT" != after ]] || kill -s "$STOP_SIGNAL" $$
}
sleep() {
    if [[ -e "$SANDBOX/armed" && "$STOP_MOMENT" == outside ]]; then
        rm "$SANDBOX/armed"
        : >"$SANDBOX/stopping"
        kill -s "$STOP_SIGNAL" $$
        : >"$SANDBOX/late"
    fi
    command sleep "$@"
}
HOOK
}

# The cleanup reads the PWM mode with cat. This cat ends after the time limit of the
# read, and it can send a second signal to the daemon.
write_slow_cat() {
    local real_cat
    real_cat=$(command -v cat)
    cat >"$SANDBOX/bin/cat" <<STUB
#!/usr/bin/env bash
if [[ -e "$SANDBOX/stopping" && "\$*" == *_enable ]]; then
    /bin/sleep 0.2
    [[ -z "\$SECOND_SIGNAL" ]] || kill -s "\$SECOND_SIGNAL" "\$("$real_cat" "$FAN_CONTROL_PID_FILE")"
    /bin/sleep 1.2
fi
exec "$real_cat" "\$@"
STUB
    chmod +x "$SANDBOX/bin/cat"
}

assert_stop() {
    local expected_status="$1"
    local status=0
    local polls
    export STOP_SIGNAL="$2" STOP_MOMENT="$3" SECOND_SIGNAL="$4"
    local name="$STOP_SIGNAL $STOP_MOMENT the read, second signal '$SECOND_SIGNAL'"

    setup_sandbox
    PWM_FILE="$SANDBOX/hwmon/hwmon0/pwm1"
    echo "45" >"$SANDBOX/cputemp"
    echo 1 >"${PWM_FILE}_enable"
    write_read_hook
    write_slow_cat

    # A background job without job control ignores INT, and no trap can change that.
    set -m
    BASH_ENV="$SANDBOX/read_hook" start_daemon 2>"$SANDBOX/stderr"
    set +m
    wait_for_log "START:" 10
    echo 2 >"${PWM_FILE}_enable"
    : >"$SANDBOX/armed"
    for ((polls = 0; polls < 200; polls++)); do
        kill -0 "$DAEMON_PID" 2>/dev/null || break
        /bin/sleep 0.1
    done
    if ((polls == 200)); then
        kill -KILL "$DAEMON_PID"
        fail "$name: the daemon did not stop in 20s"
    fi
    wait "$DAEMON_PID" 2>/dev/null || status=$?
    DAEMON_PID=""

    [[ -e "$SANDBOX/stopping" ]] || fail "$name: the daemon got no signal"
    [[ ! -e "$SANDBOX/late" ]] || fail "$name: the daemon did not exit at once"
    assert_eq "$status" "$expected_status" "$name, exit status: "
    assert_eq "$(read_pwm "$PWM_FILE")" "173" "$name, safe speed: "
    assert_eq "$(cat "${PWM_FILE}_enable")" "1" "$name, manual mode: "
    [[ ! -e "$FAN_CONTROL_PID_FILE" ]] || fail "$name: the cleanup did not end"
    cleanup_sandbox
    echo "  ✓ $name"
}

assert_stop 143 TERM during ""
assert_stop 130 INT during ""
assert_stop 143 TERM before ""
assert_stop 143 TERM after ""
assert_stop 143 TERM outside ""
assert_stop 143 TERM during TERM
assert_stop 143 TERM after TERM
assert_stop 143 TERM after INT
