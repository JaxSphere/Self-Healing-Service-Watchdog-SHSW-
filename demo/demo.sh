#!/usr/bin/env bash
# =============================================================================
# demo/demo.sh - end-to-end demonstration of SHSW (no root needed)
#
#   demo/demo.sh            install demo units, then run both scenarios
#   demo/demo.sh install    only install + start beacon-web.service
#   demo/demo.sh crash      scenario 1: kill -9 beacon-web, watch SHSW heal it
#   demo/demo.sh broken     scenario 2: a service that never starts -> FAILED
#   demo/demo.sh cleanup    stop and remove the demo units and their state
#
# It uses the shsw next to it in the source tree; set SHSW=/path/to/shsw to
# demo an installed copy instead.
# =============================================================================
set -euo pipefail

DEMO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=${DEMO_DIR%/*}
SHSW=${SHSW:-$ROOT/shsw}
UNIT_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
SHARE_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/shsw/demo
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/shsw
LOG=$STATE_DIR/shsw.log
URL=http://127.0.0.1:8080/
RUN_PID=""

# Stop a background `shsw run` if we are interrupted part-way.
cleanup_bg() { if [[ -n $RUN_PID ]]; then kill "$RUN_PID" 2>/dev/null || true; fi; }
trap cleanup_bg EXIT

# --- pretty output helpers --------------------------------------------------
if [[ -t 1 ]]; then B=$'\e[1m' C=$'\e[36m' Y=$'\e[33m' N=$'\e[0m'; else B="" C="" Y="" N=""; fi
banner() { printf '\n%s==================== %s ====================%s\n' "$B" "$*" "$N"; }
step()   { printf '\n%s>>> %s%s\n' "$C" "$*" "$N"; }
# run CMD... - echo a command, run it, show its exit code, never abort the demo.
run() {
    local rc=0
    printf '%s$ %s%s\n' "$Y" "$*" "$N"
    "$@" 2>&1 || rc=$?
    printf '%s(exit %d)%s\n' "$Y" "$rc" "$N"
}
web() { curl -sS --max-time 2 "$URL" 2>&1 || true; }

# --- install ----------------------------------------------------------------
do_install() {
    banner "INSTALL DEMO UNITS"
    local py
    py=$(command -v python3) || { echo "python3 is required for the demo" >&2; exit 69; }
    if ss -Hltn 'sport = :8080' | grep -q . && ! systemctl --user is-active -q beacon-web.service; then
        echo "port 8080 is already in use by something else; stop it first" >&2
        exit 75
    fi
    mkdir -p -- "$UNIT_DIR" "$SHARE_DIR"
    install -m 0755 "$DEMO_DIR/beacon_web.py" "$SHARE_DIR/beacon_web.py"
    sed -e "s|@PYTHON3@|$py|" -e "s|@DEMO_DIR@|$SHARE_DIR|" \
        "$DEMO_DIR/beacon-web.service" >"$UNIT_DIR/beacon-web.service"
    install -m 0644 "$DEMO_DIR/demo-broken.service" "$UNIT_DIR/demo-broken.service"
    echo "installed: $UNIT_DIR/beacon-web.service, $UNIT_DIR/demo-broken.service"
    systemctl --user daemon-reload
    systemctl --user restart beacon-web.service
    sleep 1
    run systemctl --user --no-pager status beacon-web.service --lines=3
    step "beacon-web answers on $URL"
    web
    printf '%sTip: open %s in a browser - its live status panel turns red when the\n     service dies and green again (with the new PID) when SHSW restarts it.%s\n' "$B" "$URL" "$N"
}

# --- scenario 1: crash and recover -----------------------------------------
do_crash() {
    local cfg=$DEMO_DIR/demo.conf pid
    banner "SCENARIO 1: kill -9 beacon-web, SHSW heals it"
    step "Start from a clean slate"
    run "$SHSW" --config "$cfg" reset beacon-web
    run "$SHSW" --config "$cfg" check
    run "$SHSW" --config "$cfg" status

    pid=$(systemctl --user show -p MainPID --value beacon-web.service)
    step "Simulate a crash: kill -9 $pid"
    kill -9 "$pid"
    sleep 1
    run systemctl --user is-active beacon-web.service
    step "The web server is gone:"
    web

    step "One SHSW pass detects the failure, saves the journal, restarts it"
    run "$SHSW" --config "$cfg" check
    step "The web server is back (note the new pid):"
    web
    run "$SHSW" --config "$cfg" status

    step "Now in 'run' mode (loop every 2s, in the background): crash it again"
    "$SHSW" --config "$cfg" run --interval 2 &
    RUN_PID=$!
    sleep 3
    pid=$(systemctl --user show -p MainPID --value beacon-web.service)
    printf '%s$ kill -9 %s%s\n' "$Y" "$pid" "$N"
    kill -9 "$pid"
    sleep 6
    step "Stop the run loop with SIGTERM"
    kill -TERM "$RUN_PID"
    wait "$RUN_PID" || true
    RUN_PID=""
    web
    run "$SHSW" --config "$cfg" status
}

# --- scenario 2: never starts -> give up + alert ---------------------------
do_broken() {
    local cfg=$DEMO_DIR/broken.conf
    banner "SCENARIO 2: a service that can never start"
    systemctl --user daemon-reload
    run "$SHSW" --config "$cfg" reset demo-broken
    systemctl --user start demo-broken.service || true
    sleep 1
    run systemctl --user is-active demo-broken.service

    step "Run the watchdog for 12s (timeout ends it, exit 124): 3 restart attempts, backoff 1s then 2s, then give up"
    run timeout 12 "$SHSW" --config "$cfg" run --interval 2
    run "$SHSW" --config "$cfg" status

    step "A FAILED service is no longer restarted:"
    run "$SHSW" --config "$cfg" check

    step "Lock demo: a second copy while one is running"
    "$SHSW" --config "$cfg" --quiet run --interval 30 &
    RUN_PID=$!
    sleep 1
    run "$SHSW" --config "$cfg" check
    kill -TERM "$RUN_PID"; wait "$RUN_PID" || true; RUN_PID=""

    step "The log explains why it died (journal excerpts + ALERT), from $LOG:"
    # Print the log from the last "demo-broken: state reset" line onward.
    awk '/demo-broken: state reset by user/ {buf=""} {buf = buf $0 "\n"} END {printf "%s", buf}' "$LOG"
    step "The ALERT also went to syslog at priority crit (journalctl --user -t shsw -p crit)"
    journalctl --user -t shsw -p crit -n 2 --no-pager -o short 2>/dev/null || true
}

# --- cleanup ----------------------------------------------------------------
do_cleanup() {
    banner "CLEANUP"
    systemctl --user disable --now beacon-web.service demo-broken.service 2>/dev/null || true
    systemctl --user stop beacon-web.service demo-broken.service 2>/dev/null || true
    rm -f -- "$UNIT_DIR/beacon-web.service" "$UNIT_DIR/demo-broken.service"
    rm -f -- "$STATE_DIR/services/beacon-web.state" "$STATE_DIR/services/demo-broken.state"
    rm -rf -- "$SHARE_DIR"
    systemctl --user daemon-reload
    systemctl --user reset-failed beacon-web.service demo-broken.service 2>/dev/null || true
    # Units from older versions of this demo, where Beacon was called demo-web.
    if [[ -e $UNIT_DIR/demo-web.service ]]; then
        systemctl --user disable --now demo-web.service 2>/dev/null || true
        rm -f -- "$UNIT_DIR/demo-web.service" "$STATE_DIR/services/demo-web.state"
        systemctl --user daemon-reload
    fi
    echo "demo units removed (log kept at $LOG)"
}

case ${1:-all} in
    install) do_install ;;
    crash)   do_crash ;;
    broken)  do_broken ;;
    cleanup) do_cleanup ;;
    all)     do_install; do_crash; do_broken
             printf '\nDone. Remove the demo units with: %s cleanup\n' "$0" ;;
    *) echo "usage: $0 [all|install|crash|broken|cleanup]" >&2; exit 64 ;;
esac
