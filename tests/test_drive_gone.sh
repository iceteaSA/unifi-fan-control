#!/bin/bash
###############################################################################
# A drive that is gone or replaced must be forgotten, and must not stop the
# drive fail-safe.
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

begin() {
    setup_sandbox
    use_stepped_clock
    echo "45" >"$SANDBOX/cputemp"
}

finish() {
    echo "  ✓ $1"
    stop_daemon
    cleanup_sandbox
}

add_drive() {
    touch "$FAN_CONTROL_DRIVE_DEV_DIR/$1"
    set_temperature "$1" "$2"
}

set_temperature() {
    printf '{"temperature":{"current":%s}}\n' "$2" >"$SANDBOX/smartctl_response_$1"
}

remove_drive() {
    rm "$FAN_CONTROL_DRIVE_DEV_DIR/$1"
    rm -f "$SANDBOX/smartctl_response_$1"
}

# The new node exists before the old one goes, so that it has a different inode.
swap_drive() {
    touch "$SANDBOX/new_node"
    mv -f "$SANDBOX/new_node" "$FAN_CONTROL_DRIVE_DEV_DIR/$1"
}

assert_status() {
    assert_contains "$(cat "$FAN_CONTROL_STATUS_FILE")" "$1" "$2: "
}

assert_log_count() {
    assert_eq "$(grep -c "$1" "$SANDBOX/syslog" || true)" "$2" "$3, log count of '$1': "
}

# ── A new drive without a temperature under the name of the old drive ───────
begin
add_drive sda 65
add_drive sdb 44
start_daemon
run_loops 10
assert_eq "$(get_pwm)" "214" "floor of the old drive: "
swap_drive sda
echo '{"device":{"name":"x"}}' >"$SANDBOX/smartctl_response_sda"
run_loops 1
assert_eq "$(get_pwm)" "0" "the new drive must not keep the temperature of the old one: "
assert_status "drive=44 floor=0 .* drive_failures=0$" "a new drive that never gave a reading"
set_temperature sda 57
run_loops 8
assert_eq "$(get_pwm)" "148" "the new drive counts from its first good reading: "
assert_log_count "Detected .*/sda" 2 "the new drive"
finish "A swapped drive starts without the temperature of the old one"

# ── A swap forgets the read method ──────────────────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/nvme0n1" "$SANDBOX/nvme_fail"
set_temperature nvme0n1 57
start_daemon
run_loops 2
assert_log_count "Detected .*/nvme0n1 via smartctl" 1 "the old drive"
rm "$SANDBOX/nvme_fail"
swap_drive nvme0n1
echo '{"temperature":317}' >"$SANDBOX/nvme_response"
run_loops 2
assert_log_count "Detected .*/nvme0n1 via nvme" 1 "the new drive"
finish "A swapped drive gets its read method again"

# ── The same node without an answer is the same drive ───────────────────────
begin
add_drive sda 65
add_drive sdb 44
start_daemon
run_loops 10
touch "$SANDBOX/smartctl_fail_sda"
chmod 0600 "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 12
assert_eq "$(get_pwm)" "214" "a drive that does not answer keeps its temperature: "
assert_status "drive=65 floor=214 .* drive_failures=12$" "a drive that does not answer"
# A node whose inode is unknown is not a new drive.
printf '#!/bin/sh\nexit 1\n' >"$SANDBOX/bin/stat"
chmod +x "$SANDBOX/bin/stat"
run_loops 2
assert_status "drive=65 floor=214 .* drive_failures=14$" "no inode"
finish "A drive that does not answer is not forgotten"

# ── A drive that is gone leaves the list after 10 checks ────────────────────
begin
add_drive sda 57
add_drive sdb 44
add_drive sdc 43
start_daemon
run_loops 8
touch "$SANDBOX/smartctl_fail_sda"
run_loops 3
remove_drive sda
rm "$SANDBOX/smartctl_fail_sda"
run_loops 9
assert_status "drive=44 floor=0 .* drive_failures=9$" "a gone drive is visible, without its old failures"
assert_log_count "is gone for" 0 "before the limit"
run_loops 1
assert_status "drive=44 floor=0 .* drive_failures=0$" "a removed drive does not count"
run_loops 5
assert_log_count "sda is gone for 10 checks; removing it from the list" 1 "after the limit"
assert_status "drive=44 floor=0 .* drive_failures=0$" "the counter stays at zero"

# The other drives keep their own state in the list with the gap.
touch "$SANDBOX/smartctl_fail_sdb"
run_loops 2
assert_contains "$(cat "$SANDBOX/syslog")" "sdb read failed; keeping its last good temperature 44"
rm "$SANDBOX/smartctl_fail_sdb"
add_drive sda 57
run_loops 8
assert_eq "$(get_pwm)" "148" "the returned drive controls the floor: "
assert_log_count "Detected .*/sda" 2 "the returned drive"
assert_log_count "Detected .*/sd[bc]" 2 "the other drives"
finish "A gone drive leaves the list and can come back"

# ── A drive that returns before the limit counts as new ─────────────────────
begin
add_drive sda 57
add_drive sdb 44
start_daemon
run_loops 8
remove_drive sda
run_loops 5
add_drive sda 57
touch "$SANDBOX/smartctl_fail_sda"
run_loops 1
assert_status "drive=44 floor=0 .* drive_failures=0$" "a returned drive without a reading"
rm "$SANDBOX/smartctl_fail_sda"
run_loops 8
assert_eq "$(get_pwm)" "148" "the first good reading counts: "
remove_drive sda
run_loops 9
assert_log_count "is gone for" 0 "the count of the checks starts again"
add_drive sdc 65 # The drive returns with a new name
run_loops 10
assert_eq "$(get_pwm)" "214" "the drive with the new name: "
assert_status "drive_failures=0$" "the old name is forgotten"
finish "A drive that returns counts from its first good reading"

# ── The last drive leaves the list ──────────────────────────────────────────
begin
add_drive sda 65
start_daemon
run_loops 10
remove_drive sda
run_loops 2
assert_eq "$(get_pwm)" "214" "the floor holds until the fail-safe: "
run_loops 20
assert_log_count "sda is gone for 10 checks" 1 "the last drive"
assert_log_count "No drive gave a reading in 3 checks" 1 "the fail-safe"
assert_eq "$(get_pwm)" "173" "the removal must not end the safe speed: "
assert_status "drive=none floor=173 .* drive_failures=0$" "an empty list"
add_drive sda 44
run_loops 1
assert_eq "$(get_pwm)" "0" "a good reading ends the safe speed: "
finish "The fail-safe stays without an entry in the list"

# ── A hot drive goes while the other drive does not answer ──────────────────
begin
add_drive sda 65
add_drive sdb 44
start_daemon
run_loops 10
remove_drive sda
touch "$SANDBOX/smartctl_fail_sdb"
run_loops 2
assert_eq "$(get_pwm)" "214" "an old cool temperature must not lower the floor: "
assert_status "drive=none floor=214" "a floor without a drive"
run_loops 6
assert_eq "$(get_pwm)" "173" "safe speed after three checks: "
finish "The floor holds when no drive gives a reading"

# ── A drive that was never readable goes ────────────────────────────────────
begin
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
start_daemon
run_loops 3
assert_log_count "sda read failed; excluding it from floor" 1 "a drive without a sensor"
rm "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
for _ in 1 2 3 4; do
    run_loops 1
    assert_status "floor=0 .* drive_failures=0$" "a gone drive that never gave a reading"
done
touch "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 1
assert_log_count "sda read failed; excluding it from floor" 2 "the old entry was removed"
rm "$FAN_CONTROL_DRIVE_DEV_DIR/sda"
run_loops 12
assert_log_count "is gone for" 0 "a drive that never gave a reading"
assert_eq "$(get_pwm)" "0" "a device that never had a readable drive: "
finish "A device without a readable drive does not go to the safe speed"

# ── One process for all drives ──────────────────────────────────────────────
begin
for device in sda sdb sdc sdd; do
    add_drive "$device" 44
done
real_stat=$(command -v stat)
cat >"$SANDBOX/bin/stat" <<STUB
#!/usr/bin/env bash
echo call >>"$SANDBOX/stat_calls"
exec "$real_stat" "\$@"
STUB
chmod +x "$SANDBOX/bin/stat"
start_daemon
run_loops 4
assert_eq "$(wc -l <"$SANDBOX/stat_calls")" "5" "stat calls in five drive checks: "
finish "All drives use one more process for each check"

echo "  All gone-drive scenarios passed."
