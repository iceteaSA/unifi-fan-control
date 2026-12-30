# Troubleshooting Guide

This guide covers common issues and their solutions for the UniFi Fan Control system.

## Table of Contents

- [Service Issues](#service-issues)
- [Fan Behavior Issues](#fan-behavior-issues)
- [Temperature Monitoring Issues](#temperature-monitoring-issues)
- [Configuration Issues](#configuration-issues)
- [Installation Issues](#installation-issues)
- [Performance Issues](#performance-issues)
- [Diagnostic Commands](#diagnostic-commands)
- [Hardware Compatibility Notes](#hardware-compatibility-notes)

---

## Service Issues

### Service Won't Start

**Symptoms**: Service fails to start or immediately stops

**Check service status**:
```bash
systemctl status fan-control.service
journalctl -u fan-control.service -n 50   # Messages of systemd about the service
journalctl -t fan-control -n 50           # Messages of the script
```

**Common causes**:

1. **Missing dependencies**:
   ```bash
   # Check if ubnt-systool is available
   which ubnt-systool

   # Test temperature reading
   ubnt-systool cputemp
   ```

2. **PWM device not accessible**:
   ```bash
   # Check if PWM device exists and is writable
   ls -la /sys/class/hwmon/hwmon0/pwm1

   # If device path is different, update config
   find /sys/class/hwmon -name "pwm*"
   ```

3. **Another instance running**: The log says `ALERT: Another instance already holds the lock`. The second copy stops and changes nothing.
   ```bash
   # Find the copy that runs
   ps aux | grep fan-control
   ```
   Do not delete `/var/run/fan-control.pid` while the service runs. The file is the lock, and without it two copies can control the same fans. An old file after a crash is not a problem.

   `WARNING: No instance lock (...), continuing without it` means that the lock file did not open. The fans are under control, but a second copy would not stop. Check if `/var/run` is full or read-only.

4. **Permission issues**:
   ```bash
   # Verify service file permissions
   ls -la /etc/systemd/system/fan-control.service

   # Verify script permissions
   ls -la /data/fan-control/fan-control.sh
   ```

### Service Keeps Restarting

**Symptoms**: Service continuously crashes and restarts

**Check logs for errors**:
```bash
journalctl -u fan-control.service -n 50   # Messages of systemd about the service
journalctl -t fan-control -n 50           # Messages of the script
```

**Common causes**:

1. **Configuration errors**: Check for invalid config values
2. **Hardware issues**: PWM device becoming unavailable
3. **Temperature sensor failures**: Multiple consecutive read failures

**Solutions**:
```bash
# Reset configuration to defaults
sudo rm /data/fan-control/config
sudo systemctl restart fan-control.service

# Verify hardware access
cat /sys/class/hwmon/hwmon0/pwm1
```

---

## Fan Behavior Issues

### Fan Always Runs at Full Speed

**Symptoms**: Fan always at 255 PWM regardless of temperature

**Possible causes**:

1. **Emergency mode triggered**: Temperature at or above MAX_TEMP
   ```bash
   # Check current temperature
   ubnt-systool cputemp

   # Check MAX_TEMP setting
   grep MAX_TEMP /data/fan-control/config
   ```

2. **Sensor failure safety mode**: Multiple temperature read failures
   ```bash
   # Check for temperature reading errors
   journalctl -t fan-control | grep "ERROR.*temperature"
   ```

**Solutions**:
```bash
# Wait for temperature to drop below MAX_TEMP - HYSTERESIS
# Default: 85°C - 5°C = 80°C

# Or adjust MAX_TEMP if needed
sudo nano /data/fan-control/config
# Increase MAX_TEMP (default: 85)
sudo systemctl restart fan-control.service
```

### Fan Never Turns On

**Symptoms**: Fan stays off even when temperature rises

**Check**:
```bash
# Current temperature
ubnt-systool cputemp

# Activation threshold
grep -E "MIN_TEMP|HYSTERESIS" /data/fan-control/config

# Calculate activation temperature: MIN_TEMP + HYSTERESIS
# Default: 60°C + 5°C = 65°C
```

**Possible causes**:

1. **Temperature below activation threshold**
2. **PWM not being written to device**
3. **Service not running**

**Solutions**:
```bash
# Lower activation temperature
sudo nano /data/fan-control/config
# Decrease MIN_TEMP or HYSTERESIS
sudo systemctl restart fan-control.service

# Test manual PWM control (1 = manual mode, some drivers refuse or ignore writes in other modes)
echo 1 | sudo tee /sys/class/hwmon/hwmon0/pwm1_enable
echo 100 | sudo tee /sys/class/hwmon/hwmon0/pwm1
```

### The Fan Does Not Follow the Log (UDR7)

**Symptoms**: The log shows a high `PWM` value, but the fan is slow, or `pwm1` has a different value.

The UDR7 has its own fan service, `ufcd`. If it runs at the same time, the two services write different speeds to the same fan. A user saw `pwm1` at 55 while the log said 255. Since v1.2.3, fan-control writes its speed again in each loop, but nobody has tested it together with `ufcd`.

**Check**:
```bash
systemctl status ufcd
cat /sys/class/hwmon/hwmon0/pwm1 /sys/class/hwmon/hwmon0/pwm1_enable
```

**Solution**:
```bash
# Stop ufcd, and keep it off after a restart of the device
sudo systemctl mask --now ufcd
sudo systemctl restart fan-control.service
```

**Before you remove fan-control**, start `ufcd` again. If you do not, nothing controls the fan:
```bash
sudo systemctl unmask ufcd
sudo systemctl start ufcd
```

### The Fan Speed Jumps Every 15 Seconds (UNVR)

**Symptoms**: The fans become loud and quiet again, about every 15 seconds. `pwm1` is sometimes near 200, and the log says a lower value.

UniFi has its own fan control on the UNVR, `ufcd`. We measured it on one UNVR (UniFi OS 6.1.7) from 27 to 29 December 2026. While its own target slowly went up or down, it wrote that target about each 5 seconds. Then the two programs changed the speed in turns:

| Time (UTC) | Speed that `ufcd` wrote | Warmest disk |
|------------|-------------------------|--------------|
| 27 December, 11:17 to 13:07 | Up from about 200 to 255 | 50 to 51 °C |
| 29 December, 02:24 to 04:58 | Down from 252 to 38 | 42 to 46 °C |

Between these two times its target stayed at 100 %, and it wrote nothing for 37 hours, also with a disk at 52 °C. So the disk temperature does not tell you when the jumps start.

UniFi OS 6.1.13 does the same. On 30 December, `ufcd` wrote about 70 while fan-control wanted 107, with the disks at 44 to 46 °C.

The speed of `ufcd` can be higher or lower than the speed that fan-control wants. Since v1.2.10, fan-control looks each second. If the speed is lower than it wants, its own speed is normally back after one second, sometimes after two or three. If the speed is higher, it stays until the next check, after 15 seconds by default, because more air does no harm. Before v1.2.10, a speed of 173 or less could stay too low until the next check.

**Check**, while the fans change their speed:
```bash
for i in $(seq 1 20); do cat /sys/class/hwmon/hwmon0/pwm1; sleep 1; done
```

**Solution**: We have no tested procedure that stops the jumps on a UNVR. In our measurement they stopped without a change to the settings. We have not tested a UNVR with `ufcd` stopped, and we have not measured a different UNVR.

With the two settings below, fan-control cools the disks earlier, but the jumps can come back. On the same UNVR, we compared the same 2.8 hours of two days:

| Settings | Warmest disk | Jumps of more than 40 |
|----------|--------------|-----------------------|
| 50 and 70 (default), 27 December | 50 to 52 °C | 180 |
| 45 and 55, 28 December | 48 to 49 °C | 0 |

This does not prove that the settings helped. The second day was about 7 °C cooler outdoors, and `ufcd` was silent on that day. On 29 December, also with 45 and 55, there were 293 jumps in 2.6 hours.
```bash
sudo nano /data/fan-control/config
# Change these two lines in the editor, and save the file:
DRIVE_MIN_TEMP=45  # Default: 50
DRIVE_MAX_TEMP=55  # Default: 70

sudo systemctl restart fan-control.service
```

### Fan Oscillates/Rapid Changes

**Symptoms**: Fan speed changes rapidly or oscillates

**This indicates**:
- Temperature near threshold boundaries
- Insufficient hysteresis
- Deadband too small

**Solutions**:
```bash
sudo nano /data/fan-control/config

# Increase HYSTERESIS (prevents rapid state changes)
HYSTERESIS=7  # Default: 5

# Increase DEADBAND (prevents small PWM adjustments)
DEADBAND=2    # Default: 1

# Increase ALPHA (slower temperature response)
ALPHA=30      # Default: 20 (higher = more smoothing)

sudo systemctl restart fan-control.service
```

### Fan Runs Too Loud

**Symptoms**: Fan noise is excessive

**Solutions**:
```bash
sudo nano /data/fan-control/config

# Increase smoothing for less aggressive response
ALPHA=30      # Default: 20 (higher = more smoothing)

# Reduce maximum speed
MAX_PWM=200   # Default: 255

# Increase minimum temperature threshold
MIN_TEMP=65   # Default: 60

# Reduce learning rate for less aggressive optimization
LEARNING_RATE=3  # Default: 5

sudo systemctl restart fan-control.service
```

### Fan Spins Too Slowly / Temperature Too High

**Symptoms**: Device running warmer than desired

**Solutions**:
```bash
sudo nano /data/fan-control/config

# Lower temperature thresholds
MIN_TEMP=55   # Default: 60

# Increase minimum fan speed
MIN_PWM=100   # Default: 91

# Reduce smoothing for faster response
ALPHA=15      # Default: 20 (lower = faster response)

# Reset optimal PWM to start fresh
sudo rm /data/fan-control/optimal_pwm

sudo systemctl restart fan-control.service
```

---

## Temperature Monitoring Issues

### Temperature Readings Seem Incorrect

**Symptoms**: Temperature values don't match expectations

**Verify temperature reading**:
```bash
# Direct reading
ubnt-systool cputemp

# Check smoothed vs raw in logs
journalctl -t fan-control -n 20 | grep "TEMP:"
```

`TEMP:` is logged when the raw or smoothed value changes. It is quiet at a stable
temperature, and also during a pause of the log limit. Use `STATUS:` for the current
value. The script writes it every 10 control cycles.

**Common causes**:

1. **Smoothing effect**: System uses exponential smoothing
   - SMOOTHED temp lags behind RAW temp by design
   - Adjust ALPHA to change smoothing behavior

2. **Temperature sensor location**: CPU temp may differ from case temp

**Solutions**:
```bash
# For faster temperature response
sudo nano /data/fan-control/config
ALPHA=10  # Lower values = faster response to changes

sudo systemctl restart fan-control.service
```

### Multiple Temperature Read Failures

**Symptoms**: Logs show "ERROR: Failed to read temperature"

**Check**:
```bash
# Test temperature sensor
ubnt-systool cputemp

# Check for system issues
journalctl -xe
```

**Solutions**:
- System issue: Reboot device
- Persistent failures: Hardware problem, contact Ubiquiti support

**Safety behavior**: After 3 consecutive failures, system activates fans as safety measure

| Log line | Meaning |
|----------|---------|
| `ERROR: Failed to read temperature (attempt 1)` | A read failed. The first three failures in sequence each give a line. |
| `ERROR: Temperature reads still fail (attempt 720)` | The sensor continues to fail. This line comes at most once each hour. |
| `... - no more failure lines for up to 1 hour` | The sensor fails now and then. The log is quiet for the rest of the hour, but the fans still react. |
| `FIXED: Temperature reads work again (failures: 5)` | The sensor gives good readings again. |

---

### Drive Temperature Floor Is Active

**Symptoms**: The fan runs while CPU temperature is below its activation threshold, or `DRIVE:` appears in the log.

The drive floor is separate from the CPU curve. It starts at 50°C and reaches maximum PWM at 70°C by default. A device without a readable drive stays silent and keeps the existing CPU-only behavior.

The `drives floor` line names the drive that sets the minimum fan speed. To limit
temperature checks to specific drives, set `DRIVE_TEMP_ENABLED=true` and list their
paths in `DRIVE_TEMP_DEVICES`, separated by commas or newlines. To check all drives again,
set `DRIVE_TEMP_ENABLED=auto`. You can leave the list in the config.

**Check**:
```bash
journalctl -t fan-control -n 50 | grep "DRIVE:"
```

**Tune or disable it**:
```bash
sudo nano /data/fan-control/config

DRIVE_MIN_TEMP=55        # Start the floor later
DRIVE_MAX_TEMP=75        # Reach maximum PWM later
# DRIVE_TEMP_ENABLED=false  # Skip drive detection entirely

sudo systemctl restart fan-control.service
```

### Drive Read Failures

**Symptoms**: `DRIVE:` lines in the log contain `read failed`, or the fans run at a constant speed although the drives are cool.

With `DRIVE_TEMP_ENABLED=true`, use whole-drive paths such as `/dev/sda` or
`/dev/nvme0n1`. If the log says `No valid paths in DRIVE_TEMP_DEVICES`, check for
an empty list, partition names or missing `/dev/` prefixes. If it says
`No drives match DRIVE_TEMP_DEVICES`, the paths are valid but the drives are
missing. The daemon checks again at each drive interval. Until a selected drive
gives its first reading, only the CPU controls the fans.

| Log line | Meaning |
|----------|---------|
| `DRIVE: /dev/sda read failed; keeping its last good temperature 57°C` | The drive was readable before. Its last good temperature still counts for the floor. |
| `DRIVE: /dev/sda read failed; excluding it from floor` | The drive gave no reading since the start, or its device is gone. It does not count for the floor. |
| `DRIVE: /dev/sda is gone for 10 checks; removing it from the list` | You removed the drive, or it stopped working completely. If it returns, the script finds it again. |
| `DRIVE: No drive gave a reading in 3 checks; floor is at least 173pwm` | At least one drive was readable before, and now none is. The fans run at the safe speed or faster until the first good reading. |
| `DRIVE: All cached drives unreadable; floor disabled` | No drive gave a reading since the start. The CPU curve alone controls the fans. |
| `DRIVE: /dev/sda read recovered` | The drive gives good readings again. |

The controller tries each drive again at each check, and it looks for new drives. These replies count as a failed read:

- no temperature, or a temperature below 5°C or above 120°C
- `smartctl` ends with bit 0 or bit 1 set in its exit status
- no reply in 10 seconds, or an earlier read of the same drive did not end

The higher bits of the `smartctl` exit status report faults in the drive or in its logs. They do not stop the temperature reading, but examine the drive when they are set.

**Check**:
```bash
for d in /dev/sd?; do
    sudo smartctl -a "$d" >/dev/null
    echo "$d exit status $?"
done
```

### Fans Run After the Service Stops

This is correct. A stop or a failed start leaves the fans at the safe speed, the middle between `MIN_PWM` and `MAX_PWM`. Nothing else cools the device while the service does not run. `uninstall.sh` sets the fans to 0.

If the service crashes or the system kills it, systemd runs `fan-control.sh --safe-speed`, which sets the same speed. The log then says `SET: Safe speed 173pwm after the end of the daemon`. You can also run this command by hand while the service is stopped. While the service runs, the command changes nothing.

---
## Configuration Issues

### Configuration Changes Not Applied

**Symptoms**: Changes to config file don't take effect

**Solution**:
```bash
# Always restart service after config changes
sudo systemctl restart fan-control.service

# Verify service restarted successfully
systemctl status fan-control.service
```

### Invalid Configuration Values

**Symptoms**: Logs show "CONFIG: Invalid value" messages

**The system**:
- Automatically detects invalid values
- Uses defaults for invalid parameters
- Updates config file with corrected values

**Check corrected values**:
```bash
journalctl -t fan-control | grep "CONFIG:"
cat /data/fan-control/config
```

**Valid ranges**:
- MIN_PWM: 0-255
- MAX_PWM: MIN_PWM-255
- MIN_TEMP: 30-80°C
- MAX_TEMP: MIN_TEMP-100°C
- HYSTERESIS: 1-15°C
- CHECK_INTERVAL: 5-60 seconds
- TAPER_MINS: 1-240 minutes
- MAX_PWM_STEP: 1-50
- DEADBAND: 0-10°C
- ALPHA: 1-99
- LEARNING_RATE: 1-20

### Missing Configuration Parameters

**Symptoms**: Logs show "CONFIG: Missing parameter detected"

**The system**:
- Automatically detects missing parameters
- Adds them with default values
- Updates config file

**No action needed** - system handles this automatically

---

## Installation Issues

### Installation Fails

**Common issues**:

1. **Not running as root**:
   ```bash
   # Use sudo
   sudo ./install.sh
   ```

2. **Missing dependencies**:
   ```bash
   # Check for required commands
   which systemctl
   which curl
   ```

3. **Directory not writable**:
   ```bash
   # Check permissions
   ls -la /data

   # May need to create /data if it doesn't exist (unusual)
    sudo mkdir -p /data
    ```

### Release Download or Checksum Failure

The default installer uses the latest tagged release. To retry a known release:

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/main/install.sh | sudo FAN_CONTROL_VERSION=v1.2.0 bash
```

The installer verifies the downloaded tarball against the matching
`SHA256SUMS`. A checksum or archive validation failure leaves the installed
files unchanged. Check the installed identity with:

```bash
cat /data/fan-control/VERSION
```

### DNS Failure Resolving `release-assets.githubusercontent.com`

GitHub redirects release downloads from `github.com` to
`release-assets.githubusercontent.com`. A verified install needs both names to
resolve. If the installer names `release-assets.githubusercontent.com`, fix the
device's resolver, DNS filter, or stale cache. The installer and release are not
the cause.

The installer also checks `raw.githubusercontent.com` and reports whether it is
reachable. If it is reachable and the resolver cannot be fixed immediately, use
the exact tag from the error message to opt in to the fallback:

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/v1.2.0/install.sh | sudo FAN_CONTROL_ALLOW_UNVERIFIED=v1.2.0 bash
```

This is a deliberate one-install exception. It downloads tagged files from
`raw.githubusercontent.com` and skips SHA256 verification; it does not weaken the
file-size, syntax, or payload validation checks. Fixing DNS and using the verified
release path remains the right fix.

### Branch-Specific Installation Fails

**Issue**: Can't install from a specific branch

Branch installs are for development only and are not checksum-verified.

```bash
curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/main/install.sh | sudo FAN_CONTROL_BRANCH=feature/example bash

# Or install local runtime files from a checkout
git clone https://github.com/iceteaSA/unifi-fan-control.git
cd unifi-fan-control
sudo ./install.sh
```

---

## Performance Issues

### High CPU Usage

**Normal behavior**: Script is very lightweight

**If experiencing high CPU usage**:
```bash
# Check if multiple instances running
ps aux | grep fan-control.sh

# Stop the service, then stop each copy that remains
sudo systemctl stop fan-control.service
sudo pkill -f '[/]data/fan-control/fan-control.sh'
sudo systemctl start fan-control.service
```

### Excessive Logging

**Symptoms**: Too many log messages

**Check log volume**:
```bash
journalctl -t fan-control --since "1 hour ago" | wc -l
```

**Note**: The service can write 10,000 lines each day. After that, the system drops its messages.

Thus the script limits the messages that can repeat, for about one hour at a time:

| Messages | Limit |
|---|---|
| Readings and speeds: `TEMP:`, `CALC:`, `DEADBAND:`, `TAPER:`, `SET:`, and the drive floor | 180 |
| State changes: `STATE:` and `ALERT:` | 40 |
| Trouble with fans, drives and files | 40 |

The last message before a pause says `no more lines of this kind for up to 1 hour`. The fans still react during the pause. The `STATUS:` line and the line about a drive that is gone have no such limit.

**Solutions**:
```bash
# Increase check interval to reduce logging frequency
sudo nano /data/fan-control/config
CHECK_INTERVAL=30  # Default: 15 seconds

sudo systemctl restart fan-control.service
```

---

## Diagnostic Commands

Use `journalctl -t fan-control` to read the messages of the script. `journalctl -u fan-control.service` does not show all of them. On two devices, 44 to 64 percent of the lines were missing there.

### Essential Checks

```bash
# Service status
systemctl status fan-control.service

# Live log monitoring
journalctl -t fan-control -f

# Recent logs
journalctl -t fan-control -n 50

# Current temperature
ubnt-systool cputemp

# Current PWM value
cat /sys/class/hwmon/hwmon0/pwm1

# Current status line
sudo cat /run/fan-control.status

# Current configuration
cat /data/fan-control/config

# Installed release identity
cat /data/fan-control/VERSION

# Optimal PWM value
cat /data/fan-control/optimal_pwm

# Check for errors
journalctl -t fan-control | grep -E "ERROR|FATAL|ALERT"
```

### State Information

```bash
# View recent state transitions
journalctl -t fan-control | grep "STATE:"

# View recent PWM changes
journalctl -t fan-control | grep "SET:"

# View learning activity
journalctl -t fan-control | grep "LEARNING:"

# View status updates
journalctl -t fan-control | grep "STATUS:"
```

### Performance Analysis

```bash
# Temperature trends (last hour)
journalctl -t fan-control --since "1 hour ago" | grep "TEMP:"

# Daemon heartbeat and current temperature
journalctl -t fan-control --since "1 hour ago" | grep "STATUS:"

# PWM adjustments (last hour)
journalctl -t fan-control --since "1 hour ago" | grep "SET:"

# State changes (last 24 hours)
journalctl -t fan-control --since "24 hours ago" | grep "STATE:"
```

---

## Getting Help

If you're still experiencing issues:

1. **Gather diagnostic information**:
   ```bash
   # Save complete logs
   journalctl -t fan-control --since "1 hour ago" > fan-control-logs.txt

   # Save configuration
   cat /data/fan-control/config > fan-control-config.txt

   # Save system info
   uname -a > system-info.txt
   ubnt-systool version >> system-info.txt
   ```

2. **Create a GitHub issue** with:
   - Device model and UniFi OS version
   - Description of the problem
   - Relevant logs
   - Configuration file
   - Steps to reproduce

3. **Check existing issues**: https://github.com/iceteaSA/unifi-fan-control/issues

---

## Hardware Compatibility Notes

### Service disappeared after a UniFi OS update

Check whether it is actually gone, or just stopped:

```bash
systemctl status fan-control.service
ls -l /data/fan-control/ /etc/systemd/system/fan-control.service
```

If both the unit and `/data/fan-control` are missing, the overlay was rebuilt — that is a
factory reset, `reset2defaults`, re-adoption, or a recovery flow, not a routine firmware
update. UniFi OS keeps the firmware as a read-only lower layer and your files in an upper
layer. A normal update keeps the two parts of this install, but it can remove other software.
The update to UniFi OS 6.1.13 removed Tailscale from a UDM-SE, and fan-control continued to run.

Reinstall with the one-liner in the README. Your config comes back only if
`/data/fan-control/config` survived.

### Unsupported hardware: UniFi switches (USW line)

`-sh: bash: not found` on a USW means exactly what it says. Switches run BusyBox `sh`,
not bash, and nothing is installed when this happens — it fails on the first command.

Four separate things block it, not one: no bash (the daemon uses `[[ ]]`, `(( ))` and
arrays throughout), no `ubnt-systool` for CPU temperature, no systemd, and fans that are
firmware controlled rather than exposed to userspace.

The last one is the decisive one, and it is measured rather than assumed. On a USW
Enterprise 48 PoE running 7.5.9:

```
# ls /sys/class/hwmon/*/pwm* 2>/dev/null || echo "no pwm files"
no pwm files
```

No PWM files means the fans are not reachable from userspace at all, so no script can
control them — a POSIX `sh` rewrite with a different temperature source would still have
nothing to write to.

To check your own device:

```sh
ls /sys/class/hwmon/*/pwm* 2>/dev/null || echo "no pwm files"
command -v ubnt-systool || echo "no ubnt-systool"
```

If the first command ever starts printing paths after a firmware update, that changes the
answer — worth re-checking after a major version jump.

No output from the first means the fans are not software-controllable there, and no
script of any kind will help.

### Different PWM Device Paths

To see the channel names, check both the class and device directories. The UDM-SE
can have channels only in the second location.

```bash
ls /sys/class/hwmon/hwmon*/pwm[1-9] /sys/class/hwmon/hwmon*/device/pwm[1-9] 2>/dev/null
journalctl -t fan-control -n 100 | grep -E 'CONFIG:|DETECT:|FATAL:'
```

Use the complete paths in manual mode. For example, two controllers can both
have a `pwm1`. Select either or both by path.

```bash
FAN_PWM_AUTODETECT=false
FAN_PWM_DEVICES="/sys/class/hwmon/hwmon0/pwm1,/sys/class/hwmon/hwmon1/device/pwm1"
```

If the log warns that both PWM keys are set, the nonempty list takes
precedence. Check each path in `FAN_PWM_DEVICES`, including any on later
lines. To return to the single path, set `FAN_PWM_DEVICES=""` and restart
the service. Keep `FAN_PWM_DEVICE` valid for a rollback to an older release.

Use the PWM value files themselves. The daemon handles the matching
`pwmN_enable` files. A fan can read 0 RPM while starting, so verify which fans
are connected before excluding one. If no listed channel accepts writes, check
the paths immediately. The safe-speed command also uses the list. A nonempty
list never falls back to another channel.

### Hardware PWM Limitations

The actual PWM value may differ from requested value (e.g., setting 50 might result in ~48). This is a hardware limitation and is expected behavior.
