#!/bin/bash
set -e

HWMON_BASE="${FAN_CONTROL_HWMON_BASE:-/sys/class/hwmon}"
INSTALL_DIR="${FAN_CONTROL_INSTALL_DIR:-/data/fan-control}"
SERVICE_FILE="${FAN_CONTROL_SERVICE_FILE:-/etc/systemd/system/fan-control.service}"
PID_FILE="${FAN_CONTROL_PID_FILE:-/var/run/fan-control.pid}"
STATUS_FILE="${FAN_CONTROL_STATUS_FILE:-/run/fan-control.status}"
READ_DIR="${FAN_CONTROL_READ_DIR:-/run/fan-control}"
CONFIG_FILE="$INSTALL_DIR/config"

# Check for root privileges
if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run as root (sudo)"
    exit 1
fi

# Check for systemd availability
if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: systemd is required but not found"
    exit 1
fi

# Stop and disable service
systemctl stop fan-control.service 2>/dev/null || true
systemctl disable fan-control.service 2>/dev/null || true

# Reset only the paths that the daemon can select.
reset_pwm() {
    local pwm_file=$1
    [[ -e "$pwm_file" ]] || return 0
    echo "Resetting $pwm_file to 0..."
    if echo 0 >"$pwm_file" 2>/dev/null; then
        reset_ok=true
    fi
}

reset_detected_pwm() {
    local pwm_file hwmon_dir dev_path
    for pwm_file in "$HWMON_BASE"/hwmon*/pwm[1-9]; do
        reset_pwm "$pwm_file"
    done

    if [[ "$reset_ok" == false ]]; then
        for hwmon_dir in "$HWMON_BASE"/hwmon*; do
            dev_path=$(readlink -f "$hwmon_dir/device" 2>/dev/null) || continue
            for pwm_file in "$dev_path"/pwm[1-9]; do
                reset_pwm "$pwm_file"
            done
        done
    fi
}

# Keep the settings in a subshell so they cannot change the paths removed below.
(
    FAN_PWM_AUTODETECT=true
    FAN_PWM_DEVICE=""
    FAN_PWM_DEVICES=""
    config_text=""
    while IFS= read -r -d '' part || [[ -n "$part" ]]; do
        config_text+=$part
    done 2>/dev/null <"$CONFIG_FILE" || true
    config_text=${config_text#$'\xef\xbb\xbf'}
    eval "${config_text//$'\r'/}" >/dev/null 2>&1 || true

    reset_ok=false
    if [[ "$FAN_PWM_AUTODETECT" != false ]]; then
        reset_detected_pwm
    elif [[ -z "$FAN_PWM_DEVICES" ]]; then
        reset_pwm "${FAN_PWM_DEVICE:-$HWMON_BASE/hwmon0/pwm1}"
    else
        # Keep the same path checks as read_device_list in fan-control.sh.
        IFS=, read -r -a paths <<<"${FAN_PWM_DEVICES//$'\n'/,}"
        for pwm_file in "${paths[@]}"; do
            pwm_file=${pwm_file#"${pwm_file%%[![:blank:]]*}"}
            pwm_file=${pwm_file%"${pwm_file##*[![:blank:]]}"}
            [[ "$pwm_file" =~ ^/([^/]+/)*pwm[1-9][0-9]*$ && "$pwm_file" != */../* ]] || continue
            reset_pwm "$pwm_file"
        done
    fi
    if [[ "$reset_ok" == false ]]; then
        echo "Warning: No PWM devices found to reset"
    fi
) || echo "Warning: Could not read the settings, so the fans keep their speed"

# Remove system files
echo "Removing system files..."
rm -f "$SERVICE_FILE" || echo "Warning: Could not remove service file"
rm -f "$PID_FILE" || echo "Warning: Could not remove PID file"
rm -f "$STATUS_FILE" "$STATUS_FILE.tmp" || echo "Warning: Could not remove status file"
rm -rf "$READ_DIR" || echo "Warning: Could not remove $READ_DIR"

# Remove data files
echo "Removing data files..."
if [ -d "$INSTALL_DIR" ]; then
    rm -rf "$INSTALL_DIR" || {
        echo "Warning: Could not remove data directory"
        echo "You may need to manually remove $INSTALL_DIR"
    }
else
    echo "Data directory not found, skipping"
fi

# Reload systemd
systemctl daemon-reload

echo "Uninstallation complete. All components removed."
