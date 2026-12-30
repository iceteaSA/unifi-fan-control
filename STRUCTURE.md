# Structure

`ARCHITECTURE.md` tells how the parts operate together. This document tells where to find them and where to put a change.

## Files

| Path | Contents |
|---|---|
| `fan-control.sh` | the daemon: configuration, fan channels, sensors, states, speed |
| `fan-control.service` | systemd unit, with the daily log limit |
| `install.sh` | installation and update, with verification and rollback |
| `uninstall.sh` | removal |
| `VERSION` | version number. Release Please changes it. |
| `tests/run-tests.sh` | runs each `tests/test_*.sh` file |
| `tests/lib/harness.sh` | temporary device, replacement tools, and helper functions for the tests |
| `.github/workflows/ci.yml` | lint and tests on bash 4.4, 5.1, 5.2 and Ubuntu |
| `.github/workflows/release.yml` | release pull request, tarball and checksums |
| `README.md` | settings, states, log lines, status line |
| `TROUBLESHOOTING.md` | problems and their solutions |
| `CONTRIBUTING.md` | how to test and how to send a change |
| `AGENTS.md` | constraints that caused defects before. Read it before you change the daemon. |

## Sections of `fan-control.sh`

The daemon is one file, from top to bottom in the sequence of the start. Each section has a heading such as `###[ READER JOBS ]###`.

| Section | Functions |
|---|---|
| Logging | `read_uptime`, `log_limited` |
| Safe speed | `set_manual_mode`, `write_safe_speed`, `cleanup_failed_start`, `run_safe_speed_command` |
| Instance lock | the lock, and then the configuration with `check_param` |
| Config migration | `migrate_config`, `validate_config` |
| Reader jobs | `stop_daemon`, `exit_if_stopped`, `wait_for_reader`, `start_sensor_read`, `finish_sensor_read`, `read_cpu_temperature` |
| PWM device detection | `detect_pwm_devices`, `cleanup` |
| Core functionality | `get_smoothed_temp`, `calculate_speed`, `detect_drives`, `check_drive_nodes`, `update_drive_temperature`, `set_fan_speed` |
| State management | `update_fan_state` |
| Main execution | `write_status_line`, `rewrite_wanted_speed`, `lift_to_wanted_speed`, `wait_for_next_loop`, and the loop |

## Where to put a change

**A new setting** needs all of these, or it disappears when the daemon writes the file again:

1. a `DEFAULT_*` value
2. a `check_param` line
3. a `validate_config` line, if it is a number
4. a line in each of the three copies of the configuration in `fan-control.sh`
5. the table in `README.md`, and the range in `TROUBLESHOOTING.md`

`tests/test_config_parity.sh` finds a missing copy.

**A new sensor** uses `start_sensor_read` and `finish_sensor_read`. Do not call a hardware tool directly in the loop.

**A new log line in the loop** counts against 10,000 lines each day. Use `log_limited` if it can repeat.

**A new test** is a file `tests/test_<behavior>.sh` that loads `tests/lib/harness.sh`. The runner finds it. Use `use_stepped_clock` and `run_loops` to control each loop, and `get_pwm` to read a fan speed.
