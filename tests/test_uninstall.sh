#!/bin/bash
###############################################################################
# Uninstaller behavior tests — sandbox every path the root-owned script writes.
###############################################################################
set -euo pipefail

# shellcheck source=tests/lib/harness.sh
source "$(dirname "$0")/lib/harness.sh"

UNINSTALLER="$REPO_ROOT/uninstall.sh"
export FAN_CONTROL_SCRIPT
REAL_RM=$(command -v rm)
UNINSTALL_OUTPUT=""

trap teardown_sandbox EXIT

install_stubs() {
    cat >"$SANDBOX/bin/id" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "-u" ]]; then
    echo 0
    exit 0
fi
exec /usr/bin/id "$@"
STUB
    chmod +x "$SANDBOX/bin/id"

    cat >"$SANDBOX/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SANDBOX/systemctl.log"
# The daemon leaves its fans at the safe speed when systemd stops it.
if [[ "$1" == "stop" ]]; then
    FAN_CONTROL_CONFIG_FILE="$FAN_CONTROL_INSTALL_DIR/config" bash "$FAN_CONTROL_SCRIPT" --safe-speed
fi
exit 0
STUB
    chmod +x "$SANDBOX/bin/systemctl"

    cat >"$SANDBOX/bin/rm" <<STUB
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in
        /etc/systemd/system/fan-control.service|/var/run/fan-control.pid|/data/fan-control|/run/fan-control*)
            exit 1
            ;;
    esac
done
exec "$REAL_RM" "\$@"
STUB
    chmod +x "$SANDBOX/bin/rm"
}

prepare_case() {
    cleanup_sandbox
    setup_sandbox
    install_stubs

    export FAN_CONTROL_HWMON_BASE="$SANDBOX/hwmon"
    export FAN_CONTROL_INSTALL_DIR="$SANDBOX/install"
    export FAN_CONTROL_SERVICE_FILE="$SANDBOX/systemd/fan-control.service"

    rm -rf "$FAN_CONTROL_HWMON_BASE"
    mkdir -p "$FAN_CONTROL_HWMON_BASE" "$FAN_CONTROL_INSTALL_DIR" \
        "$(dirname "$FAN_CONTROL_SERVICE_FILE")" "$(dirname "$FAN_CONTROL_PID_FILE")"
    printf 'installed data\n' >"$FAN_CONTROL_INSTALL_DIR/config"
    printf 'service\n' >"$FAN_CONTROL_SERVICE_FILE"
    printf '1234\n' >"$FAN_CONTROL_PID_FILE"
    printf 'time=1\n' | tee "$FAN_CONTROL_STATUS_FILE" >"${FAN_CONTROL_STATUS_FILE}.tmp"
    mkdir "$FAN_CONTROL_READ_DIR"
    printf '50\n' >"$FAN_CONTROL_READ_DIR/temp_state"
}

run_uninstaller() {
    if ! UNINSTALL_OUTPUT=$(bash "$UNINSTALLER" 2>&1); then
        printf '%s\n' "$UNINSTALL_OUTPUT" >&2
        fail "uninstall.sh exited unsuccessfully"
    fi
}

assert_removed() {
    local path="$1"
    [[ ! -e "$path" ]] || fail "expected removal of $path"
}

assert_system_files_removed() {
    assert_removed "$FAN_CONTROL_INSTALL_DIR"
    assert_removed "$FAN_CONTROL_SERVICE_FILE"
    assert_removed "$FAN_CONTROL_PID_FILE"
    assert_removed "$FAN_CONTROL_STATUS_FILE"
    assert_removed "${FAN_CONTROL_STATUS_FILE}.tmp"
    assert_removed "$FAN_CONTROL_READ_DIR"
}

test_class_directory_pwm_reset() {
    prepare_case
    mkdir -p "$FAN_CONTROL_HWMON_BASE/hwmon0"
    printf '127\n' >"$FAN_CONTROL_HWMON_BASE/hwmon0/pwm1"

    run_uninstaller

    assert_eq "$(cat "$FAN_CONTROL_HWMON_BASE/hwmon0/pwm1")" "0" \
        "strategy 1 PWM reset: "
    assert_system_files_removed
    printf '✓ Strategy 1 reset class-directory PWM and removed sandbox paths\n'
}

test_raw_device_pwm_reset() {
    prepare_case
    mkdir -p "$FAN_CONTROL_HWMON_BASE/hwmon0" "$SANDBOX/raw-device"
    ln -s "$SANDBOX/raw-device" "$FAN_CONTROL_HWMON_BASE/hwmon0/device"
    printf '191\n' >"$SANDBOX/raw-device/pwm1"

    run_uninstaller

    assert_eq "$(cat "$SANDBOX/raw-device/pwm1")" "0" \
        "strategy 2 PWM reset: "
    assert_system_files_removed
    printf '✓ Strategy 2 reset raw-device PWM and removed sandbox paths\n'
}

# The daemon controls only the configured channel here, and a class-level file of
# a different device hides that channel from the search.
test_configured_pwm_reset() {
    local start=$1 line_end=$2
    prepare_case
    mkdir -p "$FAN_CONTROL_HWMON_BASE/hwmon0" "$FAN_CONTROL_HWMON_BASE/hwmon1" "$SANDBOX/raw-device"
    ln -s "$SANDBOX/raw-device" "$FAN_CONTROL_HWMON_BASE/hwmon1/device"
    printf '37\n' >"$FAN_CONTROL_HWMON_BASE/hwmon0/pwm1"
    printf '79\n' >"$SANDBOX/raw-device/pwm2"
    printf "${start}FAN_PWM_DEVICE=\"%s\"${line_end}FAN_PWM_AUTODETECT=false${line_end}" \
        "$SANDBOX/raw-device/pwm2" >"$FAN_CONTROL_INSTALL_DIR/config"

    run_uninstaller

    assert_eq "$(cat "$SANDBOX/raw-device/pwm2")" "0" "configured PWM reset: "
    assert_eq "$(cat "$FAN_CONTROL_HWMON_BASE/hwmon0/pwm1")" "37" "unselected class channel: "
    assert_system_files_removed
}

test_configured_pwm() {
    test_configured_pwm_reset '' '  # manual\n'
    printf '✓ The configured PWM channel is reset\n'
    test_configured_pwm_reset '\xef\xbb\xbf' '\r\n'
    printf '✓ The configured PWM channel is reset with a config from Windows\n'
}

test_selected_pwm() {
    prepare_case
    local hwmon="$FAN_CONTROL_HWMON_BASE/hwmon0"
    local raw="$SANDBOX/raw-device"
    mkdir -p "$hwmon" "$raw"
    ln -s "$raw" "$hwmon/device"
    echo 88 >"$hwmon/pwm1"
    echo 99 >"$raw/pwm2"
    echo 37 >"$hwmon/pwm2"
    echo 38 >"$raw/pwm1"
    printf '\xef\xbb\xbfFAN_PWM_AUTODETECT=false\r\nFAN_PWM_DEVICES="%s,\r\n  %s"\r\nFAN_PWM_DEVICE="%s"\r\n' \
        "$hwmon/pwm1" "$raw/pwm2" "$hwmon/pwm2" >"$FAN_CONTROL_INSTALL_DIR/config"

    run_uninstaller

    assert_eq "$(cat "$hwmon/pwm1")" 0 "selected class channel: "
    assert_eq "$(cat "$raw/pwm2")" 0 "selected raw channel: "
    assert_eq "$(cat "$hwmon/pwm2")" 37 "unused legacy path: "
    assert_eq "$(cat "$raw/pwm1")" 38 "unselected raw channel: "
    assert_system_files_removed
    printf '✓ Only the listed PWM paths were reset\n'
}

# Bash leaves the shell on this error, also inside eval. The files must still go.
test_unreadable_settings() {
    prepare_case
    mkdir -p "$FAN_CONTROL_HWMON_BASE/hwmon0"
    echo "MIN_TEMP=\"\${NO_SUCH_NAME:?missing}\"" >"$FAN_CONTROL_INSTALL_DIR/config"

    run_uninstaller

    assert_contains "$UNINSTALL_OUTPUT" "Warning: Could not read the settings"
    assert_system_files_removed
    printf '✓ Settings that Bash cannot read do not stop the uninstall\n'
}

test_no_pwm_devices_warns_cleanly() {
    prepare_case
    mkdir -p "$FAN_CONTROL_HWMON_BASE/hwmon0"

    run_uninstaller

    assert_contains "$UNINSTALL_OUTPUT" "Warning: No PWM devices found to reset"
    assert_system_files_removed
    printf '✓ No-PWM fixture warned and completed cleanly\n'
}

case "${UNINSTALL_CASE:-all}" in
    all)
        test_class_directory_pwm_reset
        test_raw_device_pwm_reset
        test_configured_pwm
        test_selected_pwm
        test_unreadable_settings
        test_no_pwm_devices_warns_cleanly
        ;;
    class)
        test_class_directory_pwm_reset
        ;;
    device)
        test_raw_device_pwm_reset
        ;;
    configured)
        test_configured_pwm
        ;;
    none)
        test_no_pwm_devices_warns_cleanly
        ;;
    *)
        fail "unknown UNINSTALL_CASE: ${UNINSTALL_CASE}"
        ;;
esac
