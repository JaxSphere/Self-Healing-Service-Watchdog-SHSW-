#!/usr/bin/env bash
# =============================================================================
# tests/run_tests.sh - SHSW test suite in plain Bash (bats is not required).
#
# Every test runs shsw against fake `systemctl`/`journalctl` (tests/stubs) and
# a throw-away state directory, so the real systemd and ~/.local/state are
# never touched.  Usage:  tests/run_tests.sh   (exit 0 = all passed)
# =============================================================================
set -uo pipefail   # no -e: a failing assertion must not abort the suite

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SHSW=$TESTS_DIR/../shsw
PASS=0 FAIL=0
OUT="" RC=0

# --- tiny test framework ----------------------------------------------------

# setup - fresh sandbox for one test.
setup() {
    SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/shsw-test.XXXXXX")
    export FAKE_SYSTEMD=$SANDBOX/units
    export SHSW_STATE_DIR=$SANDBOX/state
    export SHSW_NO_SYSLOG=1 SHSW_NO_NOTIFY=1
    export PATH="$TESTS_DIR/stubs:$PATH"
    mkdir -p "$FAKE_SYSTEMD"
    CONF=$SANDBOX/shsw.conf
}
teardown() { rm -rf -- "$SANDBOX"; }

# unit NAME STATE [ON_RESTART] - create a fake unit.
unit() {
    echo "$2" >"$FAKE_SYSTEMD/$1"
    if [[ -n ${3:-} ]]; then echo "$3" >"$FAKE_SYSTEMD/$1.on_restart"; fi
}
restarts_of() { wc -l 2>/dev/null <"$FAKE_SYSTEMD/$1.restarts" | tr -d ' ' || echo 0; }

# sh ARGS... - run shsw, capture combined output and exit code.
sh_run() { OUT=$("$SHSW" --config "$CONF" "$@" 2>&1); RC=$?; }

if [[ -t 1 ]]; then G=$'\e[32m' R=$'\e[31m' N=$'\e[0m'; else G="" R="" N=""; fi
ok()   { PASS=$((PASS + 1)); printf '  %sPASS%s %s\n' "$G" "$N" "$CURRENT"; }
fail() { FAIL=$((FAIL + 1)); printf '  %sFAIL%s %s: %s\n' "$R" "$N" "$CURRENT" "$*"; printf '%s\n' "$OUT" | sed 's/^/        | /'; }

# expect_rc N - assert last exit code.   expect_out TEXT - assert output contains.
expect_rc()  { [[ $RC -eq $1 ]] || { fail "expected exit $1, got $RC"; return 1; }; }
expect_out() { [[ $OUT == *"$1"* ]] || { fail "output lacks '$1'"; return 1; }; }

# t NAME FUNCTION - run one test in its own sandbox.
t() {
    CURRENT=$1
    setup
    if "$2"; then ok; fi
    teardown
}

# =============================================================================
# Config validation
# =============================================================================
good_conf() {
    unit web.service active
    cat >"$CONF" <<'EOF'
[global]
interval = 10
[web]
unit = web
tcp_port = 8080
http_url = http://127.0.0.1:8080/health
EOF
}

test_valid_config() {
    good_conf
    sh_run validate
    expect_rc 0 && expect_out "is valid (1 service(s): web)"
}
test_missing_unit_key() {
    cat >"$CONF" <<'EOF'
[web]
tcp_port = 80
EOF
    sh_run validate
    expect_rc 65 && expect_out "shsw.conf:1: [web] missing required key 'unit'"
}
test_bad_port() {
    unit web.service active
    printf '[web]\nunit = web\ntcp_port = 70000\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "tcp_port: '70000' is not a valid port (1-65535)"
}
test_non_numeric_port() {
    unit web.service active
    printf '[web]\nunit = web\ntcp_port = http\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "tcp_port: 'http' is not a valid port"
}
test_bad_url() {
    unit web.service active
    printf '[web]\nunit = web\nhttp_url = ftp://example.com/\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "http_url: 'ftp://example.com/' is not a valid http:// or https:// URL"
}
test_unit_does_not_exist() {
    printf '[ghost]\nunit = ghost.service\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "unit 'ghost.service' does not exist"
}
test_unknown_key_and_multiple_errors() {
    unit web.service active
    printf '[web]\nunit = web\nmax_restart = 3\nbackoff = -1\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "2 error(s)" && expect_out "unknown key 'max_restart'" \
        && expect_out "backoff: '-1' must be an integer >= 0"
}
test_duplicate_section_and_orphan_key() {
    unit web.service active
    printf 'unit = x\n[web]\nunit = web\n[web]\nunit = web\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "appears before any [section]" && expect_out "duplicate section [web]"
}
test_missing_config_file() {
    CONF=$SANDBOX/nope.conf
    sh_run validate
    expect_rc 66 && expect_out "config file not found"
}
test_no_services() {
    printf '[global]\ninterval = 5\n' >"$CONF"
    sh_run validate
    expect_rc 65 && expect_out "no services defined"
}

# =============================================================================
# Recovery and restart limit
# =============================================================================
svc_conf() { # svc_conf MAX BACKOFF
    printf '[global]\nsettle = 0\n[app]\nunit = app.service\nmax_restarts = %s\nbackoff = %s\n' "$1" "$2" >"$CONF"
}

test_restart_recovers() {
    unit app.service failed active
    svc_conf 3 0
    sh_run check
    expect_rc 0 && expect_out "RECOVERED after attempt 1/3" || return 1
    [[ $(restarts_of app.service) == 1 ]] || { fail "expected 1 restart"; return 1; }
    grep -q 'fake-journal' "$SHSW_STATE_DIR/shsw.log" || { fail "journal not captured in log"; return 1; }
}

test_restart_limit_then_failed() {
    unit app.service failed failed     # restarting never helps
    svc_conf 3 0
    local _
    for _ in 1 2 3 4 5; do sh_run check; done
    # Exactly max_restarts restarts, no more, even after 5 passes.
    [[ $(restarts_of app.service) == 3 ]] || { fail "expected 3 restarts, got $(restarts_of app.service)"; return 1; }
    expect_rc 1 && expect_out "FAILED after 3 attempt(s); not retrying" || return 1
    grep -q 'status=FAILED' "$SHSW_STATE_DIR/services/app.state" || { fail "state not FAILED"; return 1; }
    grep -q '\[ALERT\] app FAILED' "$SHSW_STATE_DIR/shsw.log" || { fail "no ALERT in log"; return 1; }
    [[ $(grep -c '\[ALERT\]' "$SHSW_STATE_DIR/shsw.log") == 1 ]] || { fail "alert should fire once"; return 1; }
}

test_backoff_delays_retry() {
    unit app.service failed failed
    svc_conf 3 100                     # next retry only after 100s
    sh_run check
    sh_run check
    [[ $(restarts_of app.service) == 1 ]] || { fail "backoff ignored: $(restarts_of app.service) restarts"; return 1; }
    expect_rc 1 && expect_out "in backoff, next restart attempt in"
}

test_reset_clears_failed() {
    unit app.service failed failed
    svc_conf 1 0
    sh_run check
    grep -q 'status=FAILED' "$SHSW_STATE_DIR/services/app.state" || { fail "not FAILED"; return 1; }
    sh_run reset app
    expect_rc 0 || return 1
    if ! grep -q 'restarts=0' "$SHSW_STATE_DIR/services/app.state" \
        || ! grep -q 'status=OK' "$SHSW_STATE_DIR/services/app.state"; then
        fail "reset did not clear state"; return 1
    fi
    unit app.service failed active
    sh_run check
    expect_rc 0 && expect_out "RECOVERED"
}

test_status_table() {
    unit app.service failed failed
    svc_conf 1 0
    sh_run check
    sh_run status
    expect_rc 1 && expect_out "RESTARTS" && expect_out "1/1" && expect_out "FAILED"
}

# =============================================================================
# CLI and safety
# =============================================================================
test_lock_prevents_second_copy() {
    unit app.service active
    svc_conf 3 0
    mkdir -p "$SHSW_STATE_DIR"
    flock "$SHSW_STATE_DIR/shsw.lock" sleep 3 &
    sleep 0.3
    sh_run check
    wait
    expect_rc 75 && expect_out "another shsw instance is already running"
}
test_version_help_usage() {
    OUT=$("$SHSW" --version 2>&1); RC=$?
    expect_rc 0 && expect_out "shsw 1.0.0" || return 1
    OUT=$("$SHSW" --help 2>&1); RC=$?
    expect_rc 0 && expect_out "reset <svc|all>" || return 1
    OUT=$("$SHSW" frobnicate 2>&1); RC=$?
    expect_rc 64 && expect_out "unknown command" || return 1
    good_conf
    sh_run reset nosuch
    expect_rc 64 && expect_out "unknown service 'nosuch'"
}

# =============================================================================
echo "SHSW test suite"
for fn in $(declare -F | awk '{print $3}' | grep '^test_'); do
    t "${fn#test_}" "$fn"
done
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
