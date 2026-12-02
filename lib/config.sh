# shellcheck shell=bash
# =============================================================================
# lib/config.sh - parse and validate the INI-style shsw.conf
#
# File format:
#
#   # comment                ; also a comment
#   [global]                 # optional section with tool-wide settings
#   interval = 30
#
#   [web]                    # every other section is one watched service
#   unit = beacon-web.service  # required
#   tcp_port = 8080          # optional health check: something listens here
#   http_url = http://127.0.0.1:8080/health   # optional HTTP health check
#   http_timeout = 5         # seconds for the HTTP check (default 5)
#   max_restarts = 3         # give up after this many attempts (default 3)
#   backoff = 5              # base backoff seconds, doubles each retry (default 5)
#
# After config_load succeeds:
#   SERVICES       ordered array of service (section) names
#   CFG[svc.key]   every value, with defaults already filled in
#   CFG[global.key]
# =============================================================================

declare -gA CFG=()        # "section.key" -> value
declare -gA CFG_LINE=()   # "section" or "section.key" -> line number (for errors)
declare -ga SERVICES=()   # service names in file order
declare -ga CFG_ERRORS=() # accumulated validation errors

# Keys accepted in each kind of section, and their defaults ("" = no default).
readonly CFG_GLOBAL_KEYS="interval settle stable_window max_backoff journal_lines"
readonly CFG_SERVICE_KEYS="unit tcp_port http_url http_timeout max_restarts backoff"
declare -gA CFG_DEFAULTS=(
    [global.interval]=30       # seconds between passes in `run` mode
    [global.settle]=3          # seconds to wait after a restart before re-checking
    [global.stable_window]=600 # healthy this long after a restart => count resets
    [global.max_backoff]=600   # cap for the exponential backoff, seconds
    [global.journal_lines]=20  # journal lines captured on each failure
    [svc.http_timeout]=5
    [svc.max_restarts]=3
    [svc.backoff]=5
)

# config_find [PATH] - print the config file to use. Precedence:
#   --config PATH > $SHSW_CONFIG > ~/.config/shsw/shsw.conf > <script dir>/shsw.conf
config_find() {
    local explicit=${1:-} candidate
    if [[ -n $explicit ]]; then printf '%s\n' "$explicit"; return 0; fi
    if [[ -n ${SHSW_CONFIG:-} ]]; then printf '%s\n' "$SHSW_CONFIG"; return 0; fi
    for candidate in "${XDG_CONFIG_HOME:-$HOME/.config}/shsw/shsw.conf" "$SHSW_HOME/shsw.conf"; do
        if [[ -f $candidate ]]; then printf '%s\n' "$candidate"; return 0; fi
    done
    # Nothing found: return the preferred location so the error names it.
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/shsw/shsw.conf"
}

# _cfg_err LINE MESSAGE - record one error (we report all errors at once
# rather than stopping at the first, which is friendlier when editing).
# Entries are stored as "<zero-padded line>|<message>" so they can be
# sorted by line number before printing.
_cfg_err() {
    local padded
    printf -v padded '%06d' "$1"
    CFG_ERRORS+=("$padded|${CFG_FILE}:${1}: ${2}")
}

# _trim VAR_NAME - strip leading/trailing whitespace in place.
_trim() {
    local -n _ref=$1
    _ref="${_ref#"${_ref%%[![:space:]]*}"}"
    _ref="${_ref%"${_ref##*[![:space:]]}"}"
}

# _is_uint VALUE - true if VALUE is a non-negative decimal integer.
_is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }

# config_parse FILE - pass 1: syntax only (sections, key = value, dup keys).
config_parse() {
    CFG_FILE=$1
    local line lineno=0 section="" key val
    while IFS= read -r line || [[ -n $line ]]; do
        lineno=$((lineno + 1))
        _trim line
        # Blank lines and full-line comments. (Inline "#" is NOT a comment,
        # because URLs may legitimately contain "#".)
        [[ -z $line || $line == \#* || $line == \;* ]] && continue

        # --- [section] header ---------------------------------------------
        if [[ $line =~ ^\[(.*)\]$ ]]; then
            section=${BASH_REMATCH[1]}
            _trim section
            if [[ ! $section =~ ^[A-Za-z0-9_.@-]+$ ]]; then
                _cfg_err "$lineno" "invalid section name '[$section]' (use letters, digits, _ . @ -)"
                section="__invalid__"
                continue
            fi
            if [[ -n ${CFG_LINE[$section]:-} ]]; then
                _cfg_err "$lineno" "duplicate section [$section] (first defined on line ${CFG_LINE[$section]})"
                section="__invalid__"
                continue
            fi
            CFG_LINE[$section]=$lineno
            [[ $section == global ]] || SERVICES+=("$section")
            continue
        fi

        # --- key = value -------------------------------------------------
        if [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key=${BASH_REMATCH[1]}
            val=${BASH_REMATCH[2]}
            # Allow optional surrounding quotes: key = "value"
            if [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
            if [[ -z $section ]]; then
                _cfg_err "$lineno" "'$key' appears before any [section] header"
                continue
            fi
            [[ $section == "__invalid__" ]] && continue
            local allowed=$CFG_SERVICE_KEYS
            [[ $section == global ]] && allowed=$CFG_GLOBAL_KEYS
            if [[ " $allowed " != *" $key "* ]]; then
                _cfg_err "$lineno" "[$section] unknown key '$key' (allowed: $allowed)"
                continue
            fi
            if [[ -n ${CFG_LINE[$section.$key]:-} ]]; then
                _cfg_err "$lineno" "[$section] duplicate key '$key'"
                continue
            fi
            CFG[$section.$key]=$val
            CFG_LINE[$section.$key]=$lineno
            continue
        fi

        _cfg_err "$lineno" "syntax error: expected '[section]' or 'key = value', got: $line"
    done <"$CFG_FILE"
}

# _check_uint SECTION KEY MIN [MAX] - validate an integer key if present.
_check_uint() {
    local sec=$1 key=$2 min=$3 max=${4:-} v
    [[ -n ${CFG[$sec.$key]+x} ]] || return 0
    v=${CFG[$sec.$key]}
    if ! _is_uint "$v" || ((10#$v < min)) || { [[ -n $max ]] && ((10#$v > max)); }; then
        _cfg_err "${CFG_LINE[$sec.$key]}" "[$sec] $key: '$v' must be an integer >= $min${max:+ and <= $max}"
        return 0
    fi
    CFG[$sec.$key]=$((10#$v))   # normalise "007" -> 7
}

# config_validate - pass 2: semantic checks and defaults.
config_validate() {
    local svc key unit load port url

    # Global settings.
    _check_uint global interval 1
    _check_uint global settle 0
    _check_uint global stable_window 0
    _check_uint global max_backoff 1
    _check_uint global journal_lines 1 10000
    for key in $CFG_GLOBAL_KEYS; do
        [[ -n ${CFG[global.$key]+x} ]] || CFG[global.$key]=${CFG_DEFAULTS[global.$key]}
    done

    if ((${#SERVICES[@]} == 0)); then
        _cfg_err 0 "no services defined (add at least one [name] section with 'unit = ...')"
    fi

    for svc in "${SERVICES[@]}"; do
        # Required key: unit.
        if [[ -z ${CFG[$svc.unit]:-} ]]; then
            _cfg_err "${CFG_LINE[$svc]}" "[$svc] missing required key 'unit'"
        else
            unit=${CFG[$svc.unit]}
            if [[ ! $unit =~ ^[A-Za-z0-9:_.@\\-]+$ ]]; then
                _cfg_err "${CFG_LINE[$svc.unit]}" "[$svc] unit: '$unit' is not a valid unit name"
            else
                # Bare names mean ".service", just like systemctl itself.
                [[ $unit == *.* ]] || unit="$unit.service"
                CFG[$svc.unit]=$unit
                # Ask systemd whether it knows the unit at all.
                load=$(systemctl --user show -p LoadState --value -- "$unit" 2>/dev/null || true)
                if [[ $load != loaded ]]; then
                    _cfg_err "${CFG_LINE[$svc.unit]}" "[$svc] unit '$unit' does not exist for this user (LoadState=${load:-unknown}); check 'systemctl --user list-unit-files'"
                fi
            fi
        fi

        # Optional TCP health check.
        if [[ -n ${CFG[$svc.tcp_port]+x} ]]; then
            port=${CFG[$svc.tcp_port]}
            if ! _is_uint "$port" || ((10#$port < 1 || 10#$port > 65535)); then
                _cfg_err "${CFG_LINE[$svc.tcp_port]}" "[$svc] tcp_port: '$port' is not a valid port (1-65535)"
            else
                CFG[$svc.tcp_port]=$((10#$port))
            fi
        fi

        # Optional HTTP health check: http(s)://host[:port][/path]
        if [[ -n ${CFG[$svc.http_url]+x} ]]; then
            url=${CFG[$svc.http_url]}
            if [[ ! $url =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^[:space:]]*)?$ && \
                  ! $url =~ ^https?://\[[0-9A-Fa-f:]+\](:[0-9]{1,5})?(/[^[:space:]]*)?$ ]]; then
                _cfg_err "${CFG_LINE[$svc.http_url]}" "[$svc] http_url: '$url' is not a valid http:// or https:// URL"
            fi
        fi

        _check_uint "$svc" http_timeout 1 300
        _check_uint "$svc" max_restarts 0 1000
        _check_uint "$svc" backoff 0 86400

        # Fill defaults for anything not given.
        for key in http_timeout max_restarts backoff; do
            [[ -n ${CFG[$svc.$key]+x} ]] || CFG[$svc.$key]=${CFG_DEFAULTS[svc.$key]}
        done
    done
}

# config_load FILE - parse + validate. On failure prints every error to stderr
# and returns 65 (EX_DATAERR); returns 66 (EX_NOINPUT) if FILE is unreadable.
config_load() {
    local file=$1
    if [[ ! -f $file || ! -r $file ]]; then
        printf 'shsw: config file not found or unreadable: %s\n' "$file" >&2
        printf 'shsw: create one (see shsw.conf.example) or pass --config PATH\n' >&2
        return 66
    fi
    CFG=() CFG_LINE=() SERVICES=() CFG_ERRORS=()
    config_parse "$file"
    config_validate
    if ((${#CFG_ERRORS[@]} > 0)); then
        printf 'shsw: invalid configuration (%d error(s)):\n' "${#CFG_ERRORS[@]}" >&2
        # Report in file order, dropping the sort key.
        printf '%s\n' "${CFG_ERRORS[@]}" | sort -t'|' -k1,1n -s | cut -d'|' -f2- | sed 's/^/  /' >&2
        return 65
    fi
    return 0
}

# config_has_service NAME - true if NAME is a configured service.
config_has_service() {
    local s
    for s in "${SERVICES[@]}"; do [[ $s == "$1" ]] && return 0; done
    return 1
}
