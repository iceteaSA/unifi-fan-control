# UniFi Intelligent Fan Control

Advanced temperature management for Ubiquiti UniFi OS devices with fan control.

Confirmed working on: UCG-Max, UCG-Fibre, UXG-Fibre, UDM-SE, UDM-Pro-Max, UDR7, UNVR

**Not supported: UniFi switches (USW line).** They run BusyBox `sh` with no bash, no
`ubnt-systool` for temperature, and no systemd — and their fans are firmware controlled
rather than exposed as writable `/sys/class/hwmon/*/pwm*`. Confirmed on a USW Enterprise
48 PoE running 7.5.9: no `/sys/class/hwmon/*/pwm*` entries exist at all. This needs
consoles and gateways running full UniFi OS.

> This project is built and maintained independently. If it keeps your UniFi gear cool and quiet, [consider supporting it](https://ko-fi.com/H2H719VB0U).

## Features
- 🎛️ **Four Operational States**: 
  - **OFF**: Fan disabled (temp < activation threshold)
  - **TAPER**: Post-cooling minimum speed period
  - **ACTIVE**: Quadratic response curve (temp ≥ activation threshold)
  - **EMERGENCY**: Immediate full speed (255 PWM) (critical temps)
- 🚨 **Emergency Override**: Instant full speed at critical temps with hysteresis for stable transitions
- 📈 **Quadratic Response**: Progressive cooling curve for optimal noise/performance
- 🧠 **Enhanced Adaptive Learning**: Intelligent PWM optimization with temperature trend analysis
- 📉 **Exponential Smoothing**: Noise-resistant temperature tracking
- 🛡️ **Robust Safety Systems**: 
  - Speed limits and thermal protection
  - Hardware validation
  - Sensor failure detection and recovery
  - Configuration validation
- 🔄 **State Transition Hysteresis**: Prevents rapid state oscillation
- 🔍 **Multi-Fan Auto-Detection**: Automatically discovers and controls all active fan channels
  - Searches hwmon class directories first (UCG-Max, UNVR)
  - Falls back to raw sysfs device paths when needed (UDM-SE)
  - Identifies active fans by RPM reading and write-tests each channel
  - Sets each channel to manual mode (`pwmN_enable=1`) before the write test
  - All detected fans receive the same PWM value
- **Drive Temperature Floor**: Raises PWM for a hot NVMe or SATA drive without changing the CPU curve
- **Fail-Safe Cooling**: A failure ends with moving air
  - A drive that fails a read keeps its last good temperature
  - After 3 checks in which no drive gives a reading, the fans run at the safe speed or faster
  - The safe speed is the middle between `MIN_PWM` and `MAX_PWM` (173 with the defaults)
  - A stop, a crash or a failed start leaves the fans at the safe speed, not at 0
  - Each hardware read is a background job, and the control loop waits for it for a maximum of 10 seconds
  - Each loop writes the wanted fan speed again, which corrects a channel that the firmware reset
  - A drive that appears after the start is found at the next drive check
- **Status Line**: `/run/fan-control.status` gives the current values to an outside watch

## Installation
```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/main/install.sh | sudo bash
```

By default, the installer resolves the latest tagged release, downloads its
runtime tarball, and verifies the tarball against that release's `SHA256SUMS`.
The installed version is recorded in `/data/fan-control/VERSION`.

### Pin a Release

Use a version when you need a known build:

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/main/install.sh | sudo FAN_CONTROL_VERSION=v1.2.0 bash
```

`FAN_CONTROL_VERSION` accepts `v1.2.0` or `1.2.0`. Pinned installs verify the
matching release tarball before replacing installed files.

### Release Download DNS Failures

GitHub redirects verified release downloads from `github.com` to
`release-assets.githubusercontent.com`. Both names must resolve. If the installer
names `release-assets.githubusercontent.com`, fix the device's DNS resolver or
allow that host first. That is a resolver failure, not a broken installer or
release.

If the installer reports that `raw.githubusercontent.com` is reachable and the
resolver cannot be fixed immediately, a one-time fallback is available for one
specific tag:

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/v1.2.0/install.sh | sudo FAN_CONTROL_ALLOW_UNVERIFIED=v1.2.0 bash
```

This bypasses SHA256 verification for that install. It still validates the
downloaded files before writing them, but it is not the normal or preferred path.
`FAN_CONTROL_ALLOW_UNVERIFIED` must exactly match the tag being installed.

### Using a Different Branch
For development builds:

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/main/install.sh | sudo FAN_CONTROL_BRANCH=feature/example bash
```

Branch installs download individual files from GitHub and are unverified. Do
not use them for production routers. `FAN_CONTROL_VERSION` and
`FAN_CONTROL_BRANCH` cannot be used together.

### Manual Installation
If you prefer to inspect the code before installation:
```bash
# Clone the repository
git clone https://github.com/iceteaSA/unifi-fan-control.git
cd unifi-fan-control

# Run the installer from a checkout or extracted release tarball
sudo ./install.sh
```

When all four runtime files are beside `install.sh`, the installer uses those
local files without a network request.

## Configuration
Edit `/data/fan-control/config`:
```bash
# Core Thresholds
MIN_TEMP=60            # Base threshold (°C)
MAX_TEMP=85            # Critical temperature (°C)
HYSTERESIS=5           # Temperature buffer (°C)

# Fan Behavior
MIN_PWM=91        # Minimum active speed (0-255)
MAX_PWM=255       # Maximum speed (0-255)
MAX_PWM_STEP=25   # Maximum speed change in one loop, to keep the fan quiet
                  # An emergency and a hot drive ignore it and get their full speed at once
                  # Note: Due to hardware limitations, actual PWM values may vary slightly from requested values

# Drive Temperature Floor
# auto checks all drives, true checks listed drives, false skips drive checks
DRIVE_TEMP_ENABLED=auto
DRIVE_TEMP_DEVICES=""    # Drive paths separated by commas or newlines
DRIVE_MIN_TEMP=50        # Start raising the PWM floor (°C)
DRIVE_MAX_TEMP=70        # Reach maximum PWM (°C)
DRIVE_CHECK_INTERVAL=60  # Drive temperature polling interval (seconds)

# Advanced Tuning
ALPHA=20          # Smoothing factor (1-99), a higher value makes the reaction slower
                  # A reading at MAX_TEMP or above starts the emergency at once with each value
DEADBAND=1        # Temperature stability threshold (°C)
LEARNING_RATE=5   # Hourly PWM optimization step size
TAPER_MINS=90     # Cool-down duration (minutes)
CHECK_INTERVAL=15 # Temperature check frequency (seconds)

# Auto-detects all active fan channels by default (recommended)
# Set to false for manual selection
FAN_PWM_AUTODETECT=true
# Only used when FAN_PWM_AUTODETECT=false
FAN_PWM_DEVICE="/sys/class/hwmon/hwmon0/pwm1"  # Single manual channel
FAN_PWM_DEVICES=""                             # Optional list of manual channels
OPTIMAL_PWM_FILE="/data/fan-control/optimal_pwm"
```

The daemon adds missing required settings with their default values at startup.

Apply changes:
```bash
systemctl restart fan-control.service
```

### Choose drives and fan channels

Choose drives and fan channels independently in `/data/fan-control/config`.
Use one full path or a quoted list of paths separated by commas or newlines.
Replace the example paths with those on your device.

```bash
DRIVE_TEMP_ENABLED=true
DRIVE_TEMP_DEVICES="/dev/sda,/dev/nvme0n1"

FAN_PWM_AUTODETECT=false
FAN_PWM_DEVICES="/sys/class/hwmon/hwmon0/device/pwm1
                 /sys/class/hwmon/hwmon1/device/pwm1"
```

| Setting | Behaviour |
|---------|-----------|
| `DRIVE_TEMP_ENABLED=auto` | Check all detected SATA and NVMe drives. Ignore the saved list. |
| `DRIVE_TEMP_ENABLED=true` | Check only the drives in `DRIVE_TEMP_DEVICES`. An empty list gives a warning and leaves cooling to the CPU curve. |
| `DRIVE_TEMP_ENABLED=false` | Skip drive checks. |
| `FAN_PWM_AUTODETECT=true` | Detect writable PWM channels automatically. Ignore the manual paths. |
| `FAN_PWM_AUTODETECT=false` | Use `FAN_PWM_DEVICE` for one channel or fill in `FAN_PWM_DEVICES` to override it. |

The hottest monitored drive sets the minimum fan speed. The CPU curve still
applies. Check the paths again after a disk or hardware change.

**Check the PWM paths before restarting.** If none of the selected channels
is writable, the service cannot start. Manual selection also applies to the
startup probe, safe-speed writes and uninstall. Restart the service after
changing the list. If you uninstall before restarting, a previously selected
channel can stay at the safe speed.

**Single manual fan.** Leave `FAN_PWM_DEVICES=""` to control `FAN_PWM_DEVICE`
directly. The daemon skips the startup probe and periodic detection, so it
can resume cooling as soon as the path becomes writable again.

**Manual list.** A nonempty `FAN_PWM_DEVICES` takes precedence, even for one
path. The daemon probes the listed channels and retries missing ones every
10 loops. Keep a valid `FAN_PWM_DEVICE` for older releases that only read
the single path.

With `DRIVE_TEMP_ENABLED=true`, omitting `DRIVE_TEMP_DEVICES` keeps checking
all drives as before. Setting `DRIVE_TEMP_DEVICES=""` explicitly selects no
drives.

## Operational Overview
| State       | Trigger Condition          | Exit Condition                   | Behavior                          |
|-------------|----------------------------|----------------------------------|-----------------------------------|
| **OFF**     | <65°C (60+5)               | Temp ≥ 65°C                      | Fan disabled                      |
| **TAPER**   | Temp ≤ 60°C from ACTIVE    | Temp ≥ 67°C or timer elapsed     | Minimum speed for configured mins |
| **ACTIVE**  | 65°C - 85°C                | Temp ≤ 60°C or Temp ≥ 85°C       | Quadratic speed response          |
| **EMERGENCY**| ≥85°C                     | Temp ≤ 80°C (with hysteresis)    | Immediate full speed (255 PWM)    |

### State Transitions
- **OFF → ACTIVE**: Temperature rises above activation threshold (65°C)
- **ACTIVE → TAPER**: Temperature drops below minimum threshold (60°C)
- **ACTIVE → EMERGENCY**: Temperature reaches critical level (85°C)
- **TAPER → OFF**: Cool-down period (default: 90 minutes) completes
- **TAPER → ACTIVE**: Temperature rises significantly above activation threshold (67°C, with 2°C buffer)
- **EMERGENCY → ACTIVE**: Temperature drops significantly below critical level (80°C, with 5°C hysteresis)

After a start of the service, the fans turn at once when the device is above 60°C. They do not wait for 65°C.

### When to change `TAPER_MINS`

After the device cools down, the fan runs at minimum speed for this number of minutes. Then it stops. The protection does not use this timer: with each value, the fan starts again at 65°C.

- **The device stays below 60°C with the fan off:** use a lower value, for example `TAPER_MINS=5`.
- **The device becomes warm again quickly:** keep the default. A low value makes the fan stop and start more frequently. From the log of one UNVR, we calculated 14 fan starts each day with `90` and 88 with `5`.

## Monitoring & Logging
Key operational signals:
```log
# Temperature Monitoring
TEMP: RAW=68℃ | SMOOTH=65℃ | DELTA=-3℃

# Speed Calculations
CALC: temp_diff=5℃ | range=20℃ | speed=100pwm

# State Transitions
STATE: OFF→ACTIVE (67℃ ≥ 65℃)
STATE: ACTIVE→TAPER (59℃ ≤ 60℃)
STATE: →EMERGENCY (86℃ ≥ 85℃)
STATE: EMERGENCY→ACTIVE (79℃ ≤ 80℃)
STATE: TAPER→ACTIVE (67℃ ≥ 67℃)

# Speed Changes
SET: 55→80pwm | Reason: Ramp-up limited: 55→80pwm
SET: 120→255pwm | Reason: EMERGENCY: Temp 86℃ ≥ 85℃

# Drive Temperature Floor
DRIVE: Detected /dev/nvme0n1 via nvme | Temp=47℃ | wctemp=83℃
DRIVE: /dev/sda read failed; keeping its last good temperature 57℃
DRIVE: No drive gave a reading in 3 checks; floor is at least 173pwm
DRIVE: /dev/sda read recovered

# Enhanced Learning System
LEARNING: 80→85pwm (+5 (rising temp 2℃)) [Rate=7]
LEARNING: 95→90pwm (-5 (stable below threshold)) [Rate=5]
LEARNING: 100→99pwm (-1 (efficiency optimization)) [Rate=5]

# Error Handling
ERROR: Failed to read temperature (attempt 1)
ALERT: Multiple temperature read failures - using last known temperature
SAFETY: Activating emergency mode due to sensor failure

# Configuration Validation
CONFIG: Invalid MIN_TEMP value: 25 (should be between 30 and 80), using default: 60
CONFIG: Updating configuration file with corrected values

# Configuration Management
CONFIG: Missing parameter detected: CHECK_INTERVAL
CONFIG: Updating configuration file with 1 missing parameters
CONFIG: Configuration file updated successfully

# Deployed version
CONFIG: fan-control vX.Y.Z starting

# System Status
STATUS: State=ACTIVE | PWM=120 | Temp=72℃
STATUS: State=EMERGENCY | PWM=255 | Temp=86℃
```

View logs with:
```bash
journalctl -t fan-control -f          # Live monitoring
journalctl -t fan-control --since "10 minutes ago"  # Recent history
```

`journalctl -u fan-control.service` does not show all of these lines.

### Status Line for an Outside Watch

Each control loop replaces `/run/fan-control.status` with one line. Only root can read the file.

```text
time=1766692800 version=1.2.3 state=OFF pwm=148 cpu=45 drive=57 floor=148 cpu_failures=0 drive_failures=0
```

| Field | Meaning |
|-------|---------|
| `time` | Time of the line, in seconds since the epoch |
| `version` | Installed version |
| `state` | `OFF`, `TAPER`, `ACTIVE` or `EMERGENCY` |
| `pwm` | Last PWM value that the daemon set |
| `cpu` | Smoothed CPU temperature (°C) |
| `drive` | Temperature of the hottest monitored drive (°C) |
| `floor` | Minimum PWM value for the drives |
| `cpu_failures` | Consecutive failed CPU reads |
| `drive_failures` | Consecutive failed checks of the drive that failed most |

An unknown value is the word `none`. While reads fail, `cpu` and `drive` keep the last good
temperature, so also read the failure counters. A drive that gave no reading since the start is
not in `drive_failures`. A drive that disappears counts for 10 checks (10 minutes with the default
settings), and then the script removes it from its list.

With the default settings, give an alarm when `time` is more than 120 seconds old. The daemon then
does not run or does not continue. The file stays after a stop.

## Technical Implementation
- **Quadratic Response Curve**:

<br>

$$
PWM = MIN_{PWM} + \frac{(temp_{diff}^2 \times (MAX_{PWM} - MIN_{PWM}))}{temp_{range}^2}
$$

Where:  
`temp_diff = current_temp - activation_temp`  
`temp_range = MAX_TEMP - activation_temp`


- **Exponential Smoothing**:

<br>

$$
smoothed_{temp} = \frac{\alpha \times previous_{smooth} + (100 - \alpha) \times raw_{temp}}{100}
$$

(α configured via ALPHA parameter)

<br>


- **Enhanced Adaptive Learning**:
  - Adjusts optimal PWM based on thermal performance every 30 minutes (configurable)
  - Uses adaptive learning rate based on temperature stability
  - Implements three learning strategies:
    1. Proactive PWM increase when temperature is rising
    2. PWM reduction when temperature is stable below threshold
    3. Efficiency optimization when running faster than necessary with stable temperatures


- **Robust Error Handling**:
  - Tracks consecutive temperature reading failures
  - Implements safety measures after multiple failures
  - Uses last known temperature when readings fail
  - Activates fans proactively during sensor uncertainty

- **Configuration Validation**:
  - Validates all parameters against reasonable ranges
  - Automatically corrects invalid settings
  - Prevents misconfiguration issues

- **Hardware PWM Limitations**:  
  Due to device hardware limitations, the actual PWM values applied may differ from the requested values
  (e.g., setting 50 might result in ~48, or 100 might result in ~92)

## Maintenance
```bash
# Service Management
systemctl status fan-control.service   # Current state
systemctl restart fan-control.service  # Apply config changes

# Full Removal
/data/fan-control/uninstall.sh
```

### Which version am I running?

```bash
cat /data/fan-control/VERSION
journalctl -t fan-control | grep starting | tail -1
# CONFIG: fan-control v1.1.1 starting
```

Neither prints anything on builds older than v1.0.0 — those predate version identity.

### Updating

Re-run the installer. There is no auto-update: this runs as root, and a self-updating
root daemon is a large attack surface for a fan controller.

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/main/install.sh | sudo bash
```

The installer leaves `/data/fan-control/config` in place. At startup the daemon
can append missing required settings or rewrite the file to correct invalid
values or reset a stale legacy PWM path in automatic mode. A full rewrite
replaces custom comments and keeps both PWM settings.

### Does it survive a UniFi OS update?

A normal firmware update, yes. A factory reset, no.

UniFi OS runs root as an overlay: the firmware is a read-only lower layer, and your files
are in the upper layer. A firmware update replaces the lower layer. The two parts of this
install stay: the systemd unit and `/data/fan-control`.

We saw this on a UDM-SE and a UNVR with the update to UniFi OS 6.1.13. On both, fan-control
started by itself less than a minute after the boot, and the settings were still there. Other
software can disappear: on the same UDM-SE, the update removed Tailscale.

What does remove it: factory reset, `reset2defaults`, re-adoption, or any recovery flow
that rebuilds the overlay. If the service disappears, reinstall with the one-liner above.

## Project Structure
- **fan-control.sh**: The main script that monitors temperature and controls fan speed
- **VERSION**: Bare SemVer identity for the deployed daemon
- **install.sh**: Installation script that copies files and sets up the systemd service
  - Uses local runtime files first, then a pinned release, branch, or latest release
  - Verifies release tarballs and rejects unsafe archive contents before installation
- **uninstall.sh**: Script to remove the fan control system
- **fan-control.service**: Systemd service configuration
- **tests/**: Sandboxed test suite (no device, no root required); run with `tests/run-tests.sh`
- **release-please-config.json** / **.release-please-manifest.json**: Tagged-release automation configuration
- **.github/workflows/release.yml**: Builds and verifies tagged release assets

## Star History

<a href="https://www.star-history.com/?type=date&repos=iceteaSA%2Funifi-fan-control">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=iceteaSA/unifi-fan-control&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=iceteaSA/unifi-fan-control&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=iceteaSA/unifi-fan-control&type=date&legend=top-left" />
 </picture>
</a>

## Credits & Acknowledgments
- **Thermal Research**: [UCG-Max Thermal Thread](https://www.reddit.com/r/Ubiquiti/comments/1fr8xyt/)
- **System Integration**: SierraSoftworks service patterns

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/H2H719VB0U)

---

**Disclaimer**: Community project - Not affiliated with Ubiquiti Inc.  
**Compatibility**: Verified on UniFi OS 4.0.0+ (newest: 6.1.13 on UDM-SE and UNVR) | UCG-Max, UCG-Fibre, UXG-Fibre, UDM-SE, UDM-Pro-Max, UDR7, UNVR  
**License**: MIT
