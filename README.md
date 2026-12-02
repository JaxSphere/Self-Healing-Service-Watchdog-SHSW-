# SHSW: Self-Healing Service Watchdog

A small Bash tool for Linux that watches your **systemd `--user` services**, notices when one crashes or fails its health check, restarts it with exponential backoff, logs *why* it died, and gives up with an alert after repeated failures. It needs **no root**.

```
$ shsw status
SERVICE        UNIT                   ACTIVE    HEALTH  RESTARTS  STATE    LAST EVENT / REASON
beacon-web     beacon-web.service     active    ok      2/3       OK       2026-11-30 23:33:55
demo-broken    demo-broken.service    failed    FAIL    3/3       FAILED   2026-11-30 23:34:06  unit is failed (result=exit-code, ...)
```

CIT 244 final project.

---

## Contents

- [Features](#features)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Configuration](#configuration)
- [Usage](#usage)
- [Scheduling](#scheduling-timer-or-cron)
- [Demo](#demo) (full guide: [DEMO.md](DEMO.md))
- [Tests](#tests)
- [Project layout](#project-layout)
- [Troubleshooting](#troubleshooting)
- [FAQ](#faq)
- [License](#license)

---

## Features

- **Detection:** `systemctl --user is-active`, plus optional health checks: a TCP port must be listening (`ss`), and/or an HTTP URL must answer 2xx/3xx within a timeout (`curl`).
- **Recovery:** `systemctl --user restart`, verified after a settle delay. Failed restarts back off exponentially (`backoff`, ×2, ×4, …, capped).
- **Give-up:** after `max_restarts` attempts the service is marked **FAILED**, an alert is raised once, and SHSW stops touching it until you run `shsw reset`.
- **Forensics:** on every failure the last 20 lines of `journalctl --user -u <unit>` go into the log, together with how the process ended (for example `killed by SIGKILL` or `exited with status 1`).
- **Logging:** `~/.local/state/shsw/shsw.log` and syslog (`logger -t shsw`).
- **Alerts:** a desktop popup via `notify-send` when available, plus an `ALERT` line in the log, syslog (priority `crit`) and stderr.
- **Safe:** `flock` prevents concurrent runs, plus `set -euo pipefail`, cleanup traps, atomic state writes, dependency checks and distinct exit codes.
- **Config validation:** every error is reported with `file:line`, covering missing keys, bad ports and URLs, unknown keys and units systemd doesn't know.

## How it works

```
             ┌──────────── every pass (check / run / timer) ────────────┐
             ▼                                                          │
   is-active? + TCP? + HTTP? ──healthy──► OK  (count resets after       │
             │                               stable_window seconds)     │
         unhealthy                                                      │
             │  save journal excerpt to log                             │
             ▼                                                          │
   restarts < max_restarts ?──no──► FAILED + ALERT (until shsw reset)   │
             │yes                                                       │
   backoff window passed ?──no──► BACKOFF (try on a later pass) ────────┤
             │yes                                                       │
   systemctl --user restart, wait `settle`, re-check                    │
             ├── healthy ──► RECOVERED ─────────────────────────────────┤
             └── still bad ─► next attempt after backoff·2^(n-1) ───────┘
```

The backoff never blocks: SHSW records when the next attempt is allowed and moves on, so one sick service never delays checks of the others.

## Requirements

| Needed | For |
|---|---|
| Bash ≥ 4.3, coreutils | everything |
| `systemctl`, `journalctl` (systemd with a user manager) | control and logs |
| `flock` (util-linux), `logger` | locking, syslog |
| `ss` (iproute2) | only if a service uses `tcp_port` |
| `curl` | only if a service uses `http_url` |
| `notify-send` (libnotify) | optional desktop alerts |
| `python3` | only for the demo |

## Installation

```bash
git clone https://github.com/JaxSphere/Self-Healing-Service-Watchdog-SHSW-.git shsw && cd shsw
./install.sh                    # copy files only
./install.sh --enable-timer     # ...and start the every-minute timer
```

`install.sh` runs as your normal user and installs:

| File | Destination |
|---|---|
| `shsw` | `~/.local/bin/shsw` |
| `lib/*.sh` | `~/.local/share/shsw/lib/` |
| `shsw.conf` | `~/.config/shsw/shsw.conf` (an existing file is **never** overwritten; the new one goes to `shsw.conf.example`) |
| `systemd/shsw.service`, `systemd/shsw.timer` | `~/.config/systemd/user/` |
| `shsw.1` | `~/.local/share/man/man1/` (`man shsw`) |

Make sure `~/.local/bin` is on your `PATH`. To remove SHSW:

```bash
./uninstall.sh            # keeps your config and logs
./uninstall.sh --purge    # also deletes ~/.config/shsw and ~/.local/state/shsw
```

You can also run SHSW from the source tree without installing: `./shsw --config ./shsw.conf check`.

## Configuration

The config is INI-style. Lines starting with `#` or `;` are comments. Every section except `[global]` is one watched service, and the section name is what you pass to `shsw reset`.

```ini
[global]
interval = 30          # seconds between passes in `shsw run`
settle = 3             # wait after a restart before verifying it
stable_window = 600    # healthy this long after a restart -> count back to 0
max_backoff = 600      # cap for the exponential backoff
journal_lines = 20     # journal lines saved per failure

[web]
unit = beacon-web.service                  # required (".service" is implied)
tcp_port = 8080                          # optional: must be LISTENing
http_url = http://127.0.0.1:8080/health  # optional: must answer 2xx/3xx
http_timeout = 3                         # optional, default 5
max_restarts = 3                         # optional, default 3
backoff = 5                              # optional, default 5 -> 5s, 10s, 20s
```

| Key | Section | Default | Rules |
|---|---|---|---|
| `interval` | global | 30 | integer ≥ 1 |
| `settle` | global | 3 | integer ≥ 0 |
| `stable_window` | global | 600 | integer ≥ 0 |
| `max_backoff` | global | 600 | integer ≥ 1 |
| `journal_lines` | global | 20 | 1–10000 |
| `unit` | service | **required** | must exist for `systemctl --user` |
| `tcp_port` | service | none | 1–65535 |
| `http_url` | service | none | `http://` or `https://` URL |
| `http_timeout` | service | 5 | 1–300 |
| `max_restarts` | service | 3 | 0–1000 (0 = alert only, never restart) |
| `backoff` | service | 5 | 0–86400 seconds |

**Where SHSW looks for the config:** `--config PATH`, then `$SHSW_CONFIG`, then `~/.config/shsw/shsw.conf`, then `shsw.conf` next to the script.

**Validation** runs on every start and reports all problems at once:

```
$ shsw --config bad.conf validate
shsw: invalid configuration (3 error(s)):
  bad.conf:1: [web] missing required key 'unit'
  bad.conf:3: [api] tcp_port: '70000' is not a valid port (1-65535)
  bad.conf:6: [db] unit 'postgres-user.service' does not exist for this user (LoadState=not-found); ...
```

## Usage

```
shsw [options] <command> [command options]
```

### `check`: one pass

```bash
shsw check
```
This checks every service once, heals what it can, then exits 0 if everything is healthy or 1 otherwise. It is what the timer runs.

### `run`: loop

```bash
shsw run                 # interval from [global] (default 30 s)
shsw run --interval 10   # or -i 10
```
This runs a pass every N seconds until Ctrl-C or SIGTERM. While a `run` loop is active, other `check`/`run` invocations exit with 75 (locked), but `status` and `reset` still work.

### `status`: table

```bash
shsw status
```
This prints the unit, live active state, live health, `restarts/max`, the state (`OK`, `BACKOFF`, `FAILED`), and the last event with its reason. It exits 1 if any service is unhealthy or FAILED, which makes it handy in scripts.

### `reset <service|all>`

```bash
shsw reset beacon-web
shsw reset all
```
This sets the restart counter to 0 and clears `FAILED`/`BACKOFF`. Use it after you have fixed a service SHSW gave up on.

### `validate`

```bash
shsw --config ./shsw.conf validate
```

### Global options

| Option | Meaning | Example |
|---|---|---|
| `-c`, `--config PATH` | use this config file | `shsw -c ~/watch.conf status` |
| `-q`, `--quiet` | console shows only alerts and errors (the log still gets everything) | `shsw -q check` |
| `-i`, `--interval N` | loop interval for `run` | `shsw run -i 15` |
| `-h`, `--help` | help | `shsw --help` |
| `-V`, `--version` | version | `shsw --version` |

Options may come before or after the command.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | success, all services healthy |
| 1 | a service is unhealthy, in backoff, or FAILED |
| 64 | usage error (unknown command or option, bad argument) |
| 65 | invalid configuration |
| 66 | configuration file missing or unreadable |
| 69 | missing dependency, or the systemd user manager is unreachable |
| 75 | another SHSW instance holds the lock |
| 130 / 143 | stopped by SIGINT / SIGTERM |

### Files

| Path | Purpose |
|---|---|
| `~/.local/state/shsw/shsw.log` | log with journal excerpts (`tail -f` it) |
| `~/.local/state/shsw/services/<name>.state` | restart counter and state |
| `~/.local/state/shsw/shsw.lock`, `state.lock` | `flock` lock files |

Environment overrides: `SHSW_CONFIG`, `SHSW_STATE_DIR`, `SHSW_LIB`, `SHSW_NO_NOTIFY=1`, `SHSW_NO_SYSLOG=1`.

## Scheduling (timer or cron)

Pick **one** of these.

**systemd user timer** (recommended):
```bash
systemctl --user enable --now shsw.timer
systemctl --user list-timers shsw.timer
journalctl --user -u shsw.service      # output of each run
```
`shsw.service` treats exit codes 1 (a watched service is down) and 75 (locked) as success, so the watchdog unit itself never shows as failed.

**cron** (see `cron/shsw.cron`):
```cron
* * * * * XDG_RUNTIME_DIR=/run/user/1000 $HOME/.local/bin/shsw --quiet check >/dev/null 2>&1
```
Replace `1000` with your `id -u`.

**Long-running loop** instead of either: `shsw run`. You could also wrap it in your own user service.

To keep user services and the timer running while you are logged out, run `loginctl enable-linger $USER` once.

## Demo

For a step-by-step walkthrough to present live, with what to say at each step and troubleshooting, see **[DEMO.md](DEMO.md)**.

```bash
demo/demo.sh            # install demo units + run both scenarios (~45 s)
demo/demo.sh crash      # only scenario 1
demo/demo.sh broken     # only scenario 2
demo/demo.sh cleanup    # remove demo units and their state
```

- **Install:** the script copies `beacon_web.py` and two units into `~/.config/systemd/user/`. Both units use `Restart=no`, so systemd does not heal them and SHSW has to.
- **Beacon** is the web app being watched: a small Python server (standard library only) on `127.0.0.1:8080`. Open **http://127.0.0.1:8080** in a browser during the demo. Its live status panel checks the server every 2 seconds, turns red ("Service unreachable") when you kill it, and turns green again with "Recovered: PID A → B" when SHSW restarts it. `curl` gets a one-line plain-text reply instead, `/health` returns `ok` for SHSW's health check, and `/api/status` returns JSON.
- **Scenario 1 (crash):** `kill -9` the web server, `shsw check` restarts it and the new PID answers. It then crashes it again while `shsw run` is looping, and SHSW heals it automatically.
- **Scenario 2 (broken):** `demo-broken.service` always exits 1 ("cannot open /nonexistent/app.conf"). SHSW tries 3 times with 1 s and 2 s backoff, then marks it FAILED and raises an ALERT with a desktop popup. The log shows the journal lines explaining why it died. The scenario also shows that a second copy is refused by the lock (exit 75).

## Tests

```bash
tests/run_tests.sh
```
These are plain-Bash tests, so bats isn't needed. They run `shsw` against fake `systemctl`/`journalctl` in `tests/stubs/` and a temporary state directory, so your real services are never touched. Coverage:

- **Config validation:** a valid file, a missing `unit`, a port out of range or not numeric, a bad URL scheme, a nonexistent unit, an unknown key, several errors reported at once, a duplicate section, a key before any section, a missing file and an empty config.
- **Restart limit:** exactly `max_restarts` restarts even after 5 passes, state `FAILED`, and exactly one ALERT.
- **Behaviour:** recovery with the journal captured, backoff delaying a retry, `reset` clearing FAILED, `status` output, the lock returning 75, and `--help`, `--version` and usage errors.

Static analysis: `shellcheck -x shsw lib/*.sh demo/demo.sh install.sh uninstall.sh tests/run_tests.sh tests/stubs/*` reports no warnings.

## Project layout

```
shsw                  main script: CLI, locking, traps, commands
lib/log.sh            log file + syslog + journal capture + alerts
lib/config.sh         INI parser and validator
lib/health.sh         is-active, TCP (ss) and HTTP (curl) checks
lib/recover.sh        state files, restart, exponential backoff, give-up
shsw.conf             example/default configuration
shsw.1                man page
systemd/              shsw.service + shsw.timer
cron/shsw.cron        cron alternative
demo/                 beacon-web (python), demo-broken, configs, demo.sh
tests/                run_tests.sh + stubs/
install.sh uninstall.sh
DEMO.md               step-by-step demo / presentation guide
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| `cannot talk to the systemd user manager` (exit 69) | You are probably in cron, `su` or SSH without a session. Set `XDG_RUNTIME_DIR=/run/user/$(id -u)`, or log in properly. Run `loginctl enable-linger $USER` so the manager keeps running. |
| `unit 'x.service' does not exist for this user` | The unit must be a **user** unit (`~/.config/systemd/user/` or `/usr/lib/systemd/user/`). Run `systemctl --user daemon-reload` after adding it and check with `systemctl --user list-unit-files`. SHSW cannot manage system (root) services. |
| `another shsw instance is already running` (exit 75) | A `shsw run` loop or a timer run is active, which is expected. Find it with `pgrep -af shsw`. A stale lock file is harmless because `flock` locks vanish with the process. |
| A service is restarted although it looks fine | Check the health settings. `tcp_port` requires a LISTEN socket on that port, and `http_url` must answer 2xx/3xx within `http_timeout`. Run `curl -v <url>` and `ss -ltn` yourself. Slow starters need a bigger `settle`. |
| Status says `FAILED` and nothing happens | This is by design. Fix the service, then `shsw reset <name>`. |
| Journal excerpt says "no journal entries" | Your distro may not keep a user journal. Enable `Storage=persistent` in `journald.conf` or add your user to the `systemd-journal` group. |
| No desktop popup | `notify-send` needs a graphical session (`DBUS_SESSION_BUS_ADDRESS`). Under cron/SSH the ALERT goes to the log, syslog and stderr instead. |
| Restart count never goes down | It resets only after the service has stayed healthy for `stable_window` seconds after the last restart, or after `shsw reset`. |
| systemd restarts the service before SHSW does | The unit has `Restart=on-failure`/`always`. That is fine, since SHSW then just sees it healthy. Use `Restart=no` if you want SHSW to be the healer. |

Useful commands: `tail -f ~/.local/state/shsw/shsw.log`, `journalctl --user -t shsw -f`, `shsw status`.

## FAQ

**Why not just use `Restart=on-failure` in the unit?**
systemd's restart is great, but it doesn't run HTTP/TCP health checks (a hung process stays "active"), doesn't save the crash journal to one log, and doesn't send desktop alerts. SHSW adds those, and you can use it on units you don't want to edit.

**Does it need root?** No. Everything uses `systemctl --user`, and files live under `~/.local` and `~/.config`.

**Can it watch system services like nginx or sshd?** No. Restarting them needs root, which is out of scope by design.

**What does "exponential backoff" mean here?** With `backoff = 5`, attempt 1 happens immediately, attempt 2 at least 5 s later, attempt 3 at least 10 s after that, then 20 s and so on, capped at `max_backoff`. On a 1-minute timer the effective spacing is at least one timer interval.

**What happens when the limit is reached?** The state becomes `FAILED`, one ALERT is raised (desktop popup if possible, plus log, syslog `crit` and stderr), and SHSW stops restarting the service until `shsw reset`.

**Is it safe to run `check` from a timer while `run` is going?** Yes. The second instance exits 75 immediately thanks to `flock`, and `shsw.service` treats that as success.

**Where is the state kept, and can I edit it?** In `~/.local/state/shsw/services/<name>.state` as plain `key=value` text. It is parsed, never `source`d, so a corrupted file can't run code. `shsw reset` is the supported way to change it.

**Can I monitor a service with only an HTTP check?** Yes. The `is-active` check always applies, and `tcp_port` and `http_url` are each optional.

## License

MIT License

Copyright (c) 2026 JaxSphere

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Author

**JaxSphere**, CIT 244, <https://github.com/JaxSphere>
