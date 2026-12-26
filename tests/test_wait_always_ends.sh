#!/bin/bash
###############################################################################
# The wait for a sensor read always ends. `read -t` of bash can lose its time
# limit: when SIGCHLD of a finished job comes together with the alarm, the read
# waits for ever, and the fans keep their last speed without a line in the log.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

script="${FAN_CONTROL_SCRIPT:-$SCRIPT_DIR/../fan-control.sh}"
if grep -nE '^[^#]*read[[:space:]].*-t' "$script"; then
    fail "the script uses a timed read of bash again"
fi

setup_sandbox
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":40}}' >"$SANDBOX/smartctl_response"
echo "45" >"$SANDBOX/cputemp"

# Each read lasts longer than one short wait.
for tool in ubnt-systool smartctl; do
    mv "$SANDBOX/bin/$tool" "$SANDBOX/bin/$tool.real"
    cat >"$SANDBOX/bin/$tool" <<STUB
#!/usr/bin/env bash
/bin/sleep 0.12
exec "$SANDBOX/bin/$tool.real" "\$@"
STUB
    chmod +x "$SANDBOX/bin/$tool"
done

# Bash loads this file before the daemon. A read with a time limit loses the limit.
cat >"$SANDBOX/lost_limit" <<'HOOK'
read() {
    local arg
    local args=()
    local limit=false
    for arg in "$@"; do
        if [[ "$arg" == -t ]]; then
            limit=true
        elif [[ "$limit" == true ]]; then
            limit=lost
        else
            args+=("$arg")
        fi
    done
    builtin read "${args[@]}"
}
HOOK

BASH_ENV="$SANDBOX/lost_limit" start_daemon
wait_for_log "STATUS: State=OFF" 15 || fail "the daemon hangs in the first wait"
echo "90" >"$SANDBOX/cputemp"
wait_for_log "→EMERGENCY" 15 || fail "the daemon hangs in a later wait"
wait_for_file_value "$SANDBOX/hwmon/hwmon0/pwm1" 255 10 || fail "a hot CPU does not get the full speed"
echo "  ✓ The daemon continues when a timed read of bash never ends"
