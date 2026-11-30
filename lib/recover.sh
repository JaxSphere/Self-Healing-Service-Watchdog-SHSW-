# shellcheck shell=bash
# =============================================================================
# lib/recover.sh - per-service state, restart logic and exponential backoff
#
# State lives in  $SHSW_STATE_DIR/services/<service>.state  as key=value lines:
#   restarts=2              restart attempts in the current failure episode
#   status=OK|BACKOFF|FAILED
#   last_restart=<epoch>    when we last ran `systemctl --user restart`
#   next_attempt=<epoch>    earliest time the next restart may happen
#   last_reason=<text>      why the service was last considered unhealthy
#   last_event=<epoch>      when the state last changed
#
# Life cycle of one service:
#
#        healthy ──────────────────────────────► OK (count reset after
#           ▲                                         stable_window seconds)
#           │ restart worked
#   unhealthy ──► restart attempt n (n <= max_restarts)
#           │ still unhealthy
#           ▼
#        BACKOFF: wait backoff * 2^(n-1) seconds, then try again
#           │ n == max_restarts and still unhealthy
#           ▼
#        FAILED: no more restarts, ALERT raised, needs `shsw reset <svc>`
#
# The backoff is *non-blocking*: we record next_attempt and move on to the
# next service instead of sleeping, so one sick service never delays checks
# of the others, and `shsw check` from a timer stays fast.
# =============================================================================

# Globals filled by state_load.
ST_RESTARTS=0 ST_STATUS=OK ST_LAST_RESTART=0 ST_NEXT_ATTEMPT=0 ST_LAST_REASON="" ST_LAST_EVENT=0

state_file() { printf '%s/services/%s.state' "$SHSW_STATE_DIR" "$1"; }

# state_load SVC - read the state file (missing file = fresh, healthy state).
# We parse it line by line instead of `source`-ing it, so a tampered state
# file can never execute code.
state_load() {
    local f k v
    f=$(state_file "$1")
    ST_RESTARTS=0 ST_STATUS=OK ST_LAST_RESTART=0 ST_NEXT_ATTEMPT=0 ST_LAST_REASON="" ST_LAST_EVENT=0
    [[ -f $f ]] || return 0
    while IFS='=' read -r k v; do
        case $k in
            restarts)     [[ $v =~ ^[0-9]+$ ]] && ST_RESTARTS=$v ;;
            status)       [[ $v =~ ^(OK|BACKOFF|FAILED)$ ]] && ST_STATUS=$v ;;
            last_restart) [[ $v =~ ^[0-9]+$ ]] && ST_LAST_RESTART=$v ;;
            next_attempt) [[ $v =~ ^[0-9]+$ ]] && ST_NEXT_ATTEMPT=$v ;;
            last_reason)  ST_LAST_REASON=$v ;;
            last_event)   [[ $v =~ ^[0-9]+$ ]] && ST_LAST_EVENT=$v ;;
        esac
    done <"$f"
    return 0
}

# state_save SVC - write atomically (temp file + rename) so a crash or a
# concurrent `shsw status` never sees a half-written file.
state_save() {
    local f tmp
    f=$(state_file "$1")
    mkdir -p -- "${f%/*}"
    tmp=$(mktemp "$f.XXXXXX")
    SHSW_TMPFILES+=("$tmp")
    printf -v ST_LAST_EVENT '%(%s)T' -1
    {
        printf 'restarts=%s\n' "$ST_RESTARTS"
        printf 'status=%s\n' "$ST_STATUS"
        printf 'last_restart=%s\n' "$ST_LAST_RESTART"
        printf 'next_attempt=%s\n' "$ST_NEXT_ATTEMPT"
        # Strip newlines so a multi-line reason cannot inject extra keys.
        printf 'last_reason=%s\n' "${ST_LAST_REASON//$'\n'/ }"
        printf 'last_event=%s\n' "$ST_LAST_EVENT"
    } >"$tmp"
    mv -f -- "$tmp" "$f"
}

# state_reset SVC - forget restart history; used by `shsw reset`.
state_reset() {
    ST_RESTARTS=0 ST_STATUS=OK ST_LAST_RESTART=0 ST_NEXT_ATTEMPT=0 ST_LAST_REASON=""
    state_save "$1"
}

# backoff_delay SVC N - seconds to wait after the N-th failed attempt:
#   backoff * 2^(N-1), capped at global max_backoff.
#   backoff=5 -> 5, 10, 20, 40 ...
backoff_delay() {
    local base=${CFG[$1.backoff]} n=$2 cap=${CFG[global.max_backoff]} d
    ((n < 1)) && n=1
    ((n > 30)) && n=30          # avoid integer overflow for silly values
    d=$((base * (1 << (n - 1))))
    ((d > cap)) && d=$cap
    printf '%s' "$d"
}

# _now - current epoch seconds without forking `date`.
_now() { printf '%(%s)T' -1; }

# give_up SVC - mark FAILED and alert. Only called once per failure episode,
# because FAILED services are skipped until `shsw reset`.
give_up() {
    local svc=$1 unit=${CFG[$1.unit]}
    ST_STATUS=FAILED
    state_save "$svc"
    alert "$svc FAILED" "$unit is still down after $ST_RESTARTS restart attempt(s) (max ${CFG[$svc.max_restarts]}); giving up. Last reason: $ST_LAST_REASON. Fix it, then run: shsw reset $svc"
}

# recover_service SVC - one check-and-heal step for SVC.
# Returns 0 if the service is healthy at the end, 1 otherwise.
recover_service() {
    local svc=$1 unit=${CFG[$1.unit]} max=${CFG[$1.max_restarts]} now delay
    local settle=${CFG[global.settle]} stable=${CFG[global.stable_window]}
    state_load "$svc"
    now=$(_now)

    # 1. Already given up: do nothing until an operator runs `shsw reset`.
    if [[ $ST_STATUS == FAILED ]]; then
        log_info "$svc: FAILED after $ST_RESTARTS attempt(s); not retrying (run 'shsw reset $svc')"
        return 1
    fi

    # 2. Healthy: possibly forget old restarts once it has been stable a while.
    if health_check "$svc"; then
        if [[ $ST_STATUS != OK ]]; then
            log_info "$svc: healthy again"
            ST_STATUS=OK
            state_save "$svc"
        fi
        if ((ST_RESTARTS > 0 && now - ST_LAST_RESTART >= stable)); then
            log_info "$svc: stable for ${stable}s, restart count $ST_RESTARTS -> 0"
            ST_RESTARTS=0
            state_save "$svc"
        fi
        log_info "$svc: OK ($unit)"
        return 0
    fi

    # 3. Unhealthy.
    ST_LAST_REASON=$HEALTH_REASON
    log_warn "$svc: UNHEALTHY - $HEALTH_REASON"

    # 3a. Limit reached (only reachable with max_restarts=0 or a state file
    #     carried over from an earlier run with a higher limit).
    if ((ST_RESTARTS >= max)); then
        give_up "$svc"
        return 1
    fi

    # 3b. Still inside the backoff window: wait for a later pass.
    if ((now < ST_NEXT_ATTEMPT)); then
        log_info "$svc: in backoff, next restart attempt in $((ST_NEXT_ATTEMPT - now))s"
        ST_STATUS=BACKOFF
        state_save "$svc"
        return 1
    fi

    # 3c. Restart. First save the journal so the log shows why it died.
    #     Only lines since our previous restart, to avoid repeating excerpts.
    log_capture_journal "$unit" "${CFG[global.journal_lines]}" "$ST_LAST_RESTART"
    ST_RESTARTS=$((ST_RESTARTS + 1))
    ST_LAST_RESTART=$now
    delay=$(backoff_delay "$svc" "$ST_RESTARTS")
    ST_NEXT_ATTEMPT=$((now + delay))
    log_info "$svc: restarting $unit (attempt $ST_RESTARTS/$max)"
    # reset-failed clears systemd's own start-rate limit, which would otherwise
    # refuse the restart of a unit that keeps crashing.
    systemctl --user reset-failed -- "$unit" 2>/dev/null || true
    local out
    if ! out=$(systemctl --user restart -- "$unit" 2>&1); then
        # Not fatal by itself: the health re-check below decides the outcome.
        log_warn "$svc: systemctl restart reported: ${out//$'\n'/ }"
    fi
    state_save "$svc"

    # 4. Give it a moment, then verify the restart actually worked.
    if ((settle > 0)); then sleep "$settle"; fi
    if health_check "$svc"; then
        ST_STATUS=OK
        state_save "$svc"
        log_info "$svc: RECOVERED after attempt $ST_RESTARTS/$max"
        return 0
    fi

    ST_LAST_REASON=$HEALTH_REASON
    if ((ST_RESTARTS >= max)); then
        log_error "$svc: restart attempt $ST_RESTARTS/$max did not help - $HEALTH_REASON"
        give_up "$svc"
        return 1
    fi
    ST_STATUS=BACKOFF
    state_save "$svc"
    log_warn "$svc: restart attempt $ST_RESTARTS/$max did not help - $HEALTH_REASON; next attempt in ${delay}s"
    return 1
}
