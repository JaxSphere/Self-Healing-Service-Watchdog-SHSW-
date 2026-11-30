# shellcheck shell=bash
# =============================================================================
# lib/health.sh - decide whether a service is healthy
#
# A service is healthy when ALL of these hold:
#   1. `systemctl --user is-active UNIT` prints "active"
#   2. if tcp_port is set: something is listening on that port (checked with ss)
#   3. if http_url is set: curl gets a 2xx/3xx answer within http_timeout
#
# health_check sets the global HEALTH_REASON to a human-readable explanation
# when the service is NOT healthy (empty when healthy). Using a global instead
# of command substitution lets callers keep `set -e` semantics simple.
# =============================================================================

# shellcheck disable=SC2034  # read by lib/recover.sh and shsw status
HEALTH_REASON=""

# unit_active_state UNIT - print the ActiveState (active, failed, inactive...).
# `is-active` exits non-zero for anything but "active", so swallow the status.
unit_active_state() {
    systemctl --user is-active -- "$1" 2>/dev/null || true
}

# unit_death_info UNIT - summarise how the main process ended, e.g.
#   "result=signal, main process killed by SIGKILL"
#   "result=exit-code, main process exited with status 1"
unit_death_info() {
    local unit=$1 k v result="" code="" status=""
    while IFS='=' read -r k v; do
        case $k in
            Result) result=$v ;;
            ExecMainCode) code=$v ;;
            ExecMainStatus) status=$v ;;
        esac
    done < <(systemctl --user show -p Result -p ExecMainCode -p ExecMainStatus -- "$unit" 2>/dev/null || true)
    # ExecMainCode is the waitid() si_code: 1=exited 2=killed 3=dumped core.
    case $code in
        1) printf 'result=%s, main process exited with status %s' "${result:-?}" "${status:-?}" ;;
        2|3)
            local sig
            sig=$(kill -l "$status" 2>/dev/null || printf '%s' "$status")
            printf 'result=%s, main process %s by SIG%s' "${result:-?}" \
                "$([[ $code == 3 ]] && echo 'dumped core,' || echo 'killed')" "$sig" ;;
        *) printf 'result=%s' "${result:-unknown}" ;;
    esac
}

# health_tcp PORT - true if a local socket is LISTENing on PORT.
health_tcp() {
    local port=$1 out
    # -H no header, -l listening, -t TCP, -n numeric. Capture first, then test,
    # so a SIGPIPE can never trip pipefail.
    out=$(ss -Hltn "sport = :$port" 2>/dev/null || true)
    [[ -n $out ]]
}

# health_http URL TIMEOUT - true on HTTP 2xx/3xx. On failure prints the reason.
health_http() {
    local url=$1 timeout=$2 code err
    err=$(mktemp "${TMPDIR:-/tmp}/shsw.curl.XXXXXX")
    SHSW_TMPFILES+=("$err")   # removed by the EXIT trap even if we are killed
    code=$(curl -sS -o /dev/null -w '%{http_code}' \
                --connect-timeout "$timeout" --max-time "$timeout" -- "$url" 2>"$err") || {
        printf 'HTTP check %s failed: %s' "$url" "$(head -n1 "$err")"
        rm -f -- "$err"
        return 1
    }
    rm -f -- "$err"
    if [[ $code =~ ^[23][0-9][0-9]$ ]]; then
        return 0
    fi
    printf 'HTTP check %s returned status %s' "$url" "$code"
    return 1
}

# health_check SVC - run every configured check for SVC (see header).
# shellcheck disable=SC2034  # HEALTH_REASON is read by the callers
health_check() {
    local svc=$1 unit state reason
    unit=${CFG[$svc.unit]}
    HEALTH_REASON=""

    state=$(unit_active_state "$unit")
    if [[ $state != active ]]; then
        HEALTH_REASON="unit is ${state:-unknown} ($(unit_death_info "$unit"))"
        return 1
    fi

    if [[ -n ${CFG[$svc.tcp_port]:-} ]] && ! health_tcp "${CFG[$svc.tcp_port]}"; then
        HEALTH_REASON="unit is active but nothing listens on TCP port ${CFG[$svc.tcp_port]}"
        return 1
    fi

    if [[ -n ${CFG[$svc.http_url]:-} ]]; then
        if ! reason=$(health_http "${CFG[$svc.http_url]}" "${CFG[$svc.http_timeout]}"); then
            HEALTH_REASON="unit is active but $reason"
            return 1
        fi
    fi
    return 0
}
