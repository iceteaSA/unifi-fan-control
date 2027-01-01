# AGENTS.md

Adaptive fan controller for UniFi OS devices (UCG-Max, UCG-Fibre, UXG-Fibre, UDM-SE, UDM-Pro-Max, UDR7, UNVR). Pure bash — no build system or package manager.

## What this repo actually is

- `fan-control.sh` — the entire application: a single long-running bash daemon (config bootstrap → migration → validation → PWM auto-detection → state machine loop). All logic lives here.
- `install.sh` / `uninstall.sh` — run ON the UniFi device as root. `install.sh` uses complete local payloads first, then a checksum-verified pinned release (`FAN_CONTROL_VERSION`), an unverified branch (`FAN_CONTROL_BRANCH`), or the latest checksum-verified release. Tagged releases (`vX.Y.Z`) are the production identity.
- `fan-control.service` — systemd unit installed to `/etc/systemd/system/`; runs `/data/fan-control/fan-control.sh` as root.
- `VERSION` — repository release identity, stored as bare SemVer and logged at daemon startup.
- Runtime state on device: `/data/fan-control/{config,optimal_pwm}` plus `/var/run/fan-control.pid`, the status line `/run/fan-control.status`, and in `/run/fan-control/` the output files of the reader jobs and `temp_state`. The loop must not write to `/data`, because it is flash storage. The one exception is `optimal_pwm`, at most each 30 minutes.

## Verification

The four local gates matching CI are:

```bash
bash -n fan-control.sh install.sh uninstall.sh tests/*.sh tests/lib/*.sh
bash tests/run-tests.sh
shellcheck fan-control.sh install.sh uninstall.sh tests/*.sh tests/lib/*.sh
shfmt -i 4 -ci -d fan-control.sh install.sh uninstall.sh tests/*.sh tests/lib/*.sh
```

The sandboxed suite needs no device or root; it uses `FAN_CONTROL_*` env seams to override device paths (`grep -ohE 'FAN_CONTROL_[A-Z_]+' *.sh | sort -u` for the current list). CI tests Bash 4.4, 5.1, 5.2, and native Ubuntu under mawk. ShellCheck and shfmt are both hard-zero — there is no baseline any more.

**Match CI's tool versions or the gates lie.** CI pins `shellcheck v0.12.0` and `shfmt v3.15.0` (see `.github/workflows/ci.yml`). Older ShellCheck emits findings 0.11 dropped — an apt-installed runner once failed on SC2002 that a local 0.11 run passed cleanly, so a green local gate meant nothing. Check with `shellcheck --version` before trusting a local pass.
- Nothing here runs on a dev machine: the script hard-requires `ubnt-systool` (UniFi-only) and writable `/sys/class/hwmon/*/pwm*`. Real testing means deploying to a device and watching `journalctl -t fan-control -f`. CONTRIBUTING.md lists the manual test scenarios (cold start, hot start, state transitions, sensor failure).
- To test a branch on a device: `sudo FAN_CONTROL_BRANCH=<branch> ./install.sh`. Branch installs are unverified; use a release pin for a checksum-verified deployment.
- Each release needs a description in plain English above the commit list. See "Releases" in CONTRIBUTING.md.

## Hard-earned constraints (from CONTRIBUTING.md + code)

- **Never remove config parameters.** The script self-heals configs: `check_param` appends missing keys, `validate_config` clamps bad values, and `migrate_config` rewrites old configs idempotently. New parameters need a `DEFAULT_*`, a `check_param` line, a `validate_config` line (if numeric), AND entries in all three heredoc config-rewrite blocks (initial create, corrected-values rewrite, migration rewrite) — they duplicate the full parameter list and drift silently if you miss one.
- All writes to config/state files must go through the atomic tmp-file + `mv` pattern (`atomic_write_file`).
- **Do not use `read -t`.** On bash 5.1 it can lose its time limit when a job ends at the same moment, and then it never returns. v1.2.3 froze because of that: 7 of 33,762 normal sensor reads in a container, without a line in the log. An external `sleep` always ends. `tests/test_wait_always_ends.sh` guards this.
- **Never call `exit` from a signal trap at a random moment.** Bash can be inside a builtin or a `$(...)`, and then the EXIT trap crashes before it writes the safe speed (29 of 1,395 stops on 5.1.4). The trap only sets `STOP_STATUS`, and the daemon exits in `exit_if_stopped`. Use one `$(...)` for each command in the loop, because bash 5.2 can crash when a signal comes between two of them. Known limit: on bash 5.2 about 1 of 2,000 stops right after a start loses the signal, and systemd then ends the daemon and sets the safe speed.
- **fan-control is not the only program that writes the fan speed.** UniFi's own fan control, `ufcd`, does it too. On one UNVR (UniFi OS 6.1.7, measured 2026-12-27 to 2026-12-29), it wrote about each 5 seconds while its own target slowly went up or down. At a target of 100 % it wrote nothing for 37 hours. The drive temperature does not tell when it writes: it was silent at 52 °C and active at 42 °C. Its value can be higher or lower than ours: a 255 of ours was 210 again after 5 seconds, and a 107 became 38. The UDR7 also has `ufcd`. Thus `wait_for_next_loop` calls `lift_to_wanted_speed` each second. It writes our speed again to a channel that is lower, and it leaves a higher one until the next loop, because more air is safe. Above `SAFE_PWM` it writes also when the value looks correct: `adt7475` shows the value that it was told, also when its write to the chip failed. Just after a write, it can also show the old value for 2 seconds. Thus a lowered fan of the UNVR was back after 0.9, 2.2 and 0.9 seconds. `pwm=` in the status line is the last value that we wrote, not the value that the chip has. To see that one, read `pwm1` each second.
- `MAX_PWM_STEP` is only for noise. It must not limit an emergency or the drive floor.
- Fans must never be left stopped or in an undefined state. The EXIT traps in `fan-control.sh` write the safe speed (the middle between `MIN_PWM` and `MAX_PWM`) on a stop and on a failed start, because nothing else cools the device then and systemd can fail to start the program again. Only `uninstall.sh` ends with PWM 0, after it stops the service, because a person is present. Preserve this on any shutdown-path change.
- PWM detection has two strategies for a reason: hwmon class dirs (UCG-Max, UNVR) then raw `device/` symlink paths (UDM-SE, whose adt7475 driver exposes no class-level pwm files). Sysfs permissions lie — writability is proven by writing the current value back, not by `test -w`.
- Logging goes to syslog via `logger -t fan-control` with `PREFIX:` tags — ALERT, COLDSTART, CONFIG, DEADBAND, DETECT, DRIVE, ERROR, FATAL, FIXED, INIT, LEARNING, MIGRATE, SET, START, STATE, STATUS, TAPER, WARNING. Keep the pattern; TROUBLESHOOTING.md and users grep on those tags.
- **The unit caps logging at 10000 lines/day (`LogRateLimitBurst`, 24h rolling window).** The daemon once emitted ~19200/day and went silent by midday, taking every startup diagnostic with it on any afternoon restart. `TEMP:`/`CALC:`/`DEADBAND:` therefore log on a ≥2 °C change against the last *logged* value, not per cycle — comparing against the *previous* value is not enough, because a device oscillating 66/67 °C defeats it (45% of readings differ from their predecessor). `CALC:` and `DEADBAND:` need a change of 5 °C, because the `SET:` line already shows each speed change. Any line that can repeat must go through `log_limited`, with the group `loop` (180 lines an hour), `state` (40) or `device` (40). With 72 `STATUS:` lines and 60 lines about failed CPU reads, that is below 10,000 a day at `CHECK_INTERVAL=5`. A new group or a higher limit needs that sum again. The line `is gone for 10 checks` has no limit, because users watch for it.
- **Count and read log lines with `journalctl -t fan-control`, never with `-u`.** journald often cannot assign the short `logger` process to the unit. On two devices, `-u` missed 44-64% of the lines (2026-12-27). The daily cap counts only the assigned lines, so older counts in this repository are about half of the true number.
- Bash-only arithmetic (integer) except where `awk` is deliberately used for float smoothing — don't "simplify" the awk calls back to integer math; that caused drift before (see git history).
- **Never cache a one-shot reading of a mechanism with settling time.** This shipped twice. Drive detection excluded a drive unreadable at one instant for the whole process lifetime; fan detection read RPM *before* commanding any PWM, so after a restart it sampled what the EXIT trap left behind (fans at 0) and could drop a channel permanently — non-deterministically, since it depended on which fan was still coasting. Measured spin-up: ~1 s to register RPM, ~6 s to settle. Both paths now probe first, treat an absent reading as *unknown* rather than *absent*, and re-check periodically. A sensor read that decides something permanent is the bug.
- **Never wait directly for a hardware tool in the loop.** `timeout` cannot end a process that is stuck in the kernel, and `$(...)` also waits for each child that keeps the output open. Use `start_sensor_read` and `finish_sensor_read`: one background job for each sensor, output in a file, a common limit of 10 seconds, and no second job while an old one lives.
- Drive temperature is an independent PWM **floor**, not an input to `calculate_speed` — the CPU curve is calibrated 65-85 °C and an SSD idling at 47 °C would be inert there. It is applied *after* `set_fan_speed`'s `STATE_OFF` override (it is the only thing allowed to lift PWM out of OFF), and takes the hottest of all drives. A drive that fails keeps its last good temperature. After 3 checks without a reading from any drive, the floor is at least the safe speed. A drive that gave no reading since the start does not count, or an SSD without a sensor would hold the fans at the safe speed for ever. `nvme smart-log -o json` reports **kelvin**; `smartctl -j -A` reports **celsius** under the same field name — inverting that pins the fan to max forever.

## Device toolchain (measured, not assumed)

Measured on a UCG-Max: **bash 5.1.4 · GNU tar 1.34 (`/bin/tar`) · jq 1.6 · curl 7.74.0 · mawk 1.3.4 · smartctl 7.2 · systemd 247 · Debian 11 bullseye · aarch64 · busybox 1.30.1 present but not `tar`**. **UniFi OS 6.1.13 has a newer base** (UDM-SE and UNVR, read 2026-12-30): bash 5.2.37 on both, and on the UDM-SE also Debian 13 trixie and GNU tar 1.35. So devices with bash 5.1 and with bash 5.2 are in use, and a change must work on both.

**UniFi OS is Debian, not Alpine Linux — and the confusion has a specific cause.** UDM-SE and UNVR kernel strings read `aarch64-linux-4.19.152-ui-alpine` / `-alpine-unvr`, which is the **Annapurna Labs Alpine AL-324 SoC**, not the distro. (The UCG-Max is Qualcomm IPQ5332 and carries no such string.) That homophone produced a documented-but-false claim in this repo that BusyBox tar strips leading `/` and `../` on device. It does not: `tar` is GNU 1.34, which **preserves** traversal paths and correctly flags hardlinks. The stripping and hardlink-misreporting belong to BusyBox tar in the **Alpine CI containers** — a different parser from the one on the install path, so CI-observed tar behaviour says nothing about the device. Run `--version` on the device before building on any belief about what it ships.

`install.sh` validates raw tar headers *after* verifying SHA256, so that parser only ever sees an archive matching a published checksum. Worth knowing before extending it: the threat it addresses requires an attacker who already controls the release, and who would edit `install.sh` itself — which `curl | sudo bash` fetches unverified.

## Conventions

- Commits: conventional-commit style (`feat:`, `fix:`, `docs:`, `test:`, `refactor:`), imperative, ≤72-char subject. Each `feat:` or `fix:` on `main` makes a new public release, and its subject goes into the changelog for users. So use `test:` for a repair of a test. Branches: `feature/`, `fix/`, `docs/`, `refactor/`, `ci/` prefixes.
- Docs that must stay in sync with code changes: README.md (config table, features), TROUBLESHOOTING.md (known issues), CHANGELOG.md (Keep a Changelog format).
- PRs use `.github/PULL_REQUEST_TEMPLATE.md`.
