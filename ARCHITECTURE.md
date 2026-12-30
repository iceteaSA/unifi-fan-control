# Architecture

This document tells how the parts operate together and why. `README.md` has the settings and the log lines. `STRUCTURE.md` tells where each file is.

## Overview

`fan-control.sh` is one bash daemon. It has no build step and no dependencies other than the tools of UniFi OS. A systemd unit starts it as root. `install.sh` and `uninstall.sh` run on the device. The daemon does not use the network.

One rule has priority over all others: a failure ends with moving air.

## Start

The daemon does these steps in this sequence:

1. Take the instance lock. A second copy stops here and changes nothing. If the lock file does not open, the daemon continues without a lock, because cooling is more important.
2. Read the configuration. Add missing required parameters, correct bad values, and write the file again if necessary. All three config writers keep `FAN_PWM_DEVICE` and `FAN_PWM_DEVICES` so older versions can still read the single path. Without a `DRIVE_TEMP_DEVICES` key, `DRIVE_TEMP_ENABLED=true` means `auto` in memory.
3. Find the fan channels. Set each one to manual mode, and write its current value back to prove that it accepts a write.
4. Set the fans to `MAX_PWM` for two seconds, and read their speed for the log. The legacy single-path setting skips the two-second probe.
5. Read the temperatures of the drives and the CPU.
6. Select the first state. Above `MIN_TEMP`, the fans turn immediately.

Until step 3 has a result, a failure writes the safe speed to all channels that the settings allow and the script can find. After that, each stop does the same for the channels that it controls.

## Control loop

Each loop does these steps, and then waits for `CHECK_INTERVAL` seconds:

1. Read the CPU temperature and smooth it.
2. Read the drive temperatures, if `DRIVE_CHECK_INTERVAL` is over.
3. Select the state and the speed.
4. Write the speed to each channel. The daemon writes it also when it did not change, because the firmware can reset a channel. UniFi's own fan control can change it too. Thus, during the pause (`wait_for_next_loop`), the daemon reads each channel each second and lifts a channel that is lower than the wanted speed (`lift_to_wanted_speed`). A higher speed stays until the next loop. Above the safe speed, the daemon writes each second also when the value looks correct.
5. Replace the status line in `/run/fan-control.status`.
6. After each 10 loops, look for the fan channels again.

### States

| State | Speed | Ends when |
|---|---|---|
| `OFF` | 0 | the temperature reaches `MIN_TEMP + HYSTERESIS` |
| `ACTIVE` | a quadratic curve from `MIN_PWM` to `MAX_PWM` | the temperature is at or below `MIN_TEMP` |
| `TAPER` | `MIN_PWM` | `TAPER_MINS` are over, or the device is warm again |
| `EMERGENCY` | `MAX_PWM` | the temperature is `HYSTERESIS` below `MAX_TEMP` |

### What can change the speed after the state

These rules apply in this sequence. `set_fan_speed` contains them.

1. In `EMERGENCY`, the speed is `MAX_PWM`.
2. In `OFF`, the speed is 0.
3. The ramp (`MAX_PWM_STEP`) limits the change of the CPU curve in one loop. It is only for noise, so it does not limit an emergency or the drive floor.
4. The drive floor is the minimum speed for the hottest drive. It is the only rule that can start the fans in `OFF`.

The drives do not go into the CPU curve. The curve starts at 65 °C, and a drive is already too warm at that temperature.

## Stop

A signal can arrive while bash is inside a command, and an exit at that moment can crash bash before the cleanup. Thus the traps for INT and TERM only set `STOP_STATUS`. The daemon exits at the next safe point (`exit_if_stopped`): after each wait for a sensor, and before and after the pause of the loop.

The exit trap then writes the safe speed, the middle between `MIN_PWM` and `MAX_PWM`. A crash or a kill does not run this trap. For that case, systemd starts `fan-control.sh --safe-speed` after each end of the daemon (`ExecStopPost`).

## Sensors

A tool that reads hardware can hang in the kernel, and then no signal stops it. Thus each read is a background job in its own process group (`start_sensor_read`, `finish_sensor_read`). The loop waits for 10 seconds at most (`wait_for_reader`). It waits with an external `sleep`, because `read -t` of bash 5.1 can lose its time limit and then never returns. While an old job of a sensor continues to run, no second job starts.

- **CPU:** After 3 failed reads in sequence, the fans go to `MAX_PWM`.
- **Drives:** In automatic mode the daemon searches for device nodes. With `DRIVE_TEMP_ENABLED=true` it checks the paths in `DRIVE_TEMP_DEVICES` at each interval, including drives that were missing at startup. All selected drives are read at the same time. A drive that does not answer keeps its last good temperature. After 3 checks in which no drive answers, the fans run at the safe speed or faster. `nvme` gives Kelvin, and `smartctl` gives Celsius.
- **Fans:** A speed of 0 RPM is not proof that a channel has no fan. The daemon controls each channel that accepts a write.

## Fan channels

Automatic detection searches `/sys/class/hwmon/hwmon*/pwm*` first and then the device folders if it finds no channels, as needed on the UDM-SE. With `FAN_PWM_AUTODETECT=false`, the candidates are the full paths in `FAN_PWM_DEVICES`. A missing or empty list selects the legacy `FAN_PWM_DEVICE` path if present, otherwise the default path.

The daemon keeps the configured candidates separate from the writable channels in `CONTROLLED_PWM_DEVICES`. Automatic detection and manual lists retry unavailable channels every 10 loops. A single `FAN_PWM_DEVICE` stays in the controlled set without an RPM check or periodic detection, even if the path temporarily disappears. Manual mode uses the same paths for failed starts, shutdown, the systemd safe-speed command and uninstall.

Drivers do not agree on a write in automatic mode. `lm63` refuses it. `adt7475` accepts it and ignores it. Thus the daemon sets `pwmN_enable=1` first. This value is manual mode in each Linux driver.

## Files on the device

| Path | Contents | After a reboot |
|---|---|---|
| `/data/fan-control/config` | settings of the user | stays |
| `/data/fan-control/optimal_pwm` | learned start speed | stays |
| `/data/fan-control/VERSION` | installed version | stays |
| `/run/fan-control/` | output of the sensor jobs, last smoothed temperature | gone |
| `/run/fan-control.status` | status line for an outside watch | gone |
| `/var/run/fan-control.pid` | instance lock | gone |

The control loop does not write to `/data`, with one exception: `optimal_pwm`, at most each 30 minutes. `/data` is flash storage.

## Log

The unit permits 10,000 lines each day. After that, systemd drops the lines until the next day, also the important ones. Thus a line in the loop appears only when something changed. A line that can repeat goes through `log_limited`. It has one limit for each hour and group: `loop` for readings and speeds, `state` for state changes, and `device` for trouble with fans and drives.

Each line comes from a short `logger` process. It is often gone before journald finds its unit, and then the line has no unit name. Thus `journalctl -t fan-control` finds the lines that `journalctl -u` misses. Messages of systemd about the service are only in `journalctl -u`.

## Installation

`install.sh` selects one source: the files next to it, a release with a verified checksum, or a branch without verification. It puts the new files next to the old ones and keeps a copy of the old ones. Then it replaces each file in one step. If a step fails, or if the connection breaks, it puts the old files back and starts the old version again. It never changes `config`.

`uninstall.sh` stops the service, sets the fans to 0, and removes the files.

## Tests

The tests run without a device and without root. `tests/lib/harness.sh` makes a temporary folder with a copy of the hardware files. Small scripts in that folder replace `ubnt-systool`, `nvme`, `smartctl`, `logger` and `sleep`. The `FAN_CONTROL_*` variables point the daemon to that folder.

A test cannot show how a real fan or a real driver reacts. Thus each release that changes the control of the fans runs on a device first.
