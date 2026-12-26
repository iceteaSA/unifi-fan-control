#!/bin/bash
###############################################################################
# A stop at each moment of the loop, also with a second signal during the cleanup:
# the daemon must still write the safe speed. Bash crashed in the EXIT trap after a
# stop during a timed read.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

PWM_FILE=""

# Bash loads this file before the daemon. An old form of the reader wait used a timed
# read. It gets one second here, so that the signal always comes inside of it.
write_hook() {
    cat >"$SANDBOX/hook" <<'HOOK'
read() {
    if [[ "$*" == "-r -t 0.05 "* ]]; then
        builtin read -r -t 1 -u "$READER_WAIT_FD" _
    else
        builtin read "$@"
    fi
}
sleep() {
    if [[ -e "$SANDBOX/armed" && "$STOP_MOMENT" == sleep ]]; then
        rm "$SANDBOX/armed"
        : >"$SANDBOX/stopping"
        kill -s "$STOP_SIGNAL" $$
        : >"$SANDBOX/late"
    fi
    command sleep "$@"
}
HOOK
}

# Replace a tool by a stub that sends the signal to the daemon, one time.
write_signal_stub() {
    local tool="$1"
    local moment="$2"
    local pause="$3"
    local pause_after="$4"
    local real_tool
    real_tool=$(command -v "$tool")
    [[ "$real_tool" != "$SANDBOX/bin/"* ]] || mv "$real_tool" "$SANDBOX/real_$tool"
    [[ ! -e "$SANDBOX/real_$tool" ]] || real_tool="$SANDBOX/real_$tool"
    cat >"$SANDBOX/bin/$tool" <<STUB
#!/bin/sh
if [ -e "$SANDBOX/armed" ] && [ "\$STOP_MOMENT" = "$moment" ]; then
    rm "$SANDBOX/armed"
    /bin/sleep "$pause"
    : >"$SANDBOX/stopping"
    kill -s "\$STOP_SIGNAL" "\$(cat "$FAN_CONTROL_PID_FILE")"
    /bin/sleep "$pause_after"
fi
exec "$real_tool" "\$@"
STUB
    chmod +x "$SANDBOX/bin/$tool"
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
    local name="$STOP_SIGNAL at the moment $STOP_MOMENT, second signal '$SECOND_SIGNAL'"

    setup_sandbox
    PWM_FILE="$SANDBOX/hwmon/hwmon0/pwm1"
    echo "45" >"$SANDBOX/cputemp"
    echo 1 >"${PWM_FILE}_enable"
    write_hook
    write_signal_stub ubnt-systool reader 0.2 30
    write_signal_stub mv status 0 0
    write_slow_cat

    # A background job without job control ignores INT, and no trap can change that.
    set -m
    BASH_ENV="$SANDBOX/hook" start_daemon 2>"$SANDBOX/stderr"
    set +m
    wait_for_log "START:" 10
    echo 2 >"${PWM_FILE}_enable"
    : >"$SANDBOX/armed"
    for ((polls = 0; polls < 80; polls++)); do
        kill -0 "$DAEMON_PID" 2>/dev/null || break
        /bin/sleep 0.1
    done
    if ((polls == 80)); then
        kill -KILL "$DAEMON_PID"
        fail "$name: the daemon did not stop in 8s"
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

# reader: the daemon waits for a hung reader. status: the loop writes the status line.
# sleep: the loop did its last check and starts its sleep.
for moment in reader status sleep; do
    assert_stop 143 TERM "$moment" ""
    assert_stop 143 TERM "$moment" TERM
done
# Bash ignores an INT while it waits for a command that ends normally, so this is the
# one moment at which the result of an INT is certain.
# No program can trap an INT that was ignored at its start, as in a background job.
ignored=$(awk '/^SigIgn:/ { print $2 }' /proc/$$/status)
if ((0x$ignored & 2)); then
    echo "  - INT is ignored in this shell, so its case did not run"
else
    assert_stop 130 INT sleep ""
fi
assert_stop 143 TERM status INT

# systemd stops the cat too, so the learned speed is empty at that moment. The daemon
# must not take that for a bad value and write the default to the file.
setup_sandbox
echo "45" >"$SANDBOX/cputemp"
echo "120" >"$FAN_CONTROL_OPTIMAL_PWM_FILE"
real_cat=$(command -v cat)
cat >"$SANDBOX/bin/cat" <<STUB
#!/usr/bin/env bash
if [[ "\$*" == "$FAN_CONTROL_OPTIMAL_PWM_FILE" && ! -e "$SANDBOX/stopping" ]]; then
    : >"$SANDBOX/stopping"
    kill -TERM "\$("$real_cat" "$FAN_CONTROL_PID_FILE")" "\$PPID" \$\$
    /bin/sleep 5
fi
exec "$real_cat" "\$@"
STUB
chmod +x "$SANDBOX/bin/cat"
start_daemon
status=0
wait "$DAEMON_PID" 2>/dev/null || status=$?
DAEMON_PID=""
[[ -e "$SANDBOX/stopping" ]] || fail "the daemon did not read the learned speed"
assert_eq "$status" "143" "stop while the start reads the learned speed, exit status: "
assert_eq "$("$real_cat" "$FAN_CONTROL_OPTIMAL_PWM_FILE")" "120" "learned speed after that stop: "
assert_eq "$("$real_cat" "$SANDBOX/hwmon/hwmon0/pwm1")" "173" "safe speed after that stop: "
echo "  ✓ A stop during the start keeps the learned speed"
