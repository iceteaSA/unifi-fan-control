#!/bin/bash
###############################################################################
# Config bootstrap tests: creation, validation, and self-healing
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
trap teardown_sandbox EXIT

declare -i scenario=0

# ── Scenario 1: fresh config creation ────────────────────────────────────────
scenario=$((scenario + 1))
setup_sandbox

echo "45" >"$SANDBOX/cputemp"
rm -f "$SANDBOX/config"

start_daemon
assert_eq "$(daemon_alive && echo "alive" || echo "dead")" "alive" "daemon should be running"
assert_eq "$(stat -c%a "$SANDBOX/config")" "600" "new config mode: "
echo "70" >"$SANDBOX/cputemp"
for _ in {1..20}; do
    [[ -f "$SANDBOX/temp_state" ]] && break
    /bin/sleep 0.1
done
for state_file in "$SANDBOX/temp_state" "$SANDBOX/optimal_pwm" "$SANDBOX/pid"; do
    [[ -f "$state_file" ]] || fail "daemon did not create $state_file"
    assert_eq "$(stat -c%a "$state_file")" "600" "$(basename "$state_file") mode: "
done

declare -a required_params=(
    "MIN_PWM" "MAX_PWM" "MIN_TEMP" "MAX_TEMP" "HYSTERESIS"
    "CHECK_INTERVAL" "TAPER_MINS" "FAN_PWM_AUTODETECT" "FAN_PWM_DEVICES"
    "OPTIMAL_PWM_FILE" "MAX_PWM_STEP" "DEADBAND" "ALPHA" "LEARNING_RATE"
    "DRIVE_TEMP_ENABLED" "DRIVE_TEMP_DEVICES" "DRIVE_MIN_TEMP" "DRIVE_MAX_TEMP" "DRIVE_CHECK_INTERVAL"
)
for param in "${required_params[@]}"; do
    if ! grep -q "^${param}=" "$SANDBOX/config" 2>/dev/null; then
        fail "Config file missing parameter: $param"
    fi
done

grep -q '^FAN_PWM_DEVICE=' "$SANDBOX/config" && fail "fresh config contains the legacy PWM key"
grep -Fq "FAN_PWM_DEVICES=\"$FAN_CONTROL_HWMON_BASE/hwmon0/pwm1\"" "$SANDBOX/config" || fail "wrong default PWM path"
echo "  ✓ Scenario ${scenario}: Fresh config created with all 19 parameters"

stop_daemon
cleanup_sandbox

# ── Scenario 2: corrupt numeric value — clamped to default ───────────────────
scenario=$((scenario + 1))
setup_sandbox

echo "45" >"$SANDBOX/cputemp"

echo 0 >"$SANDBOX/hwmon/hwmon0/pwm2"
# Pre-create a valid config but with MIN_TEMP=999 (out of valid range 30-80)
cat >"$SANDBOX/config" <<EOF
MIN_PWM=91
MAX_PWM=255
MIN_TEMP=999
MAX_TEMP=85
HYSTERESIS=5
CHECK_INTERVAL=15
TAPER_MINS=90
FAN_PWM_AUTODETECT=false
FAN_PWM_DEVICE="$SANDBOX/hwmon/hwmon0/pwm2"
OPTIMAL_PWM_FILE="$SANDBOX/optimal_pwm"
MAX_PWM_STEP=25
DEADBAND=1
ALPHA=20
LEARNING_RATE=5
EOF

start_daemon
assert_eq "$(daemon_alive && echo "alive" || echo "dead")" "alive"

min_temp=$(grep "^MIN_TEMP=" "$SANDBOX/config" | cut -d= -f2 | awk '{print $1}')
assert_eq "$min_temp" "60" "MIN_TEMP should be clamped to default (60), got "
assert_eq "$(stat -c%a "$SANDBOX/config")" "600" "corrected config mode: "

grep -Fq "FAN_PWM_DEVICES=\"$SANDBOX/hwmon/hwmon0/pwm2\"" "$SANDBOX/config" || fail "lost legacy PWM path"
grep -q '^FAN_PWM_DEVICE=' "$SANDBOX/config" && fail "correction wrote both PWM keys"
echo "  ✓ Scenario ${scenario}: Corrupt numeric value clamped to default"

stop_daemon
cleanup_sandbox

# ── Scenario 3: missing parameter — re-appended on restart ───────────────────
scenario=$((scenario + 1))
setup_sandbox

echo "45" >"$SANDBOX/cputemp"

# Pre-create a config missing DEADBAND and LEARNING_RATE
cat >"$SANDBOX/config" <<EOF
MIN_PWM=91
MAX_PWM=255
MIN_TEMP=60
MAX_TEMP=85
HYSTERESIS=5
CHECK_INTERVAL=15
TAPER_MINS=90
FAN_PWM_AUTODETECT=true
FAN_PWM_DEVICE="$SANDBOX/hwmon/hwmon0/pwm1"
OPTIMAL_PWM_FILE="$SANDBOX/optimal_pwm"
MAX_PWM_STEP=25
ALPHA=20
EOF
chmod 600 "$SANDBOX/config"

start_daemon
assert_eq "$(daemon_alive && echo "alive" || echo "dead")" "alive"

if ! grep -q "^DEADBAND=" "$SANDBOX/config"; then
    fail "DEADBAND should have been re-appended"
fi
if ! grep -q "^LEARNING_RATE=" "$SANDBOX/config"; then
    fail "LEARNING_RATE should have been re-appended"
fi
assert_eq "$(stat -c%a "$SANDBOX/config")" "600" "re-appended config mode: "

echo "  ✓ Scenario ${scenario}: Missing parameters re-appended"

stop_daemon
cleanup_sandbox

# ── Scenario 4: migration rewrite preserves drive parameters ─────────────────
scenario=$((scenario + 1))
setup_sandbox

cat >"$SANDBOX/config" <<EOF
MIN_PWM=91
MAX_PWM=255
MIN_TEMP=60
MAX_TEMP=85
HYSTERESIS=5
CHECK_INTERVAL=15
TAPER_MINS=90
FAN_PWM_AUTODETECT=true
FAN_PWM_DEVICE="/stale/raw/pwm1"
OPTIMAL_PWM_FILE="$SANDBOX/optimal_pwm"
MAX_PWM_STEP=25
DEADBAND=1
ALPHA=20
LEARNING_RATE=5
DRIVE_TEMP_ENABLED=auto
DRIVE_TEMP_DEVICES="/dev/sdb,/dev/sdc"
DRIVE_MIN_TEMP=50
DRIVE_MAX_TEMP=70
DRIVE_CHECK_INTERVAL=60
EOF

start_daemon
for param in "${required_params[@]}"; do
    grep -q "^${param}=" "$SANDBOX/config" || fail "migration rewrite removed ${param}"
done
grep -q 'MIGRATE: FAN_PWM_DEVICE reset to default' "$SANDBOX/syslog" || fail "stale path did not migrate"
grep -Fq "FAN_PWM_DEVICES=\"$FAN_CONTROL_HWMON_BASE/hwmon0/pwm1\"" "$SANDBOX/config" || fail "stale path was not reset"
grep -q '^FAN_PWM_DEVICE=' "$SANDBOX/config" && fail "migration wrote both PWM keys"
grep -q '^DRIVE_TEMP_DEVICES="/dev/sdb,/dev/sdc"' "$SANDBOX/config" || fail "lost drive selection"

echo "  ✓ Scenario ${scenario}: Migration rewrite preserves all 19 parameters"

stop_daemon
cleanup_sandbox

# ── Scenario 5: corrected-value rewrite preserves drive parameters ───────────
scenario=$((scenario + 1))
setup_sandbox

cat >"$SANDBOX/config" <<EOF
MIN_PWM=999
MAX_PWM=255
MIN_TEMP=60
MAX_TEMP=85
HYSTERESIS=5
CHECK_INTERVAL=04000000000000000000005
TAPER_MINS=90
FAN_PWM_AUTODETECT=true
FAN_PWM_DEVICE="/sys/class/hwmon/hwmon0/pwm1"
OPTIMAL_PWM_FILE="$SANDBOX/optimal_pwm"
MAX_PWM_STEP=25
DEADBAND=1
ALPHA=20
LEARNING_RATE=5
FAN_PWM_DEVICES="/sys/class/hwmon/hwmon0/pwm1,/sys/class/hwmon/hwmon1/pwm1"
DRIVE_TEMP_ENABLED=auto
DRIVE_TEMP_DEVICES="/dev/sdb,/dev/sdc"
DRIVE_MIN_TEMP=50
DRIVE_MAX_TEMP=70
DRIVE_CHECK_INTERVAL=18446744073709551631
EOF

start_daemon
grep -q '^CHECK_INTERVAL=15[[:space:]]' "$SANDBOX/config" || fail "oversized CHECK_INTERVAL did not fall back to 15"
grep -q '^DRIVE_CHECK_INTERVAL=60$' "$SANDBOX/config" || fail "oversized DRIVE_CHECK_INTERVAL did not fall back to 60"
grep -q 'CONFIG: Invalid CHECK_INTERVAL value: 04000000000000000000005 ' "$SANDBOX/syslog" || fail "oversized CHECK_INTERVAL was not logged"
grep -q 'CONFIG: Invalid DRIVE_CHECK_INTERVAL value: 18446744073709551631 ' "$SANDBOX/syslog" || fail "oversized DRIVE_CHECK_INTERVAL was not logged"
for param in "${required_params[@]}"; do
    grep -q "^${param}=" "$SANDBOX/config" || fail "corrected-value rewrite removed ${param}"
done
grep -q '^FAN_PWM_DEVICES="/sys/class/hwmon/hwmon0/pwm1,/sys/class/hwmon/hwmon1/pwm1"' "$SANDBOX/config" || fail "lost PWM selection"
grep -q '^DRIVE_TEMP_DEVICES="/dev/sdb,/dev/sdc"' "$SANDBOX/config" || fail "lost drive selection"

echo "  ✓ Scenario ${scenario}: Oversized values use defaults and the rewrite keeps all 19 parameters"

stop_daemon
cleanup_sandbox

# ── Scenario 6: decimal limits at a 95 °C startup ────────────────────────────
scenario=$((scenario + 1))
setup_sandbox

cat >"$SANDBOX/config" <<'EOF'
MIN_TEMP=060
MAX_TEMP=090
MIN_PWM=000000000000000000100
DEADBAND=000
EOF
echo "95" >"$SANDBOX/cputemp"

start_daemon
daemon_alive || fail "daemon exited with MAX_TEMP=090 on a hot start"
grep -q 'Config: MIN=60°C, MAX=90°C' "$SANDBOX/syslog" || fail "padded temperature limits were not read as decimal"
grep -q 'STATUS: State=EMERGENCY' "$SANDBOX/syslog" || fail "daemon did not enter emergency state"
assert_eq "$(get_pwm)" "255" "PWM on a hot start with MAX_TEMP=090: "
if grep -q 'CONFIG: Invalid' "$SANDBOX/syslog"; then
    fail "a valid padded value was rejected"
fi

stop_daemon
echo 0 >"$SANDBOX/hwmon/hwmon0/pwm1"
bash "$FAN_CONTROL_SCRIPT" --safe-speed
assert_eq "$(get_pwm)" "177" "safe speed with padded MIN_PWM=100: "
cleanup_sandbox

echo "  ✓ Scenario ${scenario}: Leading zeros are decimal and the hot start reaches full speed"

# ── Scenario 7: both interval limits apply to values that fit the digit check ─
scenario=$((scenario + 1))
for interval in 61 4; do
    setup_sandbox
    echo "CHECK_INTERVAL=$interval" >"$SANDBOX/config"

    start_daemon
    grep -Eq '^CHECK_INTERVAL=15([[:space:]]|$)' "$SANDBOX/config" || fail "CHECK_INTERVAL=$interval did not fall back to 15"
    grep -Fq "CONFIG: Invalid CHECK_INTERVAL value: $interval (" "$SANDBOX/syslog" || fail "CHECK_INTERVAL=$interval was not logged"

    stop_daemon
    cleanup_sandbox
done
echo "  ✓ Scenario ${scenario}: Values above and below the interval limits use the default"

echo "  All ${scenario} config bootstrap scenarios passed."
