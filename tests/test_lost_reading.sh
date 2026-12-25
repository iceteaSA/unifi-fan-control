#!/bin/bash
###############################################################################
# An old or lost reading must never count as a good one.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

# ── An old sample that cannot be removed ────────────────────────────────────
# The stub refuses the removal also for root, which ignores file modes.
setup_sandbox
use_stepped_clock
real_rm=$(PATH="${PATH#"$SANDBOX/bin:"}" command -v rm)
cat >"$SANDBOX/bin/rm" <<STUB
#!/usr/bin/env bash
for arg in "\$@"; do
    [[ "\$arg" == "$FAN_CONTROL_READ_DIR/cpu" ]] && exit 1
done
exec "$real_rm" "\$@"
STUB
chmod +x "$SANDBOX/bin/rm"
mkdir "$FAN_CONTROL_READ_DIR"
echo "45" >"$FAN_CONTROL_READ_DIR/cpu"
chmod 444 "$FAN_CONTROL_READ_DIR/cpu"
echo "90" >"$SANDBOX/cputemp"
start_daemon
run_loops 2
assert_contains "$(cat "$SANDBOX/syslog")" "Failed to read temperature (attempt 3)" "old sample of 45°C at a real 90°C: "
assert_eq "$(get_pwm)" "255" "PWM with an old sample: "
echo "  ✓ An old sample that stays counts as a failed read"
stop_daemon
cleanup_sandbox

# ── The output files do not stay after the read ─────────────────────────────
setup_sandbox
use_stepped_clock
echo "45" >"$SANDBOX/cputemp"
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
echo '{"temperature":{"current":44}}' >"$SANDBOX/smartctl_response"
start_daemon
run_loops 2
assert_eq "$(find "$FAN_CONTROL_READ_DIR" -type f | wc -l)" "0" "output files after the reads: "
echo "  ✓ Each output file is removed after the read"

# ── A tool that ends with 0 and writes nothing ──────────────────────────────
printf '#!/bin/bash\nexit 0\n' >"$SANDBOX/bin/ubnt-systool"
printf '#!/bin/bash\nexit 0\n' >"$SANDBOX/bin/smartctl"
run_loops 3
logs=$(cat "$SANDBOX/syslog")
assert_contains "$logs" "Failed to read temperature (attempt 3)" "empty CPU reply: "
assert_contains "$logs" "sda read failed" "empty drive reply: "
assert_eq "$(get_pwm)" "255" "PWM after three empty CPU replies: "
stop_daemon

# The callers above also refuse the empty text. The reader itself must report the
# failure, so that no new caller has to do it.
reader_code=$(sed -n '/^###\[ READER JOBS/,/^###\[ PWM DEVICE/p' "$FAN_CONTROL_SCRIPT")
if READ_DIR="$FAN_CONTROL_READ_DIR" bash -c "$reader_code"'
    READ_POLLS_LEFT=200
    start_sensor_read test true && finish_sensor_read test'; then
    fail "the reader returned 0 for an empty output"
fi
echo "  ✓ An empty reply with exit status 0 counts as a failed read"
cleanup_sandbox
