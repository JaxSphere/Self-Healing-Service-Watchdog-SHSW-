# shellcheck shell=bash
# =============================================================================
# lib/log.sh - logging, syslog forwarding, journal capture and alerts for SHSW
#
# Every message goes to three places:
#   1. the log file   ($SHSW_STATE_DIR/shsw.log)      - always
#   2. syslog         (via `logger -t shsw`)          - unless SHSW_NO_SYSLOG=1
#   3. the console    (stderr)                        - unless --quiet
# ALERT lines are always echoed to stderr, even with --quiet, so an operator
# watching a terminal (or the journal of the shsw.service unit) cannot miss one.
#
# This file is meant to be *sourced* by the main `shsw` script, not executed.
# =============================================================================

# Path of the log file; filled in by log_init once the state dir is known.
SHSW_LOG_FILE=${SHSW_LOG_FILE:-}
# 1 = do not echo INFO/WARN/ERROR to the console (set by --quiet).
SHSW_QUIET=${SHSW_QUIET:-0}

# log_init - create the state directory and log file if they do not exist.
log_init() {
    mkdir -p -- "$SHSW_STATE_DIR"
    SHSW_LOG_FILE="$SHSW_STATE_DIR/shsw.log"
    # `: >>` creates the file without truncating it.
    : >>"$SHSW_LOG_FILE"
}

# _log_priority LEVEL - map our level names onto syslog priorities.
_log_priority() {
    case $1 in
        ALERT) printf 'crit' ;;
        ERROR) printf 'err' ;;
        WARN)  printf 'warning' ;;
        *)     printf 'info' ;;
    esac
}

# log_msg LEVEL MESSAGE... - the single entry point every other helper uses.
log_msg() {
    local level=$1
    shift
    local msg="$*" ts
    # Bash's builtin strftime avoids forking `date` for every line.
    printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1

    # 1) Log file. If the state dir is not ready yet (e.g. a config error
    #    before log_init ran) we silently skip the file and rely on stderr.
    if [[ -n $SHSW_LOG_FILE ]]; then
        printf '%s [%-5s] %s\n' "$ts" "$level" "$msg" >>"$SHSW_LOG_FILE"
    fi

    # 2) Syslog. `|| true` because a broken syslog must never kill the watchdog.
    if [[ ${SHSW_NO_SYSLOG:-0} != 1 ]] && command -v logger >/dev/null 2>&1; then
        logger -t shsw -p "user.$(_log_priority "$level")" -- "$level: $msg" 2>/dev/null || true
    fi

    # 3) Console.
    if [[ $level == ALERT || $SHSW_QUIET != 1 ]]; then
        printf '%s [%-5s] %s\n' "$ts" "$level" "$msg" >&2
    fi
}

# Convenience wrappers so call sites read naturally.
log_info()  { log_msg INFO "$@"; }
log_warn()  { log_msg WARN "$@"; }
log_error() { log_msg ERROR "$@"; }

# log_capture_journal UNIT [LINES] [SINCE] - append the last LINES (default 20)
# journal lines of UNIT to the log file, indented with "    | ", so the log
# shows *why* the service died. If SINCE (epoch seconds, e.g. our previous
# restart) is given, only newer lines are taken, so repeated failures don't
# repeat the same excerpt. Journal lines are deliberately NOT forwarded to syslog:
# they already live in the journal and re-logging them would duplicate them.
log_capture_journal() {
    local unit=$1 lines=${2:-20} since=${3:-0} out ts
    local -a opts=(--user -u "$unit" -n "$lines" --no-pager -o short-iso)
    if ((since > 0)); then opts+=(--since "@$since"); fi
    out=$(journalctl "${opts[@]}" 2>&1) || true
    [[ -n $out ]] || out="(no journal entries available for $unit)"
    printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1
    {
        printf '%s [%-5s] last %s journal lines for %s:\n' "$ts" INFO "$lines" "$unit"
        # Prefix each journal line so it is obviously an excerpt.
        while IFS= read -r line; do printf '    | %s\n' "$line"; done <<<"$out"
    } >>"$SHSW_LOG_FILE"
    [[ $SHSW_QUIET == 1 ]] || printf '%s [%-5s] journal excerpt for %s saved to %s\n' \
        "$ts" INFO "$unit" "$SHSW_LOG_FILE" >&2
}

# alert TITLE BODY - raise an alert. We always log an ALERT line (file, syslog
# and stderr); in addition we try a desktop notification with notify-send.
# If notify-send is missing or fails (no desktop session, e.g. over SSH or
# from cron) the ALERT line on stderr/log is the fallback.
alert() {
    local title=$1 body=$2
    log_msg ALERT "$title - $body"
    if [[ ${SHSW_NO_NOTIFY:-0} != 1 ]] && command -v notify-send >/dev/null 2>&1; then
        if notify-send -u critical -a shsw "SHSW: $title" "$body" 2>/dev/null; then
            log_info "desktop notification sent"
            return 0
        fi
        log_warn "notify-send failed (no desktop session?); ALERT logged instead"
    fi
    return 0
}
