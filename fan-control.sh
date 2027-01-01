#!/bin/bash
###############################################################################
# UniFi Intelligent Fan Controller
###############################################################################

umask 077

if (($# > 0)) && [[ "$*" != "--safe-speed" ]]; then
    echo "Usage: ${0##*/} [--safe-speed]" >&2
    exit 2
fi

###[ CONFIGURATION ]###########################################################
CONFIG_FILE="${FAN_CONTROL_CONFIG_FILE:-/data/fan-control/config}"
HWMON_BASE="${FAN_CONTROL_HWMON_BASE:-/sys/class/hwmon}"
VERSION_FILE="${FAN_CONTROL_VERSION_FILE:-/data/fan-control/VERSION}"
DRIVE_DEV_DIR="${FAN_CONTROL_DRIVE_DEV_DIR:-/dev}"
STATUS_FILE="${FAN_CONTROL_STATUS_FILE:-/run/fan-control.status}"
READ_DIR="${FAN_CONTROL_READ_DIR:-/run/fan-control}" # Output of the reader jobs
# In memory, because the loop writes it often. No sensor has this name: they are cpu,
# nvme?n? and sd?.
TEMP_STATE_FILE="${FAN_CONTROL_TEMP_STATE_FILE:-$READ_DIR/temp_state}"
UPTIME_FILE="${FAN_CONTROL_UPTIME_FILE:-/proc/uptime}"
PID_FILE="${FAN_CONTROL_PID_FILE:-/var/run/fan-control.pid}"

# Define default configuration values
DEFAULT_MIN_PWM=91                               # Minimum active fan speed (0-255)
DEFAULT_MAX_PWM=255                              # Maximum fan speed (0-255)
DEFAULT_MIN_TEMP=60                              # Base threshold (°C)
DEFAULT_MAX_TEMP=85                              # Critical temperature (°C)
DEFAULT_HYSTERESIS=5                             # Temperature buffer (°C)
DEFAULT_CHECK_INTERVAL=15                        # Base check interval (seconds)
DEFAULT_TAPER_MINS=90                            # Cool-down duration (minutes)
DEFAULT_FAN_PWM_AUTODETECT=true                  # Auto-detect all active fan PWM channels
DEFAULT_FAN_PWM_DEVICE="$HWMON_BASE/hwmon0/pwm1" # Single manual channel
DEFAULT_FAN_PWM_DEVICES=""                       # Optional list of manual channels
DEFAULT_OPTIMAL_PWM_FILE="${FAN_CONTROL_OPTIMAL_PWM_FILE:-/data/fan-control/optimal_pwm}"
DEFAULT_MAX_PWM_STEP=25 # Max PWM change per adjustment
DEFAULT_DEADBAND=1      # Temp stability threshold (°C)
DEFAULT_ALPHA=20        # Smoothing factor, lower values make the smoothed temp follow raw temp more closely (0-100)
DEFAULT_LEARNING_RATE=5 # PWM optimization step size
DEFAULT_DRIVE_TEMP_ENABLED=auto
DEFAULT_DRIVE_TEMP_DEVICES="" # Drive paths when DRIVE_TEMP_ENABLED=true
DEFAULT_DRIVE_MIN_TEMP=50
DEFAULT_DRIVE_MAX_TEMP=70
DEFAULT_DRIVE_CHECK_INTERVAL=60

normalize_config_number() {
    local -n number=$1
    local min=$2 max=$3 decimal

    # Drop leading zeros so Bash reads the value as decimal, not octal.
    [[ "${number:-}" =~ ^0*([1-9][0-9]*|0)$ ]] || return 1
    decimal=${BASH_REMATCH[1]}
    # Reject too many digits before arithmetic can wrap a large value.
    ((${#decimal} <= ${#max} && decimal >= min && decimal <= max)) || return 1
    number=$decimal
}

# Read the settings of the user. An editor on Windows can put a byte order mark before
# the first line and a carriage return at the end of each line. Bash makes them a part
# of the name or the value, and the daemon then puts its default into the file. No
# setting contains one of them, so all of them go out. The file stays as it is.
# No child process reads the file: if it failed, all settings would become defaults.
read_config_text() {
    local part
    CONFIG_TEXT=""
    # Each round ends at a NUL byte, which is dropped, or at the end of the file
    while IFS= read -r -d '' part || [[ -n "$part" ]]; do
        CONFIG_TEXT+=$part
    done 2>/dev/null <"$CONFIG_FILE"
    CONFIG_TEXT=${CONFIG_TEXT#$'\xef\xbb\xbf'}
    CONFIG_TEXT=${CONFIG_TEXT//$'\r'/}
}

###[ LOGGING ]##################################################################
# The unit permits 10,000 lines a day, and after that journald drops each line. So the
# lines that can come again and again have a limit for each hour and group:
#   loop: readings and speeds, state: state changes, device: trouble with fans and drives
# With 72 STATUS lines at CHECK_INTERVAL=5, 60 lines about failed CPU reads and some
# rare lines, this stays below 10,000 a day. A drive that is gone is always logged.
declare -A LOG_LIMITS=([loop]=180 [state]=40 [device]=40)
declare -A LOG_COUNTS=()
declare -A LOG_WINDOWS=() # Uptime at the start of the hour of each group

# Seconds since the boot. A clock that jumps back must not stop the drive checks.
read_uptime() {
    local uptime
    if ! read -r uptime _ 2>/dev/null <"$UPTIME_FILE"; then
        uptime=$SECONDS
    fi
    UPTIME_NOW=${uptime%%.*}
}

# MUST be called directly, never via $(...) — the counts must persist in the parent shell.
log_limited() {
    local group=$1
    local message=$2
    local limit=${LOG_LIMITS[$group]}
    local window=${LOG_WINDOWS[$group]:-}
    local count=${LOG_COUNTS[$group]:-0}

    read_uptime
    if [[ -z "$window" ]] || ((UPTIME_NOW - window >= 3600)); then
        LOG_WINDOWS[$group]=$UPTIME_NOW
        count=0
    fi
    ((count < limit)) || return 0

    count=$((count + 1))
    LOG_COUNTS[$group]=$count
    if ((count == limit)); then
        message+=" - no more lines of this kind for up to 1 hour"
    fi
    logger -t fan-control "$message"
}

###[ DEVICE SELECTION ]########################################################
# Parse the paths once. Keep a valid path even when the device is missing:
# a disk can appear late, and an unavailable fan can recover at a recheck.
read_device_list() {
    local setting=$1
    local -n devices=$2
    local entries=()
    local device known

    # Only an empty list uses the legacy path. An invalid entry must never
    # send a write to another channel.
    if [[ "$setting" == FAN_PWM_DEVICES && -z "$FAN_PWM_DEVICES" ]]; then
        devices=("${FAN_PWM_DEVICE:-$DEFAULT_FAN_PWM_DEVICE}")
        return
    fi

    devices=()
    IFS=, read -r -a entries <<<"${!setting//$'\n'/,}"
    for device in "${entries[@]}"; do
        device=${device#"${device%%[![:blank:]]*}"}
        device=${device%"${device##*[![:blank:]]}"}
        [[ -n "$device" ]] || continue
        if [[ "$setting" == FAN_PWM_DEVICES ]]; then
            if [[ ! "$device" =~ ^/([^/]+/)*pwm[1-9][0-9]*$ || "$device" == */../* ]]; then
                logger -t fan-control "CONFIG: Ignoring invalid PWM path in $setting: $device"
                continue
            fi
        elif ! [[ "${device%/*}" == "$DRIVE_DEV_DIR" && "${device##*/}" =~ ^(sd[a-z]+|nvme[0-9]+n[0-9]+)$ ]]; then
            logger -t fan-control "CONFIG: Ignoring invalid drive path in $setting: $device"
            continue
        fi
        for known in "${devices[@]}"; do
            [[ "$known" == "$device" ]] && continue 2
        done
        devices+=("$device")
    done
}

###[ SAFE SPEED ]###############################################################
# Fan speed when the need for cooling is not known: the middle of the PWM range
SAFE_PWM=$(((DEFAULT_MIN_PWM + DEFAULT_MAX_PWM) / 2))

# In the automatic mode, a driver can refuse a PWM write (lm63) or accept it without
# an effect (adt7475). 1 is the manual mode in every hwmon driver, and the values from
# 2 up differ between the drivers.
set_manual_mode() {
    local enable_file="${1}_enable"
    local mode

    mode=$(cat "$enable_file" 2>/dev/null) || return
    if [[ "$mode" != "1" ]] && echo 1 2>/dev/null >"$enable_file"; then
        log_limited device "DETECT: ${enable_file} was ${mode}, set to 1 (manual mode)"
    fi
}

write_safe_speed() {
    local pwm_file
    for pwm_file in "$@"; do
        [[ -e "$pwm_file" ]] || continue
        set_manual_mode "$pwm_file"
        echo "$SAFE_PWM" 2>/dev/null >"$pwm_file"
    done
}

# Without a result of detect_pwm_devices, this function selects the channels by the
# same rules as the detection.
find_safe_speed_channels() {
    local pwm_file
    SAFE_SPEED_CHANNELS=()
    if [[ "${FAN_PWM_AUTODETECT:-}" == "false" ]]; then
        read_device_list FAN_PWM_DEVICES SAFE_SPEED_CHANNELS
        return
    fi

    for pwm_file in "$HWMON_BASE"/hwmon*/pwm[1-9]; do
        [[ -e "$pwm_file" ]] && SAFE_SPEED_CHANNELS+=("$pwm_file")
    done
    if ((${#SAFE_SPEED_CHANNELS[@]} == 0)); then
        for pwm_file in "$HWMON_BASE"/hwmon*/device/pwm[1-9]; do
            SAFE_SPEED_CHANNELS+=("$pwm_file")
        done
    fi
}

# A failed start leaves no daemon to cool the device, and a restart can fail for
# the same cause.
cleanup_failed_start() {
    trap '' INT TERM # A second signal must not end the cleanup
    find_safe_speed_channels
    write_safe_speed "${SAFE_SPEED_CHANNELS[@]}"
    rm -f "$PID_FILE" 2>/dev/null
}

# The unit runs this after each end of the daemon, because a crash or a SIGKILL skips
# the EXIT trap. The files of the daemon stay as they are.
run_safe_speed_command() {
    local pwm_file
    local old_state
    local lock_status=0
    local report=""

    # The lock is free again at once, or it could stop a daemon that starts now.
    if [[ -e "$PID_FILE" ]] && { exec 200<"$PID_FILE"; } 2>/dev/null; then
        flock -n 200 2>/dev/null || lock_status=$?
        exec 200<&-
        ((lock_status != 1)) || return # The other instance controls the fans
    fi

    read_config_text
    eval "$CONFIG_TEXT" 2>/dev/null
    normalize_config_number MIN_PWM 0 255 || MIN_PWM=$DEFAULT_MIN_PWM
    normalize_config_number MAX_PWM "$MIN_PWM" 255 || MAX_PWM=$DEFAULT_MAX_PWM
    SAFE_PWM=$(((MIN_PWM + MAX_PWM) / 2))

    find_safe_speed_channels
    for pwm_file in "${SAFE_SPEED_CHANNELS[@]}"; do
        [[ -e "$pwm_file" ]] || continue
        # A driver can round the value, so compare what it gives before and after.
        old_state=$(cat "$pwm_file" "${pwm_file}_enable" 2>/dev/null)
        if [[ -e "${pwm_file}_enable" && "$(cat "${pwm_file}_enable" 2>/dev/null)" != "1" ]]; then
            echo 1 2>/dev/null >"${pwm_file}_enable"
        fi
        if ! echo "$SAFE_PWM" 2>/dev/null >"$pwm_file"; then
            report+=" ${pwm_file} (write failed)"
        elif [[ "$(cat "$pwm_file" "${pwm_file}_enable" 2>/dev/null)" != "$old_state" ]]; then
            report+=" ${pwm_file} (was ${old_state%%$'\n'*}pwm)"
        fi
    done
    if [[ -n "$report" ]]; then
        logger -t fan-control "SET: Safe speed ${SAFE_PWM}pwm after the end of the daemon:${report}"
    fi
}

if (($# > 0)); then
    run_safe_speed_command
    exit 0
fi

###[ INSTANCE LOCK ]############################################################
# FD held for the daemon's lifetime. flock is the authoritative guard; stale PID
# ps-checks can false-positive on PID reuse. The lock comes before each write to a
# file and before the EXIT trap, because the other instance controls the fans.
# Open the lock FD WITHOUT truncating (>>) so a running instance's PID isn't clobbered
lock_error=""
if { exec 200>>"$PID_FILE"; } 2>/dev/null; then
    lock_status=0
    flock -n 200 2>/dev/null || lock_status=$?
    if ((lock_status == 1)); then
        logger -t fan-control "ALERT: Another instance already holds the lock (PID $(cat "$PID_FILE" 2>/dev/null))"
        exit 1
    fi
    ((lock_status == 0)) || lock_error="flock gave status ${lock_status}"
    echo $$ 2>/dev/null >"$PID_FILE"
else
    lock_error="${PID_FILE} did not open"
fi

trap cleanup_failed_start EXIT

# Two instances are a smaller risk than a hot device without a daemon.
if [[ -n "$lock_error" ]]; then
    logger -t fan-control "WARNING: No instance lock (${lock_error}), continuing without it"
fi

# Create config file if it doesn't exist
if [[ ! -f "$CONFIG_FILE" ]]; then
    logger -t fan-control "CONFIG: Creating new config file"

    # Create directory if it doesn't exist
    config_dir=$(dirname "$CONFIG_FILE")
    if [[ ! -d "$config_dir" ]]; then
        if ! mkdir -p "$config_dir" 2>/dev/null; then
            logger -t fan-control "FATAL: Failed to create config directory: $config_dir"
            exit 1
        fi
    fi

    # Use a temporary file and atomic move to prevent partial writes
    temp_config="${CONFIG_FILE}.tmp"
    if ! cat >"$temp_config" <<-DEFAULTS 2>/dev/null
MIN_PWM=$DEFAULT_MIN_PWM             # Minimum active fan speed (0-255)
MAX_PWM=$DEFAULT_MAX_PWM            # Maximum fan speed (0-255)
MIN_TEMP=$DEFAULT_MIN_TEMP            # Base threshold (°C)
MAX_TEMP=$DEFAULT_MAX_TEMP            # Critical temperature (°C)
HYSTERESIS=$DEFAULT_HYSTERESIS           # Temperature buffer (°C)
CHECK_INTERVAL=$DEFAULT_CHECK_INTERVAL      # Base check interval (seconds)
TAPER_MINS=$DEFAULT_TAPER_MINS          # Cool-down duration (minutes)
FAN_PWM_AUTODETECT=$DEFAULT_FAN_PWM_AUTODETECT  # Auto-detect all active fan PWM channels
FAN_PWM_DEVICE="$DEFAULT_FAN_PWM_DEVICE"  # Single manual path when FAN_PWM_DEVICES is empty
FAN_PWM_DEVICES="$DEFAULT_FAN_PWM_DEVICES"  # PWM paths separated by commas or newlines when FAN_PWM_AUTODETECT is false
OPTIMAL_PWM_FILE="$DEFAULT_OPTIMAL_PWM_FILE"
MAX_PWM_STEP=$DEFAULT_MAX_PWM_STEP        # Max PWM change per adjustment
DEADBAND=$DEFAULT_DEADBAND             # Temp stability threshold (°C)
ALPHA=$DEFAULT_ALPHA               # Smoothing factor, lower values make the smoothed temp follow raw temp more closely (0-100)
LEARNING_RATE=$DEFAULT_LEARNING_RATE        # PWM optimization step size
DRIVE_TEMP_ENABLED=$DEFAULT_DRIVE_TEMP_ENABLED  # auto checks all drives, true checks listed drives, false skips checks
DRIVE_TEMP_DEVICES="$DEFAULT_DRIVE_TEMP_DEVICES"  # Drive paths separated by commas or newlines when DRIVE_TEMP_ENABLED is true
DRIVE_MIN_TEMP=$DEFAULT_DRIVE_MIN_TEMP
DRIVE_MAX_TEMP=$DEFAULT_DRIVE_MAX_TEMP
DRIVE_CHECK_INTERVAL=$DEFAULT_DRIVE_CHECK_INTERVAL
DEFAULTS
    then
        logger -t fan-control "FATAL: Failed to write to temporary config file"
        exit 1
    elif ! mv "$temp_config" "$CONFIG_FILE" 2>/dev/null; then
        logger -t fan-control "FATAL: Failed to create config file"
        rm -f "$temp_config" 2>/dev/null # Clean up the temporary file
        exit 1
    else
        logger -t fan-control "CONFIG: New configuration file created successfully"
    fi
fi

# Not in a function, because a "declare" in the file would then have no effect
read_config_text
eval "$CONFIG_TEXT" 2>/dev/null

# Check if each required parameter is defined, and add missing ones
missing_params=()
missing_values=()
missing_comments=()

# An indented assignment is valid too. An appended default would override it.
config_has_param() {
    [[ $'\n'"$CONFIG_TEXT" =~ $'\n'[[:blank:]]*"$1=" ]]
}

check_param() {
    local param=$1
    local default_value=$2
    local comment=$3

    if ! config_has_param "$param"; then
        # Before the list existed, true checked all drives. Appending an empty
        # list would disable drive checks on the next start.
        if [[ "$param" == DRIVE_TEMP_DEVICES ]]; then
            if [[ "$DRIVE_TEMP_ENABLED" == true ]]; then
                DRIVE_TEMP_ENABLED=auto
            fi
            DRIVE_TEMP_DEVICES=$DEFAULT_DRIVE_TEMP_DEVICES
            return 0
        fi
        logger -t fan-control "CONFIG: Missing parameter detected: $param"
        missing_params+=("$param")
        missing_values+=("$default_value")
        missing_comments+=("$comment")
        # Set the value in the current environment
        eval "${param}=${default_value}"
    fi
}

# Check each parameter
check_param "MIN_PWM" "$DEFAULT_MIN_PWM" "# Minimum active fan speed (0-255)"
check_param "MAX_PWM" "$DEFAULT_MAX_PWM" "# Maximum fan speed (0-255)"
check_param "MIN_TEMP" "$DEFAULT_MIN_TEMP" "# Base threshold (°C)"
check_param "MAX_TEMP" "$DEFAULT_MAX_TEMP" "# Critical temperature (°C)"
check_param "HYSTERESIS" "$DEFAULT_HYSTERESIS" "# Temperature buffer (°C)"
check_param "CHECK_INTERVAL" "$DEFAULT_CHECK_INTERVAL" "# Base check interval (seconds)"
check_param "TAPER_MINS" "$DEFAULT_TAPER_MINS" "# Cool-down duration (minutes)"
check_param "FAN_PWM_AUTODETECT" "$DEFAULT_FAN_PWM_AUTODETECT" "# Auto-detect all active fan PWM channels"
check_param "FAN_PWM_DEVICE" "\"$DEFAULT_FAN_PWM_DEVICE\"" "# Single manual path when FAN_PWM_DEVICES is empty"
check_param "FAN_PWM_DEVICES" "\"$DEFAULT_FAN_PWM_DEVICES\"" "# PWM paths separated by commas or newlines when FAN_PWM_AUTODETECT is false"
if [[ "$FAN_PWM_AUTODETECT" == false && -n "$FAN_PWM_DEVICES" && -n "$FAN_PWM_DEVICE" ]] && config_has_param FAN_PWM_DEVICE; then
    logger -t fan-control "WARNING: Both FAN_PWM_DEVICES and FAN_PWM_DEVICE are set. FAN_PWM_DEVICES takes precedence"
fi
check_param "OPTIMAL_PWM_FILE" "\"$DEFAULT_OPTIMAL_PWM_FILE\"" "# Optimal PWM file path"
check_param "MAX_PWM_STEP" "$DEFAULT_MAX_PWM_STEP" "# Max PWM change per adjustment"
check_param "DEADBAND" "$DEFAULT_DEADBAND" "# Temp stability threshold (°C)"
check_param "ALPHA" "$DEFAULT_ALPHA" "# Smoothing factor (0-100)"
check_param "LEARNING_RATE" "$DEFAULT_LEARNING_RATE" "# PWM optimization step size"
check_param "DRIVE_TEMP_ENABLED" "$DEFAULT_DRIVE_TEMP_ENABLED" "# auto checks all drives, true checks listed drives, false skips checks"
check_param "DRIVE_TEMP_DEVICES" "\"$DEFAULT_DRIVE_TEMP_DEVICES\"" "# Drive paths separated by commas or newlines when DRIVE_TEMP_ENABLED is true"
check_param "DRIVE_MIN_TEMP" "$DEFAULT_DRIVE_MIN_TEMP" "# Drive temperature where PWM floor begins (°C)"
check_param "DRIVE_MAX_TEMP" "$DEFAULT_DRIVE_MAX_TEMP" "# Drive temperature where PWM floor reaches maximum (°C)"
check_param "DRIVE_CHECK_INTERVAL" "$DEFAULT_DRIVE_CHECK_INTERVAL" "# Drive temperature polling interval (seconds)"

if [[ ${#missing_params[@]} -gt 0 ]]; then
    logger -t fan-control "CONFIG: Updating configuration file with ${#missing_params[@]} missing parameters"

    # Create a temporary file
    temp_config="${CONFIG_FILE}.tmp"

    # Copy existing config to temp file
    if ! cp "$CONFIG_FILE" "$temp_config" 2>/dev/null; then
        logger -t fan-control "ERROR: Failed to create temporary config file for update"
        # Continue with current in-memory values, but don't update the file
    else
        # Without a line end after the last setting, the first new one would become a part of it
        if [[ -n "$CONFIG_TEXT" && "$CONFIG_TEXT" != *$'\n' ]]; then
            echo 2>/dev/null >>"$temp_config"
        fi

        # Add each missing parameter
        update_failed=false
        for i in "${!missing_params[@]}"; do
            if ! echo "${missing_params[$i]}=${missing_values[$i]}        ${missing_comments[$i]}" 2>/dev/null >>"$temp_config"; then
                logger -t fan-control "ERROR: Failed to add parameter ${missing_params[$i]} to config file"
                update_failed=true
                break
            fi
        done

        if [ "$update_failed" = true ]; then
            logger -t fan-control "ERROR: Config file update failed"
            rm -f "$temp_config" 2>/dev/null # Clean up the temporary file
        else
            # Replace the original file with the updated one
            if ! mv "$temp_config" "$CONFIG_FILE" 2>/dev/null; then
                logger -t fan-control "ERROR: Failed to update config file"
                rm -f "$temp_config" 2>/dev/null # Clean up the temporary file
            else
                logger -t fan-control "CONFIG: Configuration file updated successfully"
            fi
        fi
    fi
fi

MANUAL_PWM_DEVICES=()
if [[ "$FAN_PWM_AUTODETECT" == false ]]; then
    read_device_list FAN_PWM_DEVICES MANUAL_PWM_DEVICES
fi

###[ CONFIG MIGRATION ]########################################################
# Migrate configs from older versions of fan-control
# This block runs once per upgrade and rewrites the config file with updated
# parameter names, comments, and structure. It is idempotent.
migrate_config() {
    local needs_migration=false
    local migration_reasons=()

    # Migration 1: FAN_PWM_DEVICE pointing to a raw sysfs device path
    # Older versions on UDM-SE required manually setting the raw path.
    # With auto-detection, this is no longer needed — reset to the standard default
    # so users aren't confused by a stale raw path when FAN_PWM_AUTODETECT=true.
    if [[ "$FAN_PWM_AUTODETECT" != "false" ]] && ! config_has_param FAN_PWM_DEVICES &&
        [[ -n "$FAN_PWM_DEVICE" && "$FAN_PWM_DEVICE" != "$DEFAULT_FAN_PWM_DEVICE" ]] &&
        [[ "$FAN_PWM_DEVICE" != "/sys/class/hwmon/hwmon0/pwm1" ]]; then
        migration_reasons+=("FAN_PWM_DEVICE reset to default (was: $FAN_PWM_DEVICE)")
        FAN_PWM_DEVICE="$DEFAULT_FAN_PWM_DEVICE"
        needs_migration=true
    fi

    [[ "$needs_migration" = false ]] && return 0

    for reason in "${migration_reasons[@]}"; do
        logger -t fan-control "MIGRATE: $reason"
    done

    # Rewrite config with migrated values atomically
    local temp_config="${CONFIG_FILE}.tmp"
    if cat >"$temp_config" <<-CONFIG 2>/dev/null
MIN_PWM=$MIN_PWM             # Minimum active fan speed (0-255)
MAX_PWM=$MAX_PWM            # Maximum fan speed (0-255)
MIN_TEMP=$MIN_TEMP            # Base threshold (°C)
MAX_TEMP=$MAX_TEMP            # Critical temperature (°C)
HYSTERESIS=$HYSTERESIS           # Temperature buffer (°C)
CHECK_INTERVAL=$CHECK_INTERVAL      # Base check interval (seconds)
TAPER_MINS=$TAPER_MINS          # Cool-down duration (minutes)
FAN_PWM_AUTODETECT=$FAN_PWM_AUTODETECT  # Auto-detect all active fan PWM channels
FAN_PWM_DEVICE="$FAN_PWM_DEVICE"  # Single manual path when FAN_PWM_DEVICES is empty
FAN_PWM_DEVICES="$FAN_PWM_DEVICES"  # PWM paths separated by commas or newlines when FAN_PWM_AUTODETECT is false
OPTIMAL_PWM_FILE="$OPTIMAL_PWM_FILE"
MAX_PWM_STEP=$MAX_PWM_STEP        # Max PWM change per adjustment
DEADBAND=$DEADBAND             # Temp stability threshold (°C)
ALPHA=$ALPHA               # Smoothing factor (0-100)
LEARNING_RATE=$LEARNING_RATE        # PWM optimization step size
DRIVE_TEMP_ENABLED=$DRIVE_TEMP_ENABLED  # auto checks all drives, true checks listed drives, false skips checks
DRIVE_TEMP_DEVICES="$DRIVE_TEMP_DEVICES"  # Drive paths separated by commas or newlines when DRIVE_TEMP_ENABLED is true
DRIVE_MIN_TEMP=$DRIVE_MIN_TEMP
DRIVE_MAX_TEMP=$DRIVE_MAX_TEMP
DRIVE_CHECK_INTERVAL=$DRIVE_CHECK_INTERVAL
CONFIG
    then
        if mv "$temp_config" "$CONFIG_FILE" 2>/dev/null; then
            logger -t fan-control "MIGRATE: Config file updated successfully"
        else
            logger -t fan-control "MIGRATE: Failed to update config file"
            rm -f "$temp_config" 2>/dev/null
        fi
    else
        logger -t fan-control "MIGRATE: Failed to write temporary config file"
        rm -f "$temp_config" 2>/dev/null
    fi
}

migrate_config

# Validate configuration parameters
validate_config() {
    local param=$1
    local min=$2
    local max=$3
    local default=$4

    normalize_config_number "$param" "$min" "$max" && return 0
    logger -t fan-control "CONFIG: Invalid $param value: ${!param} (should be between $min and $max), using default: $default"
    printf -v "$param" '%s' "$default"
    return 1
}

# Validate numeric parameters
config_changed=false

validate_config "MIN_PWM" 0 255 "$DEFAULT_MIN_PWM" || config_changed=true
validate_config "MAX_PWM" "$MIN_PWM" 255 "$DEFAULT_MAX_PWM" || config_changed=true
validate_config "MIN_TEMP" 30 80 "$DEFAULT_MIN_TEMP" || config_changed=true
validate_config "MAX_TEMP" "$MIN_TEMP" 100 "$DEFAULT_MAX_TEMP" || config_changed=true
validate_config "HYSTERESIS" 1 15 "$DEFAULT_HYSTERESIS" || config_changed=true
validate_config "CHECK_INTERVAL" 5 60 "$DEFAULT_CHECK_INTERVAL" || config_changed=true
validate_config "TAPER_MINS" 1 240 "$DEFAULT_TAPER_MINS" || config_changed=true
validate_config "MAX_PWM_STEP" 1 50 "$DEFAULT_MAX_PWM_STEP" || config_changed=true
validate_config "DEADBAND" 0 10 "$DEFAULT_DEADBAND" || config_changed=true
validate_config "ALPHA" 1 99 "$DEFAULT_ALPHA" || config_changed=true
validate_config "LEARNING_RATE" 1 20 "$DEFAULT_LEARNING_RATE" || config_changed=true
validate_config "DRIVE_MIN_TEMP" 30 90 "$DEFAULT_DRIVE_MIN_TEMP" || config_changed=true
validate_config "DRIVE_MAX_TEMP" 40 95 "$DEFAULT_DRIVE_MAX_TEMP" || config_changed=true
validate_config "DRIVE_CHECK_INTERVAL" 15 600 "$DEFAULT_DRIVE_CHECK_INTERVAL" || config_changed=true
if [[ "$DRIVE_TEMP_ENABLED" != "auto" && "$DRIVE_TEMP_ENABLED" != "true" && "$DRIVE_TEMP_ENABLED" != "false" ]]; then
    logger -t fan-control "CONFIG: Invalid DRIVE_TEMP_ENABLED value: $DRIVE_TEMP_ENABLED, using default: $DEFAULT_DRIVE_TEMP_ENABLED"
    DRIVE_TEMP_ENABLED=$DEFAULT_DRIVE_TEMP_ENABLED
    config_changed=true
fi
if ((DRIVE_MAX_TEMP <= DRIVE_MIN_TEMP)); then
    logger -t fan-control "CONFIG: DRIVE_MAX_TEMP must exceed DRIVE_MIN_TEMP, using defaults"
    DRIVE_MIN_TEMP=$DEFAULT_DRIVE_MIN_TEMP
    DRIVE_MAX_TEMP=$DEFAULT_DRIVE_MAX_TEMP
    config_changed=true
fi

# If any config values were corrected, update the config file
if [ "$config_changed" = true ]; then
    logger -t fan-control "CONFIG: Updating configuration file with corrected values"

    # Create a temporary file
    temp_config="${CONFIG_FILE}.tmp"

    # Write corrected values to temp file
    if ! cat >"$temp_config" <<-CONFIG 2>/dev/null
MIN_PWM=$MIN_PWM             # Minimum active fan speed (0-255)
MAX_PWM=$MAX_PWM            # Maximum fan speed (0-255)
MIN_TEMP=$MIN_TEMP            # Base threshold (°C)
MAX_TEMP=$MAX_TEMP            # Critical temperature (°C)
HYSTERESIS=$HYSTERESIS           # Temperature buffer (°C)
CHECK_INTERVAL=$CHECK_INTERVAL      # Base check interval (seconds)
TAPER_MINS=$TAPER_MINS          # Cool-down duration (minutes)
FAN_PWM_AUTODETECT=$FAN_PWM_AUTODETECT  # Auto-detect all active fan PWM channels
FAN_PWM_DEVICE="$FAN_PWM_DEVICE"  # Single manual path when FAN_PWM_DEVICES is empty
FAN_PWM_DEVICES="$FAN_PWM_DEVICES"  # PWM paths separated by commas or newlines when FAN_PWM_AUTODETECT is false
OPTIMAL_PWM_FILE="$OPTIMAL_PWM_FILE"
MAX_PWM_STEP=$MAX_PWM_STEP        # Max PWM change per adjustment
DEADBAND=$DEADBAND             # Temp stability threshold (°C)
ALPHA=$ALPHA               # Smoothing factor (0-100)
LEARNING_RATE=$LEARNING_RATE        # PWM optimization step size
DRIVE_TEMP_ENABLED=$DRIVE_TEMP_ENABLED  # auto checks all drives, true checks listed drives, false skips checks
DRIVE_TEMP_DEVICES="$DRIVE_TEMP_DEVICES"  # Drive paths separated by commas or newlines when DRIVE_TEMP_ENABLED is true
DRIVE_MIN_TEMP=$DRIVE_MIN_TEMP
DRIVE_MAX_TEMP=$DRIVE_MAX_TEMP
DRIVE_CHECK_INTERVAL=$DRIVE_CHECK_INTERVAL
CONFIG
    then
        logger -t fan-control "ERROR: Failed to write to temporary config file"
        # Continue with current in-memory values, but don't update the file
    elif ! mv "$temp_config" "$CONFIG_FILE" 2>/dev/null; then
        logger -t fan-control "ERROR: Failed to update config file with corrected values"
        rm -f "$temp_config" 2>/dev/null # Clean up the temporary file
    else
        logger -t fan-control "CONFIG: Configuration file updated with corrected values"
    fi
fi

# Derived values
FAN_ACTIVATION_TEMP=$((MIN_TEMP + HYSTERESIS))
TAPER_DURATION=$((TAPER_MINS * 60))
SAFE_PWM=$(((MIN_PWM + MAX_PWM) / 2))

###[ RUNTIME CHECKS ]##########################################################
# Check for ubnt-systool availability
if ! command -v ubnt-systool >/dev/null 2>&1; then
    logger -t fan-control "FATAL: ubnt-systool command not found"
    exit 1
fi

###[ READER JOBS ]##############################################################
# Each hardware read is a background job in its own process group, with a file for
# the output. The loop never waits for the end of a job or of its output, because a
# process that is stuck in the kernel does not react to signals.
declare -A READER_PIDS=()
READ_LIMIT_POLLS=200 # 10 seconds at 0.05 seconds for each poll
READ_POLLS_LEFT=0    # Jobs that start together use one common limit
SENSOR_OUTPUT=""     # Output of the last finished job
STOP_STATUS=0        # Exit status after INT or TERM
SLEEPING=false       # The main loop waits, and an exit is safe at each moment

# The exit out of a trap can leave a bash command in the middle, for example a $(...).
# Bash can then crash in the EXIT trap, before the safe speed is written. So a signal
# only sets the status, and the daemon exits at the next exit_if_stopped.
stop_daemon() {
    STOP_STATUS=$1
    [[ "$SLEEPING" != true ]] || exit_if_stopped
}

exit_if_stopped() {
    ((STOP_STATUS == 0)) && return
    SLEEPING=false # A second signal must not end the cleanup
    exit "$STOP_STATUS"
}

# One wait for a reader job, longer when the job is slow, to start few processes. Do not
# use `read -t` here: it can lose its time limit and block for ever, also without a signal.
wait_for_reader() {
    local polls=10
    local duration=0.5

    case $((READ_LIMIT_POLLS - READ_POLLS_LEFT)) in
        0) polls=1 duration=0.05 ;;
        [12]) polls=2 duration=0.1 ;;
        [3-6]) polls=4 duration=0.2 ;;
    esac
    /bin/sleep "$duration"
    READ_POLLS_LEFT=$((READ_POLLS_LEFT - polls))
    exit_if_stopped
}

# Send a signal to the process group of a job. The subshell is necessary: the kill
# builtin loses memory at each call for a group, which adds up over months.
signal_reader_group() {
    (kill "$1" -- "-$2") 2>/dev/null
}

# Start the job for a sensor. While an old job of the sensor lives, no second one
# starts, or stuck jobs would fill the process table.
start_sensor_read() {
    local sensor=$1
    local old_pid=${READER_PIDS[$sensor]:-}
    shift

    if [[ -n "$old_pid" ]] && signal_reader_group -0 "$old_pid"; then
        return 1
    fi
    [[ -d "$READ_DIR" ]] || mkdir -p "$READ_DIR" 2>/dev/null
    rm -f "$READ_DIR/$sensor" 2>/dev/null
    # An old sample that stays could count as the result of this job.
    [[ ! -e "$READ_DIR/$sensor" ]] || return 1

    # Job control gives the job its own process group. The job must not inherit the
    # instance lock, because a stuck job would keep it after a restart.
    set -m
    "$@" 2>/dev/null >"$READ_DIR/$sensor" </dev/null 200>&- &
    READER_PIDS[$sensor]=$!
    set +m
}

# Wait for the job of a sensor, set SENSOR_OUTPUT and return the exit status of the
# tool. A job that reaches the limit or writes nothing gives status 1. Call this
# function directly and not in $(...), because it changes global variables.
finish_sensor_read() {
    local sensor=$1
    local pid=${READER_PIDS[$sensor]}
    local exit_status=0

    SENSOR_OUTPUT=""
    while kill -0 "$pid" 2>/dev/null; do
        if ((READ_POLLS_LEFT <= 0)); then
            disown "$pid" 2>/dev/null
            signal_reader_group -KILL "$pid"
            rm -f "$READ_DIR/$sensor" 2>/dev/null
            return 1
        fi
        wait_for_reader
    done
    wait "$pid" 2>/dev/null || exit_status=$?
    # A child of the tool can remain, and it would block the next read. The number
    # of an empty group is forgotten, because a different process can get it.
    if signal_reader_group -0 "$pid"; then
        signal_reader_group -KILL "$pid"
    else
        READER_PIDS[$sensor]=""
    fi
    SENSOR_OUTPUT=$(cat "$READ_DIR/$sensor" 2>/dev/null)
    rm -f "$READ_DIR/$sensor" 2>/dev/null
    [[ -n "$SENSOR_OUTPUT" ]] || return 1
    return "$exit_status"
}

read_cpu_temperature() {
    READ_POLLS_LEFT=$READ_LIMIT_POLLS
    SENSOR_OUTPUT=""
    start_sensor_read cpu ubnt-systool cputemp && finish_sensor_read cpu
}

###[ PWM DEVICE DETECTION ]####################################################
# Detect writable fan PWM channels and retain their availability state.
# A zero-RPM reading is not proof that a channel has no fan: a fan can be stopped
# at startup, and excluding one can leave a fan permanently uncontrolled.
detect_pwm_devices() {
    local candidates=()
    local writable=()
    local previous_devices=("${CONTROLLED_PWM_DEVICES[@]}")
    local pwm_file
    local known_pwm
    local candidate_known
    local candidate_present
    local is_initial_detection=false
    local devices_changed=false

    if [[ "$PWM_DETECTION_INITIALIZED" == false ]]; then
        is_initial_detection=true
    fi

    if [[ "$FAN_PWM_AUTODETECT" == false ]]; then
        candidates=("${MANUAL_PWM_DEVICES[@]}")
    else
        # Strategy 1: class directories (UCG-Max, UNVR)
        for pwm_file in "$HWMON_BASE"/hwmon*/pwm[1-9]; do
            [[ -e "$pwm_file" ]] && candidates+=("$pwm_file")
        done

        # Strategy 2: raw device paths (UDM-SE)
        if ((${#candidates[@]} == 0)); then
            if [[ "$is_initial_detection" == true ]]; then
                logger -t fan-control "DETECT: No pwm in hwmon class dirs, falling back to raw device paths"
            fi
            for hwmon_dir in "$HWMON_BASE"/hwmon*; do
                local dev_path
                dev_path=$(readlink -f "$hwmon_dir/device" 2>/dev/null) || continue
                for pwm_file in "$dev_path"/pwm[1-9]; do
                    [[ -e "$pwm_file" ]] && candidates+=("$pwm_file")
                done
            done
        fi
    fi

    if [[ ${#candidates[@]} -eq 0 && "$is_initial_detection" == true ]]; then
        logger -t fan-control "FATAL: No PWM devices found"
        exit 1
    fi

    # Keep checking paths seen before: an absent PWM file must be reported as an
    # exclusion instead of silently disappearing from the controlled set.
    for known_pwm in "${KNOWN_PWM_DEVICES[@]}"; do
        candidate_present=false
        for pwm_file in "${candidates[@]}"; do
            if [[ "$known_pwm" == "$pwm_file" ]]; then
                candidate_present=true
                break
            fi
        done
        if [[ "$candidate_present" == false ]]; then
            candidates+=("$known_pwm")
        fi
    done

    # Filter candidates to channels whose writable state can be proven.
    for pwm_file in "${candidates[@]}"; do
        # Test actual writability by writing the current value back
        # (sysfs file permissions are unreliable — a file may show 644 but still be writable by root)
        local current_val
        if ! current_val=$(cat "$pwm_file" 2>/dev/null); then
            if [[ "${PWM_DEVICE_STATUS[$pwm_file]:-}" != "excluded" ]]; then
                log_limited device "DETECT: ${pwm_file} unavailable, excluding"
                devices_changed=true
            fi
            PWM_DEVICE_STATUS["$pwm_file"]="excluded"
            continue
        fi
        set_manual_mode "$pwm_file"
        if ! echo "$current_val" 2>/dev/null >"$pwm_file"; then
            if [[ "${PWM_DEVICE_STATUS[$pwm_file]:-}" != "excluded" ]]; then
                log_limited device "DETECT: ${pwm_file} unavailable, excluding"
                devices_changed=true
            fi
            PWM_DEVICE_STATUS["$pwm_file"]="excluded"
            continue
        fi
        writable+=("$pwm_file")

        candidate_known=false
        for known_pwm in "${KNOWN_PWM_DEVICES[@]}"; do
            if [[ "$known_pwm" == "$pwm_file" ]]; then
                candidate_known=true
                break
            fi
        done
        if [[ "$candidate_known" == false ]]; then
            KNOWN_PWM_DEVICES+=("$pwm_file")
        fi
    done

    if [[ "$is_initial_detection" == true ]]; then
        if [[ ${#writable[@]} -eq 0 ]]; then
            logger -t fan-control "FATAL: No writable PWM devices found"
            exit 1
        fi

        # MAX_PWM never slows a fan that was already cooling a hot device. Two
        # seconds clears the measured one-second RPM registration point without
        # waiting for the six-second settling time.
        for pwm_file in "${writable[@]}"; do
            if ! echo "$MAX_PWM" 2>/dev/null >"$pwm_file"; then
                log_limited device "DETECT: ${pwm_file} unavailable, excluding"
                PWM_DEVICE_STATUS["$pwm_file"]="excluded"
            fi
        done
        logger -t fan-control "DETECT: Probing writable PWM channels at ${MAX_PWM}pwm for 2s"
        sleep 2
    fi

    CONTROLLED_PWM_DEVICES=()
    for pwm_file in "${writable[@]}"; do
        local pwm_dir
        pwm_dir=$(dirname "$pwm_file")
        local pwm_name
        pwm_name=$(basename "$pwm_file")
        local fan_num="${pwm_name#pwm}"
        local fan_input="${pwm_dir}/fan${fan_num}_input"
        local rpm=0

        [[ -f "$fan_input" ]] && rpm=$(cat "$fan_input" 2>/dev/null || echo 0)

        if [[ "${PWM_DEVICE_STATUS[$pwm_file]:-}" == "excluded" ]]; then
            log_limited device "DETECT: ${pwm_file} writable again, including"
            devices_changed=true
            if ((LAST_PWM >= 0)); then
                if ! echo "$LAST_PWM" 2>/dev/null >"$pwm_file"; then
                    log_limited device "ERROR: Failed to restore PWM device $pwm_file after detection"
                    PWM_DEVICE_STATUS["$pwm_file"]="excluded"
                    continue
                fi
            fi
        fi
        PWM_DEVICE_STATUS["$pwm_file"]="controlled"
        CONTROLLED_PWM_DEVICES+=("$pwm_file")

        if [[ "$is_initial_detection" == true ]]; then
            if ((rpm > 0)); then
                logger -t fan-control "DETECT: ${pwm_file} -> fan${fan_num} = ${rpm} RPM (active)"
            else
                logger -t fan-control "DETECT: ${pwm_file} -> fan${fan_num} = 0 RPM (unknown, controlled)"
            fi
        fi
    done

    if [[ ${#CONTROLLED_PWM_DEVICES[@]} -eq 0 ]]; then
        if [[ "$is_initial_detection" == true ]]; then
            logger -t fan-control "FATAL: No writable PWM devices found"
            exit 1
        fi
        log_limited device "ERROR: No writable PWM devices found during periodic detection"
    fi

    if [[ ${#previous_devices[@]} -ne ${#CONTROLLED_PWM_DEVICES[@]} ]]; then
        devices_changed=true
    else
        for pwm_file in "${!CONTROLLED_PWM_DEVICES[@]}"; do
            if [[ "${CONTROLLED_PWM_DEVICES[$pwm_file]}" != "${previous_devices[$pwm_file]}" ]]; then
                devices_changed=true
                break
            fi
        done
    fi

    if [[ "$is_initial_detection" == true || "$devices_changed" == true ]]; then
        log_limited device "DETECT: Controlling ${#CONTROLLED_PWM_DEVICES[@]} fan(s): ${CONTROLLED_PWM_DEVICES[*]}"
    fi
    PWM_DETECTION_INITIALIZED=true
}

# Determine PWM devices to control
CONTROLLED_PWM_DEVICES=()
KNOWN_PWM_DEVICES=("${MANUAL_PWM_DEVICES[@]}") # Include a late channel in the safe-speed write
declare -A PWM_DEVICE_STATUS=()
PWM_DETECTION_INITIALIZED=false
PWM_RECHECK_LOOPS=10
# Keep a single manual path active even if it disappears during a recheck.
if [[ "$FAN_PWM_AUTODETECT" == false && -z "$FAN_PWM_DEVICES" ]]; then
    FAN_PWM_DEVICE=${FAN_PWM_DEVICE:-$DEFAULT_FAN_PWM_DEVICE}
    # Manual override — validate the configured single device
    logger -t fan-control "DETECT: Auto-detect disabled, using configured device: $FAN_PWM_DEVICE"
    _current_val=$(cat "$FAN_PWM_DEVICE" 2>/dev/null) || {
        logger -t fan-control "FATAL: PWM device $FAN_PWM_DEVICE not readable"
        exit 1
    }
    set_manual_mode "$FAN_PWM_DEVICE"
    if ! echo "$_current_val" 2>/dev/null >"$FAN_PWM_DEVICE"; then
        logger -t fan-control "FATAL: PWM device $FAN_PWM_DEVICE not writable"
        exit 1
    fi
    unset _current_val
    CONTROLLED_PWM_DEVICES=("$FAN_PWM_DEVICE")
else
    if [[ "$FAN_PWM_AUTODETECT" == false ]]; then
        logger -t fan-control "DETECT: Auto-detect disabled, using configured devices: ${MANUAL_PWM_DEVICES[*]}"
    fi
    detect_pwm_devices
fi

# Ensure directories for state files exist
state_dirs=("$(dirname "$OPTIMAL_PWM_FILE")")
# Each sensor read creates READ_DIR. A failure there is not fatal: no read succeeds
# then, and the fail-safe sets MAX_PWM.
if [[ "$TEMP_STATE_FILE" != "$READ_DIR/temp_state" ]]; then
    state_dirs+=("$(dirname "$TEMP_STATE_FILE")")
fi
mkdir -p "${state_dirs[@]}" || {
    logger -t fan-control "FATAL: Failed to create required directories"
    exit 1
}

# Older versions kept the saved temperature beside the config.
if [[ -z "${FAN_CONTROL_TEMP_STATE_FILE:-}" ]]; then
    rm -f "$(dirname "$CONFIG_FILE")/temp_state" 2>/dev/null
fi

# Nothing else cools the device after a stop, and systemd can fail to start the
# daemon again. The known devices include every controlled channel, also those
# temporarily excluded at the last detection.
cleanup() {
    local pid
    write_safe_speed "${CONTROLLED_PWM_DEVICES[@]}" "${KNOWN_PWM_DEVICES[@]}"
    for pid in "${READER_PIDS[@]}"; do
        [[ -n "$pid" ]] && signal_reader_group -KILL "$pid"
    done
    rm -f "$PID_FILE" 2>/dev/null
}
trap cleanup EXIT
trap 'stop_daemon 130' INT
trap 'stop_daemon 143' TERM

###[ CORE FUNCTIONALITY ]######################################################
# State definitions
STATE_OFF=0       # Fan completely off
STATE_TAPER=1     # Cooling down period before turning off
STATE_ACTIVE=2    # Normal operation with temperature-based fan speed
STATE_EMERGENCY=3 # Critical temperature, maximum fan speed

# Runtime variables
CURRENT_STATE=$STATE_OFF
TAPER_START=0        # Timestamp when taper mode started
LAST_PWM=-1          # Last PWM value set
WANTED_PWM=-1        # Last PWM value decided, also when a channel refused it
SMOOTHED_TEMP=50     # Current smoothed temperature
SMOOTHED_EXACT=""    # The same value with its fraction, empty before the first calculation
LAST_ADJUSTMENT=0    # Timestamp of last PWM optimization
LAST_AVG_TEMP=0      # Previous temperature (for deadband calculations)
TEMP_READ_FAILURES=0 # Track consecutive temperature reading failures
CPU_WAS_READABLE=false
TEMP_FAILURE_LOGGED=false # A failure line without a recovery line after it
TEMP_FAILURE_LAST_LINE=0  # Uptime of the last failure line
TEMP_FAILURE_WINDOW=0     # Uptime at the start of the current hour of failure lines
TEMP_FAILURE_LINES=0      # Failure lines in that hour
TEMP_FAILURE_MAX_LINES=30
MANUAL_DRIVE_DEVICES=()
if [[ "$DRIVE_TEMP_ENABLED" == true ]]; then
    read_device_list DRIVE_TEMP_DEVICES MANUAL_DRIVE_DEVICES
    if ((${#MANUAL_DRIVE_DEVICES[@]} == 0)); then
        logger -t fan-control "WARNING: No valid paths in DRIVE_TEMP_DEVICES, skipping drive checks"
    else
        logger -t fan-control "CONFIG: Checking drive temperatures on ${MANUAL_DRIVE_DEVICES[*]}"
    fi
fi
DRIVE_DEVICES=()
DRIVE_METHODS=()
DRIVE_READ_FAILURE_LOGGED=()
DRIVE_LAST_GOOD_TEMPS=() # Empty for a drive that never gave a reading since the start
DRIVE_FAILED_CHECKS=()   # Consecutive failed checks of each drive that was readable
DRIVE_INODES=()          # Inode of each device node, empty until it is known
DRIVE_GONE_CHECKS=()     # Consecutive checks without the device node
DRIVE_GONE_LIMIT=10      # A drive that is gone for this many checks leaves the list
DRIVE_READ_FAILURES=0    # The highest value in DRIVE_FAILED_CHECKS
DRIVE_TEMP=0
DRIVE_WARNING_TEMP="unknown"
DRIVE_PWM_FLOOR=0
DRIVE_FLOOR_DEVICE=""
DRIVE_LAST_FLOOR_DEVICE=""
DRIVE_LAST_FLOOR_TEMP=0
DRIVE_LAST_FLOOR_PWM=0
DRIVE_LAST_CHECK="" # Uptime in seconds, empty before the first check
DRIVE_ALL_READ_FAILURE_LOGGED=false
DRIVE_WAS_READABLE=false       # At least one drive gave a reading since the start
DRIVE_CHECKS_WITHOUT_READING=0 # Consecutive checks in which no drive gave a reading
DRIVE_FAILSAFE_CHECKS=3
MIN_VALID_TEMP=5 # A lower reading (°C) is a broken sensor: such sensors answer 0
LOG_TEMP_CHANGE_THRESHOLD=2
LOG_SPEED_CHANGE_THRESHOLD=5 # For CALC and DEADBAND: a SET line shows each speed change
LAST_LOGGED_RAW_TEMP=""
LAST_LOGGED_SMOOTHED_TEMP=""
LAST_LOGGED_RAW_SMOOTH_DELTA=""
LAST_LOGGED_CALC_TEMP=""
LAST_LOGGED_DEADBAND_TEMP=""
LAST_LOGGED_TAPER_MINS=""

# Function to safely write to a file using atomic operations
atomic_write_file() {
    local target_file="$1"
    local content="$2"
    local temp_file="${target_file}.tmp"

    if ! echo "$content" 2>/dev/null >"$temp_file"; then
        log_limited device "ERROR: Failed to write to temporary file for $target_file"
        return 1
    elif ! mv "$temp_file" "$target_file" 2>/dev/null; then
        log_limited device "ERROR: Failed to update file $target_file"
        rm -f "$temp_file" 2>/dev/null # Clean up the temporary file
        return 1
    fi
    return 0
}

# Initialize smoothed temp from state file or raw temp
read_cpu_temperature
raw_temp=50
if [[ "$SENSOR_OUTPUT" =~ ^([0-9]+)(\.[0-9]+)?$ ]] && ((10#${BASH_REMATCH[1]} >= MIN_VALID_TEMP)); then
    raw_temp=$((10#${BASH_REMATCH[1]}))
fi
if [[ -f "$TEMP_STATE_FILE" ]]; then
    saved_temp=$(cat "$TEMP_STATE_FILE" 2>/dev/null)
    # Validate saved temperature is a number and within reasonable range
    if [[ "$saved_temp" =~ ^[0-9]+$ ]] && ((saved_temp >= 20 && saved_temp <= 100)); then
        # Don't use saved temp if it's too far from current raw temp (prevents large jumps)
        # Compute the real absolute difference |saved - raw| — the previous
        # `${saved_temp#-} - ${raw_temp#-}` form only stripped a leading minus
        # from each operand independently and did NOT take |saved - raw|, so a
        # hot restart with a stale low saved temp (raw > saved) always passed
        # the < 15 guard and re-initialised SMOOTHED_TEMP to the stale value,
        # potentially keeping the fan OFF on a hot boot until the next loop tick.
        init_delta=$((saved_temp - raw_temp))
        ((init_delta < 0)) && init_delta=$((-init_delta))
        if ((init_delta < 15)); then
            # A lower saved value would keep the fans off on a device that became warm
            SMOOTHED_TEMP=$((saved_temp > raw_temp ? saved_temp : raw_temp))
            logger -t fan-control "INIT: Loaded saved temp=${SMOOTHED_TEMP}°C | Raw=${raw_temp}°C"
        else
            SMOOTHED_TEMP=$raw_temp
            logger -t fan-control "INIT: Discarded saved temp=${saved_temp}°C (too far from raw=${raw_temp}°C)"
        fi
    else
        SMOOTHED_TEMP=$raw_temp
        logger -t fan-control "INIT: Invalid saved temp=${saved_temp}°C, using raw=${raw_temp}°C"
    fi
else
    SMOOTHED_TEMP=$raw_temp
    logger -t fan-control "INIT: No saved temp, using raw=${raw_temp}°C"
fi

# MUST be called directly, never via $(...) — state must persist in the parent shell.
has_meaningful_temp_change() {
    local current_temp=$1
    local last_logged_temp=$2
    local threshold=${3:-$LOG_TEMP_CHANGE_THRESHOLD}

    if [[ -z "$last_logged_temp" ]]; then
        return 0
    fi

    local temp_delta=$((current_temp - last_logged_temp))
    if ((temp_delta < 0)); then
        temp_delta=$((-temp_delta))
    fi

    if ((temp_delta >= threshold)); then
        return 0
    fi
    return 1
}

# A sensor can fail for days, or at each second read, and the unit limits the log
# lines of one day. MUST be called directly, never via $(...).
log_temp_failure() {
    local message="Failed to read temperature (attempt $TEMP_READ_FAILURES)"

    read_uptime
    if ((UPTIME_NOW - TEMP_FAILURE_WINDOW >= 3600)); then
        TEMP_FAILURE_WINDOW=$UPTIME_NOW
        TEMP_FAILURE_LINES=0
    fi
    if ((TEMP_READ_FAILURES > 3)); then
        ((UPTIME_NOW - TEMP_FAILURE_LAST_LINE >= 3600)) || return
        message="Temperature reads still fail (attempt $TEMP_READ_FAILURES)"
    elif ((TEMP_FAILURE_LINES >= TEMP_FAILURE_MAX_LINES)); then
        return
    fi

    TEMP_FAILURE_LINES=$((TEMP_FAILURE_LINES + 1))
    if ((TEMP_FAILURE_LINES == TEMP_FAILURE_MAX_LINES)); then
        message+=" - no more failure lines for up to 1 hour"
    fi
    logger -t fan-control "ERROR: $message"
    TEMP_FAILURE_LAST_LINE=$UPTIME_NOW
    TEMP_FAILURE_LOGGED=true
}

get_smoothed_temp() {
    local raw_temp_output
    read_cpu_temperature
    raw_temp_output=$SENSOR_OUTPUT
    local raw_temp
    local previous=$SMOOTHED_TEMP

    # Check if we got valid output
    if ! [[ "$raw_temp_output" =~ ^[0-9]+(\.[0-9]+)?$ ]] ||
        ((10#${raw_temp_output%%.*} < MIN_VALID_TEMP)); then
        TEMP_READ_FAILURES=$((TEMP_READ_FAILURES + 1))
        log_temp_failure
        # Use last known temperature — fail-safe decision is in update_fan_state
        raw_temp=$SMOOTHED_TEMP
    else
        if [[ "$TEMP_FAILURE_LOGGED" == true ]]; then
            logger -t fan-control "FIXED: Temperature reads work again (failures: $TEMP_READ_FAILURES)"
            TEMP_FAILURE_LOGGED=false
        fi
        # Reset failure counter on successful read
        TEMP_READ_FAILURES=0
        raw_temp=$((10#${raw_temp_output%%.*}))
        # When the reads at the start failed, the start value 50 says nothing about the CPU
        if [[ "$CPU_WAS_READABLE" == false ]] && ((raw_temp > SMOOTHED_TEMP)); then
            SMOOTHED_TEMP=$raw_temp
            SMOOTHED_EXACT=$raw_temp
        fi
        CPU_WAS_READABLE=true
    fi

    # Calculate new smoothed temperature using exponential smoothing formula:
    # smoothed_temp = (α × previous_smooth + (100 - α) × raw_temp) / 100
    # where α (ALPHA) controls how much weight to give to previous vs. new readings
    # Use awk for floating-point arithmetic. The fraction must stay between the loops,
    # or a high ALPHA makes each change so small that the rounding removes it.
    # The C locale keeps the decimal point.
    local smoothed
    smoothed=$(LC_ALL=C awk "BEGIN { s = ($ALPHA * ${SMOOTHED_EXACT:-$SMOOTHED_TEMP} + (100 - $ALPHA) * $raw_temp) / 100; printf \"%.6f %.0f\", s, s }")
    # A failed calculation must not hide the reading
    [[ "$smoothed" =~ ^[0-9]+\.[0-9]+\ [0-9]+$ ]] || smoothed="$raw_temp $raw_temp"
    SMOOTHED_EXACT=${smoothed% *}
    SMOOTHED_TEMP=${smoothed#* }

    # Safety check: If raw and smoothed temps differ by more than 20°C, reset smoothed temp
    local temp_diff=$((raw_temp - SMOOTHED_TEMP))
    if ((${temp_diff#-} > 20)); then
        log_limited state "ALERT: Large temp difference detected (${temp_diff}°C) - resetting smoothed temp"
        SMOOTHED_TEMP=$raw_temp
        SMOOTHED_EXACT=$raw_temp
    fi

    # The smoothing must not delay an emergency. The smoothed value itself moves, so
    # that it must fall by HYSTERESIS before the emergency ends.
    if ((raw_temp >= MAX_TEMP && SMOOTHED_TEMP < MAX_TEMP)); then
        SMOOTHED_TEMP=$raw_temp
        SMOOTHED_EXACT=$raw_temp
    fi

    # Save smoothed temp to state file (only if it changed significantly)
    if ((${SMOOTHED_TEMP#-} - ${previous#-} != 0)); then
        atomic_write_file "$TEMP_STATE_FILE" "$SMOOTHED_TEMP"
    fi

    local raw_smooth_delta=$((raw_temp - SMOOTHED_TEMP))
    if ((raw_smooth_delta < 0)); then
        raw_smooth_delta=$((-raw_smooth_delta))
    fi

    local smoothing_progress=false
    # A large raw jump can settle by one final degree; keep that convergence
    # visible without treating a one-degree raw flutter as new information.
    if [[ "$raw_temp" == "$LAST_LOGGED_RAW_TEMP" && -n "$LAST_LOGGED_RAW_SMOOTH_DELTA" ]] &&
        ((raw_smooth_delta < LAST_LOGGED_RAW_SMOOTH_DELTA)); then
        smoothing_progress=true
    fi

    local temp_log="TEMP:  RAW=${raw_temp}°C | SMOOTH=${SMOOTHED_TEMP}°C | DELTA=$((raw_temp - SMOOTHED_TEMP))°C"
    if has_meaningful_temp_change "$raw_temp" "$LAST_LOGGED_RAW_TEMP" ||
        has_meaningful_temp_change "$SMOOTHED_TEMP" "$LAST_LOGGED_SMOOTHED_TEMP" ||
        [[ "$smoothing_progress" == true ]]; then
        log_limited loop "$temp_log"
        LAST_LOGGED_RAW_TEMP=$raw_temp
        LAST_LOGGED_SMOOTHED_TEMP=$SMOOTHED_TEMP
        LAST_LOGGED_RAW_SMOOTH_DELTA=$raw_smooth_delta
    fi
}

calculate_speed() {
    local avg_temp=$1
    local temp_range=$((MAX_TEMP - FAN_ACTIVATION_TEMP))
    local temp_diff=$((avg_temp - FAN_ACTIVATION_TEMP))

    # Clamp to zero below the activation temperature: temp_diff is squared below,
    # which discards the sign, so a negative diff would otherwise re-inflate PWM
    # symmetrically with heating — making the fan speed up as the device cools (#26).
    if ((temp_diff < 0)); then
        temp_diff=0
    fi

    # Prevent division by zero
    ((temp_range > 0)) || temp_range=1

    # Quadratic response curve calculation:
    # PWM = MIN_PWM + (temp_diff²/temp_range²) * (MAX_PWM - MIN_PWM)
    # The formula is multiplied by 20 and divided by 10 to improve integer math precision
    local speed=$(((temp_diff * temp_diff * (MAX_PWM - MIN_PWM) * 20) / (temp_range * temp_range * 10)))
    speed=$((speed + MIN_PWM))

    # Ensure speed doesn't exceed MAX_PWM
    speed=$((speed > MAX_PWM ? MAX_PWM : speed))

    echo "$speed"
}

log_calculation() {
    local avg_temp=$1
    local speed=$2
    local temp_range=$((MAX_TEMP - FAN_ACTIVATION_TEMP))
    local temp_diff=$((avg_temp - FAN_ACTIVATION_TEMP))

    if ((temp_diff < 0)); then
        temp_diff=0
    fi
    if ((temp_range <= 0)); then
        temp_range=1
    fi

    local calc_log="CALC: temp_diff=${temp_diff}°C | range=${temp_range}°C | speed=${speed}pwm"
    if has_meaningful_temp_change "$avg_temp" "$LAST_LOGGED_CALC_TEMP" "$LOG_SPEED_CHANGE_THRESHOLD"; then
        log_limited loop "$calc_log"
        LAST_LOGGED_CALC_TEMP=$avg_temp
    fi
}

log_deadband() {
    local avg_temp=$1
    local message=$2

    if has_meaningful_temp_change "$avg_temp" "$LAST_LOGGED_DEADBAND_TEMP" "$LOG_SPEED_CHANGE_THRESHOLD"; then
        log_limited loop "DEADBAND:  $message"
        LAST_LOGGED_DEADBAND_TEMP=$avg_temp
    fi
}

json_number() {
    local json="$1"
    local field="$2"

    printf '%s\n' "$json" | sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\\([0-9][0-9]*\\).*/\\1/p" | sed -n '1p'
}

json_object_number() {
    local json="$1"
    local object="$2"
    local field="$3"

    printf '%s\n' "$json" | sed -n "/\"${object}\"[[:space:]]*:[[:space:]]*{/,/}/ { s/.*\"${field}\"[[:space:]]*:[[:space:]]*\\([0-9][0-9]*\\).*/\\1/p; }" | sed -n '1p'
}

# Start the reader job of a drive. The method is nvme or smartctl.
start_drive_read() {
    local device=$1
    local method=$2

    [[ -e "$device" ]] || return 1
    if [[ "$method" == "nvme" ]]; then
        start_sensor_read "${device##*/}" nvme smart-log -o json "$device"
    else
        start_sensor_read "${device##*/}" smartctl -j -a "$device"
    fi
}

# Wait for the reader job of a drive and set DRIVE_READ_TEMP.
finish_drive_read() {
    local device=$1
    local method=$2
    local raw_temp
    local exit_status=0

    finish_sensor_read "${device##*/}" || exit_status=$?
    if [[ "$method" == "nvme" ]]; then
        ((exit_status == 0)) || return 1
        raw_temp=$(json_number "$SENSOR_OUTPUT" "temperature")
        [[ "$raw_temp" =~ ^[0-9]+$ ]] || return 1
        # nvme-cli reports SMART temperatures in Kelvin; smartctl uses Celsius.
        raw_temp=$((raw_temp - 273))
    else
        # Bit 0 is a bad command line and bit 1 is a device that did not open. The
        # higher bits report faults in the drive and its logs, also old ones, beside
        # a good temperature.
        (((exit_status & 3) == 0)) || return 1
        raw_temp=$(json_number "$SENSOR_OUTPUT" "current")
        [[ "$raw_temp" =~ ^[0-9]+$ ]] || return 1
    fi
    ((raw_temp >= MIN_VALID_TEMP && raw_temp <= 120)) || return 1
    DRIVE_READ_TEMP=$raw_temp
}

# Try smartctl for an NVMe drive after its nvme job failed. A hung nvme job used the
# common limit, so this job gets its own.
retry_drive_with_smartctl() {
    local device=$1
    local pid=${READER_PIDS[${device##*/}]}

    READ_POLLS_LEFT=$READ_LIMIT_POLLS
    # A killed job needs a moment to end, and no second job starts before that.
    while ((READ_LIMIT_POLLS - READ_POLLS_LEFT < 20)) && [[ -n "$pid" ]] && signal_reader_group -0 "$pid"; do
        wait_for_reader
    done
    READ_POLLS_LEFT=$READ_LIMIT_POLLS
    start_drive_read "$device" "smartctl" && finish_drive_read "$device" "smartctl"
}

# Read the warning temperature after the first good reading. For smartctl, it is in
# the output of that reading.
read_drive_warning_temperature() {
    local device=$1
    local method=$2
    local warning_temp=""

    if [[ "$method" == "nvme" ]]; then
        if start_sensor_read "${device##*/}" nvme id-ctrl -o json "$device" &&
            finish_sensor_read "${device##*/}"; then
            warning_temp=$(json_number "$SENSOR_OUTPUT" "wctemp")
        fi
        if [[ "$warning_temp" =~ ^[0-9]+$ ]] && ((warning_temp >= 273)); then
            warning_temp=$((warning_temp - 273))
        fi
    else
        warning_temp=$(json_object_number "$SENSOR_OUTPUT" "nvme_composite_temperature_threshold" "warning")
    fi
    DRIVE_WARNING_TEMP=${warning_temp:-unknown}
}

calculate_drive_pwm_floor() {
    local drive_range=$((DRIVE_MAX_TEMP - DRIVE_MIN_TEMP))

    if ((DRIVE_TEMP <= DRIVE_MIN_TEMP)); then
        DRIVE_PWM_FLOOR=0
    elif ((DRIVE_TEMP >= DRIVE_MAX_TEMP)); then
        DRIVE_PWM_FLOOR=$MAX_PWM
    else
        DRIVE_PWM_FLOOR=$((MIN_PWM + ((DRIVE_TEMP - DRIVE_MIN_TEMP) * (MAX_PWM - MIN_PWM) / drive_range)))
    fi
}

# Set the state of a drive that gave no reading yet.
reset_drive() {
    local index=$1

    DRIVE_METHODS[index]="smartctl"
    if [[ "${DRIVE_DEVICES[$index]}" == "$DRIVE_DEV_DIR"/nvme*n* ]]; then
        DRIVE_METHODS[index]="nvme"
    fi
    DRIVE_READ_FAILURE_LOGGED[index]=false
    DRIVE_LAST_GOOD_TEMPS[index]=""
    DRIVE_FAILED_CHECKS[index]=0
    DRIVE_INODES[index]=""
}

remove_drive() {
    local index=$1

    unset "DRIVE_DEVICES[$index]" "DRIVE_METHODS[$index]" "DRIVE_READ_FAILURE_LOGGED[$index]" \
        "DRIVE_LAST_GOOD_TEMPS[$index]" "DRIVE_FAILED_CHECKS[$index]" \
        "DRIVE_INODES[$index]" "DRIVE_GONE_CHECKS[$index]"
}

# Forget the old drive when its device node is gone or is a new one, because a
# different drive can get the same name.
check_drive_nodes() {
    local index
    local device
    local inode
    local nodes=()
    local -A inodes=()

    for device in "${DRIVE_DEVICES[@]}"; do
        [[ -e "$device" ]] && nodes+=("$device")
    done
    if ((${#nodes[@]} > 0)); then
        while read -r inode device; do
            inodes[$device]=$inode
        done < <(stat -c '%i %n' "${nodes[@]}" 2>/dev/null)
    fi

    for index in "${!DRIVE_DEVICES[@]}"; do
        device=${DRIVE_DEVICES[$index]}
        if [[ ! -e "$device" ]]; then
            if ((DRIVE_GONE_CHECKS[index] == 0)); then
                # A device that never gave a reading, such as a USB stick, is no loss.
                if [[ -z "${DRIVE_LAST_GOOD_TEMPS[$index]}" ]]; then
                    remove_drive "$index"
                    continue
                fi
                reset_drive "$index"
            fi
            DRIVE_GONE_CHECKS[index]=$((DRIVE_GONE_CHECKS[index] + 1))
            if ((DRIVE_GONE_CHECKS[index] >= DRIVE_GONE_LIMIT)); then
                logger -t fan-control "DRIVE: ${device} is gone for ${DRIVE_GONE_LIMIT} checks; removing it from the list"
                remove_drive "$index"
            fi
            continue
        fi

        # An inode that is not known says nothing about the drive.
        inode=${inodes[$device]:-}
        if [[ -n "$inode" && -n "${DRIVE_INODES[$index]}" && "$inode" != "${DRIVE_INODES[$index]}" ]]; then
            reset_drive "$index"
        fi
        DRIVE_GONE_CHECKS[index]=0
        [[ -n "$inode" ]] && DRIVE_INODES[index]=$inode
    done
}

# Find new device nodes. Disks can come later than the daemon after a power cut.
detect_drives() {
    local device
    local known
    local indexes
    local index
    local candidates=()

    if [[ "$DRIVE_TEMP_ENABLED" == true ]]; then
        candidates=("${MANUAL_DRIVE_DEVICES[@]}")
    else
        candidates=("$DRIVE_DEV_DIR"/nvme?n? "$DRIVE_DEV_DIR"/sd?)
    fi
    for device in "${candidates[@]}"; do
        [[ -e "$device" ]] || continue
        for known in "${DRIVE_DEVICES[@]}"; do
            [[ "$known" == "$device" ]] && continue 2
        done
        DRIVE_DEVICES+=("$device")
        indexes=("${!DRIVE_DEVICES[@]}") # Has gaps after a removal
        index=${indexes[-1]}
        reset_drive "$index"
        DRIVE_GONE_CHECKS[index]=0
    done
}

update_drive_temperature() {
    local index
    local device
    local job_started=()
    local drive_read_ok=false
    local hottest_index=-1
    local last_good_temp
    local any_read_ok=false
    local warning_temp_display
    local previous_floor=$DRIVE_PWM_FLOOR

    [[ "$DRIVE_TEMP_ENABLED" != "false" ]] || return
    read_uptime
    if [[ -n "$DRIVE_LAST_CHECK" ]] && ((UPTIME_NOW - DRIVE_LAST_CHECK < DRIVE_CHECK_INTERVAL)); then
        return
    fi
    DRIVE_LAST_CHECK=$UPTIME_NOW
    detect_drives
    check_drive_nodes
    DRIVE_READ_FAILURES=0
    # An empty list after a readable drive still needs the fail-safe below.
    ((${#DRIVE_DEVICES[@]} > 0)) || [[ "$DRIVE_WAS_READABLE" = true ]] || return

    # All drives start together, so that hung drives delay the loop by one limit
    # and do not take the time of the good drives.
    READ_POLLS_LEFT=$READ_LIMIT_POLLS
    for index in "${!DRIVE_DEVICES[@]}"; do
        job_started[index]=false
        if start_drive_read "${DRIVE_DEVICES[$index]}" "${DRIVE_METHODS[$index]}"; then
            job_started[index]=true
        fi
    done

    for index in "${!DRIVE_DEVICES[@]}"; do
        device=${DRIVE_DEVICES[$index]}
        drive_read_ok=false
        if [[ "${job_started[$index]}" = true ]]; then
            if finish_drive_read "$device" "${DRIVE_METHODS[$index]}"; then
                drive_read_ok=true
            elif [[ "${DRIVE_METHODS[$index]}" = "nvme" && -z "${DRIVE_LAST_GOOD_TEMPS[$index]}" ]] &&
                retry_drive_with_smartctl "$device"; then
                # The nvme tool gave no reading yet, so it can be missing.
                DRIVE_METHODS[index]="smartctl"
                drive_read_ok=true
            fi
        fi

        if [[ "$drive_read_ok" = true ]]; then
            if [[ -z "${DRIVE_LAST_GOOD_TEMPS[$index]}" ]]; then
                read_drive_warning_temperature "$device" "${DRIVE_METHODS[$index]}"
                warning_temp_display="not reported"
                if [[ "$DRIVE_WARNING_TEMP" =~ ^[0-9]+$ ]]; then
                    warning_temp_display="${DRIVE_WARNING_TEMP}°C"
                fi
                log_limited device "DRIVE: Detected ${device} via ${DRIVE_METHODS[$index]} | Temp=${DRIVE_READ_TEMP}°C | wctemp=${warning_temp_display}"
            fi
            if [[ "${DRIVE_READ_FAILURE_LOGGED[$index]}" = true ]]; then
                log_limited device "DRIVE: ${device} read recovered"
            fi
            DRIVE_READ_FAILURE_LOGGED[index]=false
            DRIVE_LAST_GOOD_TEMPS[index]=$DRIVE_READ_TEMP
            DRIVE_FAILED_CHECKS[index]=0
            any_read_ok=true
        fi
        last_good_temp=${DRIVE_LAST_GOOD_TEMPS[$index]}
        if [[ "$drive_read_ok" = false ]] &&
            [[ -n "$last_good_temp" || "${DRIVE_GONE_CHECKS[$index]}" -gt 0 ]]; then
            DRIVE_FAILED_CHECKS[index]=$((DRIVE_FAILED_CHECKS[index] + 1))
            if ((DRIVE_FAILED_CHECKS[index] > DRIVE_READ_FAILURES)); then
                DRIVE_READ_FAILURES=${DRIVE_FAILED_CHECKS[$index]}
            fi
        fi

        # A failed read says nothing about the heat of the drive, so its last good
        # temperature counts until the device node is gone.
        if [[ "$drive_read_ok" = false ]]; then
            if [[ -z "$last_good_temp" || ! -e "$device" ]]; then
                if [[ "${DRIVE_READ_FAILURE_LOGGED[$index]}" = false ]]; then
                    log_limited device "DRIVE: ${device} read failed; excluding it from floor"
                    DRIVE_READ_FAILURE_LOGGED[index]=true
                fi
                continue
            fi
            if [[ "${DRIVE_READ_FAILURE_LOGGED[$index]}" = false ]]; then
                log_limited device "DRIVE: ${device} read failed; keeping its last good temperature ${last_good_temp}°C"
                DRIVE_READ_FAILURE_LOGGED[index]=true
            fi
        fi

        if ((hottest_index < 0 || last_good_temp > DRIVE_TEMP)); then
            hottest_index=$index
            DRIVE_TEMP=$last_good_temp
        fi
    done

    if [[ "$any_read_ok" = true ]]; then
        DRIVE_WAS_READABLE=true
        DRIVE_CHECKS_WITHOUT_READING=0
    elif [[ "$DRIVE_WAS_READABLE" = true ]]; then
        DRIVE_CHECKS_WITHOUT_READING=$((DRIVE_CHECKS_WITHOUT_READING + 1))
    fi

    if ((hottest_index >= 0)); then
        DRIVE_FLOOR_DEVICE="${DRIVE_DEVICES[$hottest_index]}"
        calculate_drive_pwm_floor
        DRIVE_ALL_READ_FAILURE_LOGGED=false
        if [[ "$any_read_ok" = false ]] &&
            ((DRIVE_CHECKS_WITHOUT_READING < DRIVE_FAILSAFE_CHECKS && DRIVE_PWM_FLOOR < previous_floor)); then
            # The drive that needed this floor is gone, and it can still be hot. The
            # old temperatures of the other drives do not prove the opposite.
            DRIVE_PWM_FLOOR=$previous_floor
            DRIVE_FLOOR_DEVICE=""
        elif [[ "$DRIVE_FLOOR_DEVICE" != "$DRIVE_LAST_FLOOR_DEVICE" || "$DRIVE_TEMP" -ne "$DRIVE_LAST_FLOOR_TEMP" || "$DRIVE_PWM_FLOOR" -ne "$DRIVE_LAST_FLOOR_PWM" ]]; then
            log_limited loop "DRIVE: ${DRIVE_FLOOR_DEVICE} drives floor | Temp=${DRIVE_TEMP}°C | Floor=${DRIVE_PWM_FLOOR}pwm"
            DRIVE_LAST_FLOOR_DEVICE=$DRIVE_FLOOR_DEVICE
            DRIVE_LAST_FLOOR_TEMP=$DRIVE_TEMP
            DRIVE_LAST_FLOOR_PWM=$DRIVE_PWM_FLOOR
        fi
    elif [[ "$DRIVE_WAS_READABLE" = true ]]; then
        # No device node is left. The floor holds until the fail-safe replaces it,
        # because a drive can also disappear while it is hot.
        DRIVE_FLOOR_DEVICE=""
        if ((DRIVE_CHECKS_WITHOUT_READING >= DRIVE_FAILSAFE_CHECKS)); then
            DRIVE_PWM_FLOOR=0
        fi
    else
        # A drive without a sensor never gives a reading. The fail-safe must not
        # count it, or the fans would stay at the safe speed for ever.
        DRIVE_PWM_FLOOR=0
        DRIVE_FLOOR_DEVICE=""
        if [[ "$DRIVE_ALL_READ_FAILURE_LOGGED" = false ]]; then
            log_limited device "DRIVE: All cached drives unreadable; floor disabled"
            DRIVE_ALL_READ_FAILURE_LOGGED=true
        fi
    fi

    if ((DRIVE_CHECKS_WITHOUT_READING >= DRIVE_FAILSAFE_CHECKS)); then
        if ((DRIVE_PWM_FLOOR < SAFE_PWM)); then
            DRIVE_PWM_FLOOR=$SAFE_PWM
        fi
        if ((DRIVE_CHECKS_WITHOUT_READING == DRIVE_FAILSAFE_CHECKS)); then
            log_limited device "DRIVE: No drive gave a reading in ${DRIVE_FAILSAFE_CHECKS} checks; floor is at least ${SAFE_PWM}pwm"
        fi
    fi
}

# Speed control with logging
set_fan_speed() {
    local new_speed=$1
    local current_temp=$SMOOTHED_TEMP
    local reason="Normal operation"
    local limit

    # The ramp only reduces noise, so it must not delay an emergency or the drive floor.
    if ((current_temp >= MAX_TEMP)); then
        new_speed=$MAX_PWM
        reason="EMERGENCY: Temp ${current_temp}°C ≥ ${MAX_TEMP}°C"
    elif ((CURRENT_STATE == STATE_EMERGENCY)); then
        new_speed=$MAX_PWM
        reason="EMERGENCY: Temp ${current_temp}°C > $((MAX_TEMP - HYSTERESIS))°C"
    elif ((CURRENT_STATE == STATE_OFF)); then
        new_speed=0 # Force 0 PWM regardless of other logic
        reason="OFF state override"
    else
        new_speed=$((new_speed > MAX_PWM ? MAX_PWM : new_speed))
        new_speed=$((new_speed < MIN_PWM ? MIN_PWM : new_speed))

        # A fan that starts goes to MIN_PWM at once
        limit=$((LAST_PWM + MAX_PWM_STEP))
        limit=$((limit < MIN_PWM ? MIN_PWM : limit))
        if ((new_speed > limit)); then
            new_speed=$limit
            reason="Ramp-up limited: ${LAST_PWM}→${new_speed}pwm"
        elif ((new_speed < LAST_PWM - MAX_PWM_STEP)); then
            new_speed=$((LAST_PWM - MAX_PWM_STEP))
            reason="Ramp-down limited: ${LAST_PWM}→${new_speed}pwm"
        fi
    fi

    # The floor follows the OFF override so a hot drive can still start a cool CPU's fan.
    if ((DRIVE_PWM_FLOOR > new_speed)); then
        new_speed=$DRIVE_PWM_FLOOR
        reason="Drive temperature floor: ${DRIVE_TEMP}°C"
        if ((DRIVE_CHECKS_WITHOUT_READING >= DRIVE_FAILSAFE_CHECKS && DRIVE_PWM_FLOOR == SAFE_PWM)); then
            reason="Drive read fail-safe"
        fi
    fi

    WANTED_PWM=$new_speed
    if [[ "$new_speed" -ne "$LAST_PWM" ]]; then
        # Note: Due to hardware limitations, the actual PWM value applied may differ from the requested value
        # (e.g., setting 50 might result in ~48, or 100 might result in ~92)
        local write_ok=true
        for pwm_dev in "${CONTROLLED_PWM_DEVICES[@]}"; do
            if ! echo "$new_speed" 2>/dev/null >"$pwm_dev"; then
                log_limited device "ERROR: Failed to write to PWM device $pwm_dev"
                if [[ ! -e "$pwm_dev" ]]; then
                    log_limited device "FATAL: PWM device $pwm_dev no longer exists"
                fi
                write_ok=false
            fi
        done
        if [[ "$write_ok" = true ]]; then
            log_limited loop "SET: ${LAST_PWM}→${new_speed}pwm | Reason: ${reason}"
            LAST_PWM=$new_speed
            LAST_AVG_TEMP=$current_temp # Reset deadband tracking on change
        fi

        if ((CURRENT_STATE == STATE_ACTIVE)); then
            local now
            now=$(date +%s)
            # More frequent learning for better adaptation (30 minutes instead of 1 hour)
            # Check if it's time to adjust the optimal PWM value (every 30 minutes)
            if ((now - LAST_ADJUSTMENT > 1800)); then
                local optimal
                optimal=$(cat "$OPTIMAL_PWM_FILE" 2>/dev/null || echo "$MIN_PWM")
                # Validate optimal PWM value
                if ! [[ "$optimal" =~ ^[0-9]+$ ]] || ((optimal < MIN_PWM || optimal > MAX_PWM)); then
                    log_limited device "WARNING: Invalid optimal PWM value: ${optimal}, using MIN_PWM"
                    optimal=$MIN_PWM
                fi
                local original_optimal=$optimal
                local adjustment=""
                local adaptive_rate=$LEARNING_RATE

                # Calculate temperature change and stability over time
                local temp_delta=$((current_temp - LAST_AVG_TEMP))
                local temp_stability=${temp_delta#-} # Use absolute value of temp_delta

                # Adjust learning rate based on temperature stability
                # More stable temperatures allow for more aggressive learning
                if ((temp_stability < DEADBAND)); then
                    # Temperature is stable, can use higher learning rate
                    adaptive_rate=$((LEARNING_RATE + 2))
                elif ((temp_stability > DEADBAND * 3)); then
                    # Temperature is fluctuating a lot, use lower learning rate
                    adaptive_rate=$((LEARNING_RATE - 1))
                    adaptive_rate=$((adaptive_rate < 1 ? 1 : adaptive_rate))
                fi

                # Enhanced learning logic with more responsive adjustments
                # 1. If we're at optimal speed but temp is rising, increase PWM
                # 2. If we're at optimal speed but temp is stable below MIN_TEMP, decrease PWM
                # 3. If we're above optimal speed but temp is stable, try to decrease PWM
                # 4. If temperature is rising rapidly, make larger adjustments
                if ((new_speed == optimal)); then
                    if ((temp_delta > 0 && current_temp > MIN_TEMP)); then
                        # Temperature rising, increase PWM proactively
                        # Scale adjustment based on how quickly temperature is rising
                        local rise_factor=$((temp_delta > 2 ? 2 : 1))
                        local adj_amount=$((adaptive_rate * rise_factor))
                        adjustment="+${adj_amount} (rising temp ${temp_delta}°C)"
                        optimal=$((optimal + adj_amount))
                    elif ((current_temp < MIN_TEMP && temp_stability < DEADBAND * 2)); then
                        # Temperature below threshold and stable, can reduce PWM
                        adjustment="-${adaptive_rate} (stable below threshold)"
                        optimal=$((optimal - adaptive_rate))
                    fi
                elif ((new_speed > optimal && temp_stability < DEADBAND && current_temp < MIN_TEMP + HYSTERESIS)); then
                    # We're running faster than optimal but temp is stable and not too high
                    # Try to gradually reduce optimal PWM to find the most efficient setting
                    adjustment="-1 (efficiency optimization)"
                    optimal=$((optimal - 1))
                # If we're below optimal speed but temperature is rising quickly
                elif ((new_speed < optimal && temp_delta > DEADBAND * 2)); then
                    # Temperature rising quickly while below optimal speed - increase optimal
                    adjustment="+${adaptive_rate} (rapid temp increase ${temp_delta}°C)"
                    optimal=$((optimal + adaptive_rate))
                fi

                # systemd also stops the running cat, so the value can be wrong.
                exit_if_stopped
                if [[ -n "$adjustment" ]]; then
                    # Ensure optimal PWM stays within valid range
                    optimal=$((optimal > MAX_PWM ? MAX_PWM : optimal))
                    optimal=$((optimal < MIN_PWM ? MIN_PWM : optimal))

                    # Use atomic write function to update the optimal PWM file
                    if atomic_write_file "$OPTIMAL_PWM_FILE" "$optimal"; then
                        LAST_ADJUSTMENT=$now
                        logger -t fan-control "LEARNING: ${original_optimal}→${optimal}pwm (${adjustment}) [Rate=${adaptive_rate}]"
                    fi
                fi
            fi
        fi
    fi
}

###[ STATE MANAGEMENT ]########################################################
update_fan_state() {
    get_smoothed_temp
    update_drive_temperature
    local avg_temp=$SMOOTHED_TEMP
    local now
    now=$(date +%s)
    local state_transition=""

    # Sensor fail-safe: write MAX_PWM directly, bypassing state machine and ramp
    # limits (the OFF-state override in set_fan_speed would force 0).
    if ((TEMP_READ_FAILURES >= 3)); then
        if ((LAST_PWM != MAX_PWM)); then
            log_limited state "ALERT: Sensor fail-safe active (${TEMP_READ_FAILURES} consecutive read failures) - forcing MAX_PWM"
        fi
        for pwm_dev in "${CONTROLLED_PWM_DEVICES[@]}"; do
            echo "$MAX_PWM" 2>/dev/null >"$pwm_dev"
        done
        LAST_PWM=$MAX_PWM
        WANTED_PWM=$MAX_PWM
        CURRENT_STATE=$STATE_ACTIVE # so recovery re-evaluates from a sane state
        return
    fi

    # Check for emergency condition first
    if ((avg_temp >= MAX_TEMP)); then
        if ((CURRENT_STATE != STATE_EMERGENCY)); then
            state_transition="→EMERGENCY (${avg_temp}°C ≥ ${MAX_TEMP}°C)"
            CURRENT_STATE=$STATE_EMERGENCY
            set_fan_speed "$MAX_PWM"
        else
            # Already in emergency state, ensure max fan speed
            set_fan_speed "$MAX_PWM"
        fi
    else
        # Normal state machine when not in emergency
        case $CURRENT_STATE in
            "$STATE_EMERGENCY")
                # Exit emergency mode only when temperature drops significantly below MAX_TEMP
                if ((avg_temp <= MAX_TEMP - HYSTERESIS)); then
                    state_transition="EMERGENCY→ACTIVE (${avg_temp}°C ≤ $((MAX_TEMP - HYSTERESIS))°C)"
                    CURRENT_STATE=$STATE_ACTIVE
                    local calculated_speed
                    calculated_speed=$(calculate_speed "$avg_temp")
                    log_calculation "$avg_temp" "$calculated_speed"
                    set_fan_speed "$calculated_speed"
                else
                    # Stay in emergency mode
                    set_fan_speed "$MAX_PWM"
                fi
                ;;

            "$STATE_OFF")
                if ((avg_temp >= FAN_ACTIVATION_TEMP)); then
                    state_transition="OFF→ACTIVE (${avg_temp}°C ≥ ${FAN_ACTIVATION_TEMP}°C)"
                    CURRENT_STATE=$STATE_ACTIVE
                    set_fan_speed "$OPTIMAL_PWM"
                else
                    set_fan_speed 0
                fi
                ;;

            "$STATE_TAPER")
                if ((avg_temp >= FAN_ACTIVATION_TEMP + 2)); then # Added 2°C buffer to prevent oscillation
                    state_transition="TAPER→ACTIVE (${avg_temp}°C ≥ $((FAN_ACTIVATION_TEMP + 2))°C)"
                    CURRENT_STATE=$STATE_ACTIVE
                    set_fan_speed "$OPTIMAL_PWM"
                elif ((now - TAPER_START >= TAPER_DURATION)); then
                    state_transition="TAPER→OFF (${TAPER_MINS}min elapsed)"
                    CURRENT_STATE=$STATE_OFF
                    set_fan_speed 0
                else
                    local remaining=$((TAPER_DURATION - (now - TAPER_START)))
                    if [[ "$((remaining / 60))" != "$LAST_LOGGED_TAPER_MINS" ]]; then
                        log_limited loop "TAPER: Remaining $((remaining / 60))m | Current: ${avg_temp}°C"
                        LAST_LOGGED_TAPER_MINS=$((remaining / 60))
                    fi
                    set_fan_speed "$MIN_PWM"
                fi
                ;;

            "$STATE_ACTIVE")
                if ((avg_temp <= MIN_TEMP)); then
                    state_transition="ACTIVE→TAPER (${avg_temp}°C ≤ ${MIN_TEMP}°C)"
                    CURRENT_STATE=$STATE_TAPER
                    TAPER_START=$now
                    LAST_LOGGED_TAPER_MINS=""
                    set_fan_speed "$MIN_PWM"
                else
                    local temp_delta=$((avg_temp - LAST_AVG_TEMP))
                    if ((${temp_delta#-} > DEADBAND)); then
                        log_deadband "$avg_temp" "DELTA=${temp_delta}°C | THRESHOLD=${DEADBAND}°C"
                        local speed
                        speed=$(calculate_speed "$avg_temp")
                        log_calculation "$avg_temp" "$speed"
                        set_fan_speed "$speed"
                    else
                        # Force adjustment if we're below target PWM
                        local target_speed
                        target_speed=$(calculate_speed "$avg_temp")
                        log_calculation "$avg_temp" "$target_speed"
                        if ((LAST_PWM < target_speed)); then
                            log_deadband "$avg_temp" "Forcing adjustment (current ${LAST_PWM}pwm < target ${target_speed}pwm)"
                            set_fan_speed "$target_speed"
                        elif ((LAST_PWM < DRIVE_PWM_FLOOR)); then
                            # A drive can become hot while the CPU stays steady.
                            set_fan_speed "$target_speed"
                        elif ((LAST_PWM > target_speed + MAX_PWM_STEP && LAST_PWM > DRIVE_PWM_FLOOR + MAX_PWM_STEP)); then
                            # A temporary demand ended, for example of a drive. The way
                            # down ends at the speed for a temperature one deadband
                            # higher, so that a flutter of 1°C does not move the fan.
                            set_fan_speed "$(calculate_speed "$((avg_temp + (DEADBAND > 0 ? DEADBAND : 1)))")"
                        else
                            log_deadband "$avg_temp" "No change | DELTA=${temp_delta}°C"
                        fi
                    fi
                fi
                ;;
        esac
    fi

    [[ -n "$state_transition" ]] && log_limited state "STATE: ${state_transition}"
}

###[ MAIN EXECUTION ]##########################################################
# Initialize optimal PWM file if it doesn't exist
[[ -f "$OPTIMAL_PWM_FILE" ]] || {
    if atomic_write_file "$OPTIMAL_PWM_FILE" "$MIN_PWM"; then
        logger -t fan-control "INIT: Created optimal PWM file with ${MIN_PWM}pwm"
    fi
}

# Read and validate optimal PWM value
OPTIMAL_PWM=$(cat "$OPTIMAL_PWM_FILE" 2>/dev/null || echo "$MIN_PWM")
exit_if_stopped # systemd also stops the cat, so the value can be empty
if ! [[ "$OPTIMAL_PWM" =~ ^[0-9]+$ ]] || ((OPTIMAL_PWM < MIN_PWM || OPTIMAL_PWM > MAX_PWM)); then
    logger -t fan-control "WARNING: Invalid optimal PWM value: ${OPTIMAL_PWM}, using MIN_PWM"
    OPTIMAL_PWM=$MIN_PWM

    # Write corrected value back to file
    if atomic_write_file "$OPTIMAL_PWM_FILE" "$OPTIMAL_PWM"; then
        logger -t fan-control "FIXED: Updated optimal PWM file with corrected value ${OPTIMAL_PWM}pwm"
    fi
fi
FAN_CONTROL_VERSION=$(cat "$VERSION_FILE" 2>/dev/null || echo "unknown")
if ! [[ "$FAN_CONTROL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    FAN_CONTROL_VERSION="unknown"
fi
logger -t fan-control "CONFIG: fan-control v${FAN_CONTROL_VERSION} starting"
logger -t fan-control "START: Optimal=${OPTIMAL_PWM}pwm | Config: MIN=${MIN_TEMP}°C, MAX=${MAX_TEMP}°C, HYST=${HYSTERESIS}°C"

update_drive_temperature
if ((${#MANUAL_DRIVE_DEVICES[@]} > 0 && ${#DRIVE_DEVICES[@]} == 0)); then
    logger -t fan-control "WARNING: No drives match DRIVE_TEMP_DEVICES, checking again at the next drive check"
fi
get_smoothed_temp
if ((SMOOTHED_TEMP >= FAN_ACTIVATION_TEMP)); then
    logger -t fan-control "COLDSTART: Initial temp ${SMOOTHED_TEMP}°C ≥ ${FAN_ACTIVATION_TEMP}°C"
    CURRENT_STATE=$STATE_ACTIVE
    set_fan_speed "$OPTIMAL_PWM"
elif ((SMOOTHED_TEMP > MIN_TEMP)); then
    # The fans can have turned before a restart, and ACTIVE continues above MIN_TEMP.
    logger -t fan-control "COLDSTART: Initial temp ${SMOOTHED_TEMP}°C > ${MIN_TEMP}°C - Fans on"
    CURRENT_STATE=$STATE_ACTIVE
    set_fan_speed "$OPTIMAL_PWM"
else
    logger -t fan-control "COLDSTART: Initial temp ${SMOOTHED_TEMP}°C - Fans off"
    set_fan_speed 0
fi

# Define state names for more readable logging
get_state_name() {
    case $1 in
        "$STATE_OFF") echo "OFF" ;;
        "$STATE_TAPER") echo "TAPER" ;;
        "$STATE_ACTIVE") echo "ACTIVE" ;;
        "$STATE_EMERGENCY") echo "EMERGENCY" ;;
        *) echo "UNKNOWN" ;;
    esac
}

# Write one line for a watch outside of the daemon. A failure is silent, because
# a log line in each loop would use up the daily log limit of the unit. The watch
# sees the failure as an old time value.
write_status_line() {
    local version=$FAN_CONTROL_VERSION
    local pwm=$LAST_PWM
    local cpu="none"
    local drive="none"
    local now
    local state

    # One $(...) for each command: bash 5.2 can crash when a signal arrives between two
    # of them in the same command.
    now=$(date +%s)
    state=$(get_state_name "$CURRENT_STATE")
    [[ "$version" == "unknown" ]] && version="none"
    ((pwm < 0)) && pwm="none"
    [[ "$CPU_WAS_READABLE" == true ]] && cpu=$SMOOTHED_TEMP
    [[ -n "$DRIVE_FLOOR_DEVICE" ]] && drive=$DRIVE_TEMP

    {
        echo "time=${now} version=${version} state=${state} pwm=${pwm} cpu=${cpu} drive=${drive} floor=${DRIVE_PWM_FLOOR} cpu_failures=${TEMP_READ_FAILURES} drive_failures=${DRIVE_READ_FAILURES}" >"${STATUS_FILE}.tmp" &&
            mv -f "${STATUS_FILE}.tmp" "$STATUS_FILE"
    } 2>/dev/null
}

# Write the wanted speed again, because a driver or the firmware can reset a channel
# at any time. A failure is silent here: set_fan_speed and the detection log it.
rewrite_wanted_speed() {
    local pwm_dev

    ((WANTED_PWM >= 0)) || return
    for pwm_dev in "${CONTROLLED_PWM_DEVICES[@]}"; do
        echo "$WANTED_PWM" 2>/dev/null >"$pwm_dev"
    done
}

# In this order, a signal before the sleep cannot wait for the end of the sleep.
pause() {
    SLEEPING=true
    exit_if_stopped
    sleep "$1"
    SLEEPING=false
    exit_if_stopped
}

# Write the speed again to each channel that has a lower one. A higher speed of a
# different program stays until the next loop, because it cools more. The driver can show
# our value although its write to the chip failed. So a speed above the safe speed is
# written again also when it looks correct.
lift_to_wanted_speed() {
    local pwm_dev
    local value

    ((WANTED_PWM > 0)) || return
    for pwm_dev in "${CONTROLLED_PWM_DEVICES[@]}"; do
        value=""
        read -r value 2>/dev/null <"$pwm_dev"
        if ! [[ "$value" =~ ^[0-9]+$ ]] || ((value < WANTED_PWM + (WANTED_PWM > SAFE_PWM))); then
            echo "$WANTED_PWM" 2>/dev/null >"$pwm_dev"
        fi
    done
}

# UniFi's own fan control can lower a channel a few seconds after our write. On a UNVR,
# 255 was 210 again after 5 seconds, and 107 was about 70 for 41 % of the time.
wait_for_next_loop() {
    local seconds_left=$((10#$CHECK_INTERVAL))

    while ((seconds_left > 0)); do
        pause 1
        lift_to_wanted_speed
        seconds_left=$((seconds_left - 1))
    done
}

# Main loop
declare -i loop_counter=0
declare -i pwm_recheck_counter=0
while true; do
    update_fan_state
    rewrite_wanted_speed
    write_status_line

    if [[ "$FAN_PWM_AUTODETECT" != false || -n "$FAN_PWM_DEVICES" ]]; then
        pwm_recheck_counter=$((pwm_recheck_counter + 1))
        if ((pwm_recheck_counter >= PWM_RECHECK_LOOPS)); then
            detect_pwm_devices
            pwm_recheck_counter=0
        fi
    fi

    # Log status every 10 iterations
    ((loop_counter++ % 10 == 0)) && {
        state_name=$(get_state_name $CURRENT_STATE)
        current_temp=$SMOOTHED_TEMP
        logger -t fan-control "STATUS: State=${state_name} | PWM=${LAST_PWM} | Temp=${current_temp}°C"
    }

    wait_for_next_loop
done
