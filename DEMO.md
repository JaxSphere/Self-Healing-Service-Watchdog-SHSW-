# SHSW demo guide

How to run the SHSW demo yourself, either automatically or step by step for a live presentation.

The demo uses two user services:

- **beacon-web**: *Beacon*, a small Python web app on http://127.0.0.1:8080 with a live status page.
- **demo-broken**: a service that exits immediately every time it starts.

Both use `Restart=no`, so systemd never restarts them itself and SHSW has to.

## Before you start

```bash
cd ~/shsw
```

On a different computer, get the project first:

```bash
git clone https://github.com/JaxSphere/Self-Healing-Service-Watchdog-SHSW-.git ~/shsw
cd ~/shsw
```

Optional, but it looks good when presenting:

- **Second terminal:** `tail -f ~/.local/state/shsw/shsw.log`, so the log scrolls live.
- **Browser:** after step 1, open **http://127.0.0.1:8080** and keep it visible.

## Option 1: Automatic (about 45 seconds)

```bash
demo/demo.sh            # everything
demo/demo.sh cleanup    # tidy up afterwards
```

You can also run the parts separately: `demo/demo.sh install`, then `demo/demo.sh crash`, then `demo/demo.sh broken`.

## Option 2: By hand (best for presenting)

### Step 1: Install and start Beacon

```bash
demo/demo.sh install
curl http://127.0.0.1:8080/
```

`curl` prints `Beacon web is up - pid 12345, ...`. Open **http://127.0.0.1:8080** in the browser and point out the green **Operational** panel and the PID.

### Step 2: Show that everything is healthy

```bash
./shsw -c demo/demo.conf reset beacon-web
./shsw -c demo/demo.conf status
```

Look for `active   ok   0/3   OK`.

### Step 3: Crash it

```bash
kill -9 $(systemctl --user show -p MainPID --value beacon-web)
systemctl --user is-active beacon-web     # failed
curl http://127.0.0.1:8080/               # could not connect
```

Within 2 seconds the browser turns red and shows **Service unreachable**.

> **What to say:** the service has `Restart=no`, so systemd will not bring it back by itself.

### Step 4: Let SHSW heal it

```bash
./shsw -c demo/demo.conf check
./shsw -c demo/demo.conf status           # RESTARTS 1/3
```

The browser turns green and shows **"Recovered: the service was restarted (PID A → B)"**.

> **What to say:** SHSW detected the crash, saved the journal to its log, restarted the service, and checked that it works again.

### Step 5: Watch mode (optional)

Terminal 2:

```bash
cd ~/shsw && ./shsw -c demo/demo.conf run --interval 3
```

Terminal 1:

```bash
kill -9 $(systemctl --user show -p MainPID --value beacon-web)
```

Terminal 2 shows `UNHEALTHY` and then `RECOVERED` within about 3 seconds, and the browser goes red and then green on its own. Stop the loop with **Ctrl-C**.

### Step 6: A service that can never start

```bash
./shsw -c demo/broken.conf reset demo-broken
systemctl --user start demo-broken
./shsw -c demo/broken.conf run --interval 2
```

Wait about 10 seconds. You'll see 3 restart attempts with growing waits, then `[ALERT] demo-broken FAILED` and a desktop popup. Press **Ctrl-C**.

```bash
./shsw -c demo/broken.conf status         # 3/3  FAILED
./shsw -c demo/broken.conf check          # "not retrying"
```

> **What to say:** SHSW gives up after the limit instead of restarting forever, and alerts a person.

### Step 7: Show why it died

```bash
grep -A6 "journal lines for demo-broken" ~/.local/state/shsw/shsw.log | tail -7
```

Point at `FATAL: cannot open /nonexistent/app.conf`, which is the reason it died, captured automatically.

### Step 8: The lock

Terminal 2:

```bash
./shsw -c demo/broken.conf run
```

Terminal 1:

```bash
./shsw -c demo/broken.conf check; echo "exit code: $?"
```

You'll see `another shsw instance is already running`, `exit code: 75`. Press Ctrl-C in terminal 2.

### Step 9: Clean up

```bash
demo/demo.sh cleanup
```

## Other things worth showing

```bash
./shsw --help
man ./shsw.1
tests/run_tests.sh                       # 17 tests pass
shellcheck -x shsw lib/*.sh demo/demo.sh install.sh uninstall.sh tests/run_tests.sh tests/stubs/*
journalctl --user -t shsw -n 10          # the syslog copy of the log
curl http://127.0.0.1:8080/api/status    # Beacon's JSON status (while it's running)
```

The config validation gives clear errors:

```bash
printf '[bad]\nunit = nope\ntcp_port = 99999\n' > /tmp/bad.conf
./shsw -c /tmp/bad.conf validate
```

## If something goes wrong

| Problem | Fix |
|---|---|
| `port 8080 is already in use` | Run `demo/demo.sh cleanup`, then try again |
| `unit ... does not exist` | You skipped step 1, so run `demo/demo.sh install` |
| `another shsw instance is already running` | A `run` loop is still open; press Ctrl-C in it |
| Step 4 says FAILED instead of restarting | Earlier runs used up the restart limit; run `./shsw -c demo/demo.conf reset beacon-web` |
| Browser doesn't change colour | Make sure the tab is on `http://127.0.0.1:8080`; it checks every 2 seconds |
| No desktop popup | Normal over SSH; the ALERT still shows in the terminal and the log |
| `Permission denied` running a script | `chmod +x shsw demo/demo.sh tests/run_tests.sh` |
