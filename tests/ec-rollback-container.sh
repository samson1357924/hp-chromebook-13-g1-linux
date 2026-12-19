#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# These tests change fixed paths and accounts inside a disposable CI container.
if [[ ${GITHUB_ACTIONS:-} != true || ! -f /.dockerenv || $EUID != 0 ]]; then
    echo "Requires a disposable GitHub Actions job container." >&2
    exit 1
fi
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

export LOG_FILE="${LOG_FILE:-/tmp/rollback-test.log}"

PASS=0
FAIL=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

assert_eq() {
    # $1=expected $2=actual $3=message
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_file_unchanged() {
    # $1=file $2=before-copy $3=message
    if cmp -s "$1" "$2"; then
        ok
    else
        fail "$3"
    fi
}
manifest_record_count() {
    # $1=sandbox; prints the number of records in the sandbox manifest
    python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$1/manifest/install-manifest.json"
}

# Sandbox helper: run a backup.sh snippet with sandboxed dirs and an
# extended ALLOWED_PREFIXES so targets under the sandbox stay in scope.
run_sandboxed() {
    # $1=sandbox, remaining args passed to bash -c "$1" _ "$REPO_ROOT" "$sandbox" ...
    local sandbox="$1"
    shift
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="/tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/" \
        CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES="$sandbox/root/usr/libexec/installed-tests/ $sandbox/root/usr/share/installed-tests/" \
        LOG_FILE="$sandbox/log.txt" \
        bash -c "$1" _ "$REPO_ROOT" "$sandbox" "${@:2}"
}

# Run a sandboxed snippet, capturing combined output to $2 and echoing its
# exit code. Lets failure-path tests assert rc!=0 without tripping the
# suite's set -e.
run_sandboxed_capture() {
    local sandbox="$1" outfile="$2" snippet="$3"
    local rc=0
    set +e
    run_sandboxed "$sandbox" "$snippet" "${@:4}" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

write_user_service_stubs() {
    # $1=sandbox — fake sudo (exec stub preserving PATH), systemctl
    # (--user state machine over $STUB_STATE_DIR flag files; bus-down
    # mode via $STUB_BUS_DOWN_FILE), and id (alice -> real uid if a
    # real alice exists, else fake 1000; bob -> real uid if present,
    # else fake 1001) stubs. Phase 4a stub gates (all inactive by
    # default, so existing cases are unaffected): STUB_FAIL_VERB
    # (comma list of verbs forced to exit ${STUB_VERB_EXIT_CODE:-3}
    # after logging),
    # STUB_SLEEP_VERB/STUB_SLEEP_SECS (sleep before acting on a verb),
    # STUB_ID_FAIL=1 (id -u exits 1), and per-user state subdirs
    # ($STUB_STATE_DIR/<user> selected via STUB_CURRENT_USER, which
    # the sudo stub exports from its -u argument, when that subdir
    # exists; otherwise the shared $STUB_STATE_DIR is used).
    local sandbox="$1"
    local real_id_path="/usr/bin/id"
    if command -v id > /dev/null 2>&1; then
        real_id_path="$(command -v id)"
    fi
    case "$real_id_path" in
        */stub/id) real_id_path="/usr/bin/id" ;;
    esac
    mkdir -p "$sandbox/stub" "$sandbox/state"
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${STUB_SUDO_LOG:-/dev/null}"
stub_current_user=""
while [ $# -gt 0 ]; do
    case "$1" in
        -n | -E | -H) shift ;;
        -u)
            stub_current_user="${2:-}"
            shift 2
            ;;
        --user)
            stub_current_user="${2:-}"
            shift 2
            ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "$1"; shift ;;
        *) break ;;
    esac
done
export STUB_CURRENT_USER="$stub_current_user"
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl XDG_RUNTIME_DIR=%s %s\n' "${XDG_RUNTIME_DIR:-}" "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
user_mode=0
verb=""
unit=""
for a in "$@"; do
    case "$a" in
        --user) user_mode=1 ;;
        --now | -*) ;;
        *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;;
    esac
done
effective_state_dir="${STUB_STATE_DIR:-/nonexistent}"
if [ -n "${STUB_CURRENT_USER:-}" ] && [ -d "${STUB_STATE_DIR:-}/$STUB_CURRENT_USER" ]; then
    effective_state_dir="$STUB_STATE_DIR/$STUB_CURRENT_USER"
fi
# Gate precedence: sleep/fail-verb run before bus-down/probe-budget; no combined-fault case relies on this ordering.
if [ -n "${STUB_SLEEP_VERB:-}" ] && [ "$verb" = "$STUB_SLEEP_VERB" ]; then
    sleep "${STUB_SLEEP_SECS:-0}"
fi
if [ -n "$verb" ] && [ -n "${STUB_FAIL_VERB:-}" ]; then
    case ",$STUB_FAIL_VERB," in
        *",$verb,"*)
            echo "stub systemctl: forced failure for verb $verb" >&2
            exit "${STUB_VERB_EXIT_CODE:-3}"
            ;;
    esac
fi
if [ "$user_mode" = "1" ]; then
    if { [ -n "${STUB_BUS_DOWN_FILE:-}" ] && [ -e "$STUB_BUS_DOWN_FILE" ]; } \
        || { [ -n "${STUB_CURRENT_USER:-}" ] && [ -n "${STUB_STATE_DIR:-}" ] && [ -e "${STUB_STATE_DIR}/${STUB_CURRENT_USER}/bus-down" ]; }; then
        echo "Failed to connect to user scope bus via local transport: No such file or directory" >&2
        exit 1
    fi
fi
if [ "$verb" = "show-environment" ] && [ -n "${STUB_PROBE_COUNT_FILE:-}" ]; then
    # Probe-budget mode (cat-race re-probe tests): the first
    # STUB_PROBE_OK_COUNT probes succeed, later ones fail, so a test
    # can fail ONLY a re-probe after a cat failure or after cat-ok
    # state queries.
    probe_count=0
    if [ -f "$STUB_PROBE_COUNT_FILE" ]; then
        probe_count="$(cat "$STUB_PROBE_COUNT_FILE")"
    fi
    probe_count=$((probe_count + 1))
    printf '%s' "$probe_count" > "$STUB_PROBE_COUNT_FILE"
    if [ "$probe_count" -gt "${STUB_PROBE_OK_COUNT:-0}" ]; then
        echo "Failed to connect to user scope bus via local transport: No such file or directory" >&2
        exit 1
    fi
fi
if [ "${STUB_ACTIONS_REQUIRE_UNIT_FILE:-0}" = "1" ]; then
    # Opt-in (inactive by default): state actions fail when the unit
    # file is absent, mirroring real systemctl on a vanished unit so
    # the wants-cleanup vanished-drop path can be exercised.
    case "$verb" in
        enable | disable | start | stop)
            if [ ! -e "${STUB_UNIT_FILE:-/nonexistent}" ]; then
                echo "Unit $unit could not be found." >&2
                exit 1
            fi
            ;;
    esac
fi
case "$verb" in
    cat)
        if [ "$user_mode" = "1" ]; then
            if [ -e "${STUB_UNIT_FILE:-/nonexistent}" ]; then
                exit 0
            fi
            echo "No files found for $unit." >&2
            exit 1
        fi
        exit 0
        ;;
    show)
        if [ -n "${STUB_LOAD_STATE:-}" ]; then
            echo "$STUB_LOAD_STATE"
        elif [ -e "${STUB_UNIT_FILE:-/nonexistent}" ]; then
            echo loaded
        else
            echo not-found
        fi
        ;;
    is-enabled)
        if [ "${STUB_IS_ENABLED_OUTPUT+x}" = "x" ]; then
            printf '%s\n' "${STUB_IS_ENABLED_OUTPUT}"
            exit "${STUB_IS_ENABLED_RC:-0}"
        fi
        if [ -f "$effective_state_dir/enabled" ]; then
            echo "enabled"
            exit 0
        fi
        echo "disabled"
        exit 1
        ;;
    is-active)
        if [ -f "$effective_state_dir/active" ]; then
            echo active
            exit 0
        fi
        echo inactive
        exit 3
        ;;
    enable)
        mkdir -p "$effective_state_dir"
        : > "$effective_state_dir/enabled"
        case " $* " in *" --now "*) : > "$effective_state_dir/active" ;; esac
        ;;
    disable) rm -f "$effective_state_dir/enabled" ;;
    start) mkdir -p "$effective_state_dir"; : > "$effective_state_dir/active" ;;
    stop) rm -f "$effective_state_dir/active" ;;
    daemon-reload)
        # Temporal-order probe (#115): snapshot the unit file as seen
        # at daemon-reload time, so the test can prove the reload ran
        # AFTER the file restore (ORIGINAL, not CUSTOM). The marker
        # deliberately avoids "--user daemon-reload" so existing
        # log-order / action greps in #106-#114 are unaffected.
        daemon_reload_snapshot="$(cat "${STUB_UNIT_FILE:-/nonexistent}" 2>/dev/null || true)"
        printf 'daemon-reload-saw:%s\n' "$daemon_reload_snapshot" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
        exit 0
        ;;
    restart) exit 0 ;;
    *) exit 0 ;;
esac
EOF
    cat > "$sandbox/stub/id" << 'EOF'
#!/usr/bin/env bash
# alice -> real uid when a real alice account exists (CI container),
# else the fake 1000; bob -> real uid when present, else fake 1001:
# the stub must agree with pwd/id in BOTH the capture shell and the
# rollback python, or the asserted XDG_RUNTIME_DIR=/run/user/<uid>
# diverges by environment. The placeholder below is replaced with
# the real id path resolved at stub-write time (command -v id), so
# the fallback does not depend on /usr/bin/id or /bin/id existing.
REAL_ID_PATH="__REAL_ID_PATH__"
if [ "${2:-}" = crosghost70zz ]; then
    case "${STUB_LOOKUP:-missing}" in
        timeout) exec sleep 8 ;;
        repaired) echo 1000; exit 0 ;;
    esac
fi
if [ "${STUB_ID_FAIL:-0}" = "1" ] && [ "${1:-}" = "-u" ]; then
    exit 1
fi
if [ "${1:-}" = "-u" ] && { [ "${2:-}" = "alice" ] || [ "${2:-}" = "bob" ]; }; then
    requested_user="${2:-}"
    if [ -x "$REAL_ID_PATH" ] && "$REAL_ID_PATH" -u "$requested_user" > /dev/null 2>&1; then
        exec "$REAL_ID_PATH" "$@"
    fi
    for real_id in /usr/bin/id /bin/id; do
        if [ -x "$real_id" ] && "$real_id" -u "$requested_user" > /dev/null 2>&1; then
            exec "$real_id" "$@"
        fi
    done
    if [ "$requested_user" = "bob" ]; then
        echo 1001
    else
        echo 1000
    fi
    exit 0
fi
if [ -x "$REAL_ID_PATH" ]; then
    exec "$REAL_ID_PATH" "$@"
fi
for real_id in /usr/bin/id /bin/id; do
    if [ -x "$real_id" ]; then
        exec "$real_id" "$@"
    fi
done
exit 1
EOF
    sed -i "s|__REAL_ID_PATH__|$real_id_path|g" "$sandbox/stub/id"
    cat > "$sandbox/stub/getent" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = passwd ]; then
    user="$2"
    uid="$(id -u "$user")" || exit 2
    case "$user" in root) home=/root ;; *) home="/home/$user" ;; esac
    printf '%s:x:%s:%s::%s:/bin/sh\n' "$user" "$uid" "$uid" "$home"
    exit 0
fi
exit 2
EOF
    chmod +x "$sandbox/stub/getent"
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl" "$sandbox/stub/id"
}

test_user_service_capture() {
    local sandbox="/tmp/rollback-test-usersvc-capture"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '

    # Expected uid from the same source the stub now uses: real alice
    # uid when present (CI), fake 1000 when absent (dev host).
    local alice_uid="1000"
    if id -u alice > /dev/null 2>&1; then
        alice_uid="$(id -u alice)"
    fi
    if grep -qE 'XDG_RUNTIME_DIR=/run/user/[0-9]+ --user show-environment' "$sandbox/systemctl.log"; then
        ok
    else
        fail "user capture probes the owner bus with an explicit numeric runtime dir"
    fi
    assert_contains "XDG_RUNTIME_DIR=/run/user/$alice_uid" "$(cat "$sandbox/systemctl.log")" "user capture probes the owner bus with an explicit runtime dir"
    assert_contains "--user show-environment" "$(cat "$sandbox/systemctl.log")" "user capture probes bus reachability via show-environment"
    assert_contains "--user cat demo-user.service" "$(cat "$sandbox/systemctl.log")" "user capture runs systemctl --user cat"
    assert_contains "--user is-enabled demo-user.service" "$(cat "$sandbox/systemctl.log")" "user capture runs systemctl --user is-enabled"
    assert_contains "--user is-active demo-user.service" "$(cat "$sandbox/systemctl.log")" "user capture runs systemctl --user is-active"
    assert_contains "-u alice env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$alice_uid systemctl --user" "$(cat "$sandbox/sudo.log")" "user capture goes through sudo -u <user> env"

    local svc
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"user": "alice"' "$svc" "user service record carries the user field"
    assert_contains '"was_enabled": true' "$svc" "user capture records was_enabled=true"
    assert_contains '"was_active": true' "$svc" "user capture records was_active=true"
    if printf '%s' "$svc" | grep -q "state_unknown"; then
        fail "reachable-bus capture must not record state_unknown"
    else
        ok
    fi

    # Reinstall after the installer enabled things must not overwrite
    # the first record (flags now cleared, capture would differ).
    rm -f "$sandbox/state/enabled" "$sandbox/state/active"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s), s[0]["was_enabled"], s[0]["was_active"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 True True" "$svc" "user capture: first record wins over reinstall"

    # Malformed user argument: refused before touching the manifest.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "9bad"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_service_user must refuse a malformed user (rc=$rc)"; fi
    assert_contains "Invalid user" "$(cat "$sandbox/out.txt")" "malformed user argument is reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "malformed user: manifest untouched"

    # Bus unavailable at capture: fail closed, no service record written.
    sandbox="/tmp/rollback-test-usersvc-unknown"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/bus-down"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "bus-unavailable capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "bus-unavailable capture reports fail-closed refusal"
    svc="$(python3 -c 'import json,os,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if os.path.exists(p) else []; print(len(s), "state_unknown" in str(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0 False" "$svc" "bus-unavailable capture leaves no service record"

    # Reachable bus, absent unit (fresh install): known-disabled, NOT
    # unknown, so rollback will disable the unit the installer enables.
    sandbox="/tmp/rollback-test-usersvc-absent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"was_enabled": false' "$svc" "absent unit on a reachable bus records was_enabled=false"
    assert_contains '"was_active": false' "$svc" "absent unit on a reachable bus records was_active=false"
    if printf '%s' "$svc" | grep -q "state_unknown"; then
        fail "absent unit on a reachable bus must not record state_unknown"
    else
        ok
    fi

    # Phase 1 (#70) cat race: probe ok, cat fails (unit file absent),
    # but is-enabled rc 0 on the cross-check -> the unit exists, so
    # the capture raced a transient bus/unit change and must fail
    # closed (no unknown record persisted).
    sandbox="/tmp/rollback-test-usersvc-catrace"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "cat-fail but is-enabled ok: capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "cat-fail but is-enabled ok: fail-closed refusal is reported"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "cat-fail but is-enabled ok: no service record written"
    assert_eq "2" "$(grep -c 'show-environment' "$sandbox/systemctl.log" || true)" "cat-fail path re-probes show-environment before trusting absent"

    # Phase 1 (#70): probe ok, cat fails, re-probe fails -> the bus
    # raced, so the capture is unknown and must fail closed (probe
    # budget: only the first show-environment succeeds).
    sandbox="/tmp/rollback-test-usersvc-reprobe"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=1
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "cat-fail plus re-probe-fail: capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "cat-fail plus re-probe-fail: fail-closed refusal is reported"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "cat-fail plus re-probe-fail: no service record written"
    assert_eq "2" "$(cat "$sandbox/probe-count")" "cat-fail path attempted the show-environment re-probe"

    # Phase 1 (#70) post-query re-probe: probe ok, cat fails,
    # re-probe ok (probe budget 2), is-enabled/is-active both rc 1
    # (would conclude known-absent), but the post-query
    # show-environment re-probe (3rd) fails -> unknown, not
    # known-false: the bus died between the cross-check and the
    # re-probe, so the both-nonzero result was not trustworthy and
    # capture must fail closed.
    sandbox="/tmp/rollback-test-usersvc-postprobe"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=2
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "cat-fail plus post-query re-probe-fail: capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "cat-fail plus post-query re-probe-fail: fail-closed refusal is reported"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "cat-fail plus post-query re-probe-fail: no service record written"
    assert_eq "3" "$(cat "$sandbox/probe-count")" "post-query re-probe attempted after both-nonzero cross-check"

    # Phase 1 (#70) LOW-1 post-query re-probe on the cat-ok path:
    # probe ok (budget 1), cat ok, is-enabled rc 0 but is-active
    # rc 1 (inactive default in the stub: no active flag file), so
    # either-nonzero fires the post-query show-environment
    # re-probe, which fails (2nd probe, over budget) -> unknown and
    # capture must fail closed (no record persisted).
    sandbox="/tmp/rollback-test-usersvc-catpostprobe"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=1
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "cat-ok plus post-query re-probe-fail on either-nonzero: capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "cat-ok plus post-query re-probe-fail on either-nonzero: fail-closed refusal is reported"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "cat-ok plus post-query re-probe-fail on either-nonzero: no service record written"
    assert_eq "2" "$(cat "$sandbox/probe-count")" "cat-ok either-nonzero queried the post-query show-environment re-probe"

    # Phase 1 (#70): invalid unit/component arguments are rejected
    # (rc 1) before any systemctl call, with the manifest untouched.
    sandbox="/tmp/rollback-test-usersvc-invalid"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    if [ -s "$sandbox/systemctl.log" ]; then
        ok
    else
        fail "invalid-arg setup: valid run must leave a non-empty systemctl.log (sanity for the no-systemctl-calls check below)"
    fi
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    : > "$sandbox/systemctl.log"
    local bad_unit bad_rc
    for bad_unit in "" "-demo.service" "bad/unit.service"; do
        bad_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
            export STUB_BUS_DOWN_FILE="$2/bus-down"
            source "$1/lib/backup.sh"
            manifest_add_service_user "$3" "demo" "alice"
        ' "$bad_unit")"
        if [ "$bad_rc" -ne 0 ]; then ok; else fail "invalid unit '$bad_unit' must be rejected (rc=$bad_rc)"; fi
        assert_contains "Invalid unit" "$(cat "$sandbox/out.txt")" "invalid unit '$bad_unit' is reported"
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "invalid unit '$bad_unit': manifest untouched"
    done
    bad_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "" "alice"
    ')"
    if [ "$bad_rc" -ne 0 ]; then ok; else fail "empty component must be rejected (rc=$bad_rc)"; fi
    assert_contains "Invalid component" "$(cat "$sandbox/out.txt")" "empty component is reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "empty component: manifest untouched"
    bad_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "-demo" "alice"
    ')"
    if [ "$bad_rc" -ne 0 ]; then ok; else fail "leading-dash component must be rejected (rc=$bad_rc)"; fi
    assert_contains "Invalid component" "$(cat "$sandbox/out.txt")" "leading-dash component is reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "leading-dash component: manifest untouched"
    if [ ! -s "$sandbox/systemctl.log" ]; then ok; else fail "invalid unit/component must be rejected before any systemctl call"; fi

    # Phase 1 (#70): a bus-down reinstall must not overwrite a known
    # first record. With fail-closed capture, the unknown bus-down
    # capture is refused before mutation and the known record stays.
    sandbox="/tmp/rollback-test-usersvc-dedup"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    : > "$sandbox/bus-down"
    local dedup_rc
    dedup_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$dedup_rc" -ne 0 ]; then ok; else fail "bus-down reinstall over known record must fail closed (rc=$dedup_rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "bus-down reinstall over known record reports fail-closed refusal"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s), s[0]["was_enabled"], s[0]["was_active"], "state_unknown" in s[0])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 True True False" "$svc" "bus-down reinstall keeps the known first record unchanged"
}

# ---------------------------------------------------------------------------
# 107. user service rollback (#47): a user record restores enable+start
#     (was_enabled/was_active) or disable+stop via the owner bus, and
#     file rollback proceeds alongside
# ---------------------------------------------------------------------------
run_user_service_rollback_case() {
    # $1=slug $2=was_enabled $3=was_active $4=initial(on/off) $5=want_enable $6=want_start
    local slug="$1" was_enabled="$2" was_active="$3" initial="$4" want_enable="$5" want_start="$6"
    local sandbox="/tmp/rollback-test-usersvc-$slug"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    local was_existing=false
    local backup_path=""
    # R4 removes created units before reload; restoring an enabled/active
    # desired state requires the unit to exist after restore. Use a
    # pre-existing unit+backup for cases that must end enabled/active.
    if [ "$want_enable" = "1" ] || [ "$want_start" = "1" ]; then
        was_existing=true
        backup_path="$sandbox/backups/manual/demo-user.service"
        printf 'ORIGINAL\n' > "$backup_path"
        printf 'CUSTOM\n' > "$target"
    else
        printf 'DEPLOYED\n' > "$target"
    fi
    write_user_service_stubs "$sandbox"
    if [ "$initial" = "on" ]; then
        : > "$sandbox/state/enabled"
        : > "$sandbox/state/active"
    fi
    local want_enabled_json="false" want_active_json="false"
    [ "$was_enabled" = "1" ] && want_enabled_json="true"
    [ "$was_active" = "1" ] && want_active_json="true"
    if [ "$was_existing" = "true" ]; then
        printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":%s,"was_active":%s,"user":"alice"}],"groups":[]}' \
            "$target" "$backup_path" "$want_enabled_json" "$want_active_json" > "$sandbox/manifest/install-manifest.json"
    else
        printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":%s,"was_active":%s,"user":"alice"}],"groups":[]}' \
            "$target" "$want_enabled_json" "$want_active_json" > "$sandbox/manifest/install-manifest.json"
    fi

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "user svc rollback ($slug): succeeds"
    if [ -e "$sandbox/state/enabled" ]; then
        assert_eq "1" "$want_enable" "user svc rollback ($slug): enabled flag matches was_enabled"
    else
        assert_eq "0" "$want_enable" "user svc rollback ($slug): enabled flag matches was_enabled"
    fi
    if [ -e "$sandbox/state/active" ]; then
        assert_eq "1" "$want_start" "user svc rollback ($slug): active flag matches was_active"
    else
        assert_eq "0" "$want_start" "user svc rollback ($slug): active flag matches was_active"
    fi
    if [ "$want_enable" = "1" ]; then
        assert_contains "--user enable demo-user.service" "$(cat "$sandbox/systemctl.log")" "user svc rollback ($slug): enables via --user"
    else
        assert_contains "--user disable demo-user.service" "$(cat "$sandbox/systemctl.log")" "user svc rollback ($slug): disables via --user"
    fi
    if [ "$want_start" = "1" ]; then
        assert_contains "--user start demo-user.service" "$(cat "$sandbox/systemctl.log")" "user svc rollback ($slug): starts via --user"
    else
        assert_contains "--user stop demo-user.service" "$(cat "$sandbox/systemctl.log")" "user svc rollback ($slug): stops via --user"
    fi
    assert_contains "XDG_RUNTIME_DIR=/run/user/" "$(cat "$sandbox/systemctl.log")" "user svc rollback ($slug): explicit runtime dir on the owner bus"
    assert_contains "--user show-environment" "$(cat "$sandbox/systemctl.log")" "user svc rollback ($slug): probes bus reachability via show-environment"
    if [ "$was_existing" = "true" ]; then
        assert_eq "ORIGINAL" "$(cat "$target")" "user svc rollback ($slug): existing unit file restored"
    else
        if [ ! -e "$target" ]; then ok; else fail "user svc rollback ($slug): created unit file removed"; fi
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "user svc rollback ($slug): service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "user svc rollback ($slug): file record dropped"
}

test_user_service_rollback() {
    # was enabled+active before install -> re-enabled+started
    run_user_service_rollback_case "restoreon" 1 1 off 1 1
    # was disabled+inactive before install -> disabled+stopped
    run_user_service_rollback_case "restoreoff" 0 0 on 0 0
}

# ---------------------------------------------------------------------------
# 108. state_unknown service record (#47): rollback skips systemctl
#     state actions entirely (service state untouched, record dropped)
#     while the tracked file is still restored
# ---------------------------------------------------------------------------
test_user_service_state_unknown_rollback() {
    local sandbox="/tmp/rollback-test-usersvc-skip"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    : > "$sandbox/systemctl.log"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice","state_unknown":true}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "state_unknown: rollback succeeds"
    assert_contains "SKIPPED UNKNOWN STATE" "$(cat "$sandbox/out.txt")" "state_unknown: skip is reported"
    assert_eq "ORIGINAL" "$(cat "$target")" "state_unknown: tracked file still restored"
    if [ -e "$sandbox/state/enabled" ] && [ -e "$sandbox/state/active" ]; then
        ok
    else
        fail "state_unknown: service state must be left untouched"
    fi
    if [ ! -s "$sandbox/systemctl.log" ]; then
        ok
    else
        fail "state_unknown: no systemctl state actions may run (pre-created log must stay empty)"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "state_unknown: service record dropped with the file outcome"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "state_unknown: file record dropped"
}

# ---------------------------------------------------------------------------
# 109. malformed user in a service record (#47): isolated per-record on
#     rollback (sibling file restored, bad record kept, rc=1) and a
#     warning from the dry-run validator (preview rc=0, no mutation)
# ---------------------------------------------------------------------------
test_user_service_malformed_user() {
    local sandbox="/tmp/rollback-test-usersvc-baduser"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "bad-user.service", "component": "demo", "was_enabled": True, "was_active": False, "user": 123})
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed service user must fail the rollback run (rc=$rc)"; fi
    assert_contains "user is not a valid username" "$(cat "$sandbox/out.txt")" "malformed service user is reported"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "malformed service user: good sibling file still restored"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "malformed service user: bad service record kept"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "malformed service user: good file record dropped"

    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run malformed service user: preview succeeds"
    assert_contains "Dry-run rollback preview: malformed service record" "$(cat "$sandbox/out.txt")" "dry-run malformed service user: preview warns (base per-record preview wording)"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run malformed service user: manifest untouched"
}

# ---------------------------------------------------------------------------
# 110. rollback with the owner bus down (#47 fix-up): the show-environment
#     probe fails, so the run fails, the user service record is KEPT
#     (service state untouched) and the dependent file record/unit file are
#     also KEPT (no premature removal before convergence); with the bus
#     back, a plain retry without recreating files succeeds, disables via
#     --user and drops the records. The stub emits the systemd 259
#     bus-error wording, which contains none of the old phrases — the
#     probe (rc only) must be what drives this, not error-text matching.
# ---------------------------------------------------------------------------
test_user_service_bus_down_rollback() {
    local sandbox="/tmp/rollback-test-usersvc-busdown"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    : > "$sandbox/bus-down"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"

    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "bus-down rollback must fail the run (rc=$rc)"; fi
    assert_contains "user bus unavailable" "$(cat "$sandbox/out.txt")" "bus-down rollback is reported"
    assert_contains "show-environment" "$(cat "$sandbox/out.txt")" "bus-down rollback failure comes from the probe"
    assert_contains "connect to user scope bus" "$(cat "$sandbox/out.txt")" "bus-down case uses systemd 259 wording (phrase-independence)"
    if [ -e "$target" ]; then ok; else fail "bus-down: unit file kept until service cleanup converges"; fi
    assert_eq "1" "$(manifest_record_count "$sandbox")" "bus-down: file record kept for retry"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "bus-down: user service record kept for retry"
    if [ -e "$sandbox/state/enabled" ] && [ -e "$sandbox/state/active" ]; then
        ok
    else
        fail "bus-down: service state untouched (no disable/stop ran)"
    fi
    if grep -qE -- "--user (enable|disable|start|stop) demo-user" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "bus-down: no systemctl state actions may run"
    else
        ok
    fi

    # Bus back up: a plain retry (no file recreation) applies the recorded
    # state and drops both records.
    rm -f "$sandbox/bus-down"
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "bus-up retry: rollback succeeds"
    assert_contains "--user show-environment" "$(cat "$sandbox/systemctl.log")" "bus-up retry: probe runs on the owner bus"
    assert_contains "--user disable demo-user.service" "$(cat "$sandbox/systemctl.log")" "bus-up retry: recorded disabled state applied via --user"
    if [ -e "$sandbox/state/enabled" ] || [ -e "$sandbox/state/active" ]; then
        fail "bus-up retry: service disabled+stopped"
    else
        ok
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "bus-up retry: service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "bus-up retry: file record dropped"
    if [ ! -e "$target" ]; then ok; else fail "bus-up retry: created unit file removed after convergence"; fi
}

# ---------------------------------------------------------------------------
# 111. system vs user service records coexist (#47 fix-up): the system
#     writer dedup ignores user-scoped records (and vice versa), so the
#     same unit+component can hold one record per scope; each writer
#     still dedups within its own scope (first record wins)
# ---------------------------------------------------------------------------
test_service_system_user_coexist() {
    local sandbox="/tmp/rollback-test-svc-coexist"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"

    # User record first, then system record for the same unit+component.
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo.service"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo.service" "demo" "alice"
        manifest_add_service "demo.service" "demo"
        manifest_add_service "demo.service" "demo"
    '
    local summary
    summary="$(python3 -c '
import json, sys
svcs = json.load(open(sys.argv[1])).get("services", [])
users = sorted(s.get("user", "<system>") for s in svcs)
print("%d:%s" % (len(svcs), ",".join(users)))
' "$sandbox/manifest/install-manifest.json")"
    assert_eq "2:<system>,alice" "$summary" "coexist: user-then-system records both present, system dedup within scope"

    # Reverse order in a fresh sandbox: system first must not suppress
    # the later user record either.
    sandbox="/tmp/rollback-test-svc-coexist-rev"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo.service"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
        manifest_add_service_user "demo.service" "demo" "alice"
    '
    summary="$(python3 -c '
import json, sys
svcs = json.load(open(sys.argv[1])).get("services", [])
users = sorted(s.get("user", "<system>") for s in svcs)
print("%d:%s" % (len(svcs), ",".join(users)))
' "$sandbox/manifest/install-manifest.json")"
    assert_eq "2:<system>,alice" "$summary" "coexist: system-then-user records both present"
}

# ---------------------------------------------------------------------------
# Phase 2 (#70) user-service additions (#112-#115 below): 54 checks total
# (8 ghost-user + 15 bool-validation + 14 wants-cleanup + 17
# daemon-reload/restart), in addition to the Phase 1 checks above.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# 112. ghost user service record (#70 Phase 2): UID resolution fails. Unrelated files still converge while the user
#     service baseline remains available across retries.
test_user_service_ghost_user() {
    local sandbox="/tmp/rollback-test-usersvc-ghost"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    write_user_service_stubs "$sandbox"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "ghost-user.service", "component": "demo", "was_enabled": False, "was_active": False, "user": "crosghost70zz"})
json.dump(d, open(mp, "w"), indent=2)
EOF

    local snippet='
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "ghost user: first rollback must fail (rc=$rc)"; fi
    assert_contains "cannot determine UID" "$(cat "$sandbox/out.txt")" "ghost user: UID failure is reported"
    assert_contains "retaining service record" "$(cat "$sandbox/out.txt")" "ghost user: retention is reported"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "ghost user: sibling file record still processed"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "ghost user: service record retained"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "ghost user: sibling file record dropped"

    rc="$(STUB_LOOKUP=timeout run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    assert_eq "1" "$rc" "ghost user: retry fails while lookup is unavailable"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "ghost user: service record survives retry"
    rc="$(STUB_LOOKUP=repaired run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    assert_eq "0" "$rc" "identity lookup recovery allows rollback"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["services"]))' "$sandbox/manifest/install-manifest.json")" "resolved service record consumed only on successful retry"
}

# ---------------------------------------------------------------------------
# 113. bool type validation in rollback (#70 Phase 2): state_unknown
#     string "false" is malformed (kept, rc!=0, no state action), not a
#     truthy skip; was_enabled string "false" is malformed (kept,
#     rc!=0, not enabled); missing was_active on a non-unknown record
#     is malformed (kept, rc!=0, no start). Siblings still proceed.
#     (15 checks: 6 + 5 + 4)
# ---------------------------------------------------------------------------
test_user_service_bool_validation() {
    local sandbox="/tmp/rollback-test-usersvc-boolunknown"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "bool-user.service", "component": "demo", "was_enabled": False, "was_active": False, "user": "alice", "state_unknown": "false"})
json.dump(d, open(mp, "w"), indent=2)
EOF

    local snippet='
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/bool-user.service"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "bool state_unknown string: rollback must fail (rc=$rc)"; fi
    assert_contains "state_unknown is not a bool" "$(cat "$sandbox/out.txt")" "bool state_unknown string is reported malformed"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "bool state_unknown: sibling file still restored"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "bool state_unknown string: record kept"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "bool state_unknown: sibling file record dropped"
    if grep -qE -- "--user (enable|disable|start|stop|daemon-reload|restart)" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "bool state_unknown string: no systemctl state action may run"
    else
        ok
    fi

    # was_enabled as string "false": malformed, kept, never enabled.
    sandbox="/tmp/rollback-test-usersvc-boolenabled"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/bool-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"bool-user.service","component":"demo","was_enabled":"false","was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "bool was_enabled string: rollback must fail (rc=$rc)"; fi
    assert_contains "was_enabled/was_active must be real booleans" "$(cat "$sandbox/out.txt")" "bool was_enabled string is reported malformed"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "bool was_enabled string: record kept"
    if grep -q -- "--user enable bool-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "bool was_enabled string \"false\" must not be truthy-enabled"
    else
        ok
    fi
    if [ ! -e "$sandbox/state/enabled" ]; then ok; else fail "bool was_enabled string: enabled flag must stay absent"; fi

    # Missing was_active on a non-unknown record: malformed, kept.
    sandbox="/tmp/rollback-test-usersvc-boolmissing"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/bool-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"bool-user.service","component":"demo","was_enabled":true,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "missing was_active (non-unknown): rollback must fail (rc=$rc)"; fi
    assert_contains "was_enabled/was_active must be real booleans" "$(cat "$sandbox/out.txt")" "missing was_active is reported malformed"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "missing was_active: record kept"
    if grep -q -- "--user start bool-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "missing was_active: no start action may run"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 114. wants-symlink cleanup (#70 Phase 2, hardened R1/R2): file records
#     alone NEVER trigger wants cleanup, and a bus-down first uninstall
#     (service kept for retry) also keeps the created unit file/record
#     until convergence. A plain bus-up retry (no file recreation)
#     succeeds, removes the target-verified installer wants symlink, and
#     drops records. When a service-only record has no unit file and state
#     actions cannot converge, rollback fails and keeps the record (no
#     silent vanished-drop success) while still attempting best-effort
#     wants cleanup. A regular file with the unit name under *.wants/ is
#     never touched.
# ---------------------------------------------------------------------------
test_user_service_wants_cleanup() {
    local sandbox="/tmp/rollback-test-usersvc-wantsbus"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants" \
        "$sandbox/home/alice/.config/systemd/user/custom.target.wants"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    local wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    local wants_regular="$sandbox/home/alice/.config/systemd/user/custom.target.wants/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    ln -s ../demo-user.service "$wants_link"
    printf 'REGULAR\n' > "$wants_regular"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    : > "$sandbox/bus-down"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"

    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "wants bus-down: first rollback must fail (rc=$rc)"; fi
    assert_contains "user bus unavailable" "$(cat "$sandbox/out.txt")" "wants bus-down: bus failure is reported"
    if [ -e "$target" ]; then ok; else fail "wants bus-down: created unit file kept until service cleanup converges"; fi
    assert_eq "1" "$(manifest_record_count "$sandbox")" "wants bus-down: file record kept for retry"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "wants bus-down: service record kept for retry"
    if [ -L "$wants_link" ]; then ok; else fail "wants bus-down: wants symlink left in place while service rollback is pending"; fi
    if [ -f "$wants_regular" ] && [ ! -L "$wants_regular" ]; then ok; else fail "wants bus-down: regular file under *.wants/ is never touched"; fi

    # Bus back up, plain retry WITHOUT recreating files: normal convergence
    # disables/stops, cleans the target-verified wants symlink, and drops
    # both records.
    rm -f "$sandbox/bus-down"
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "wants bus-up retry: rollback succeeds without recreating files"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "wants bus-up retry: service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "wants bus-up retry: file record dropped"
    if [ ! -e "$target" ]; then ok; else fail "wants bus-up retry: created unit file removed after convergence"; fi
    if [ ! -L "$wants_link" ]; then ok; else fail "wants bus-up retry: target-verified wants symlink cleaned on convergence"; fi
    if [ -f "$wants_regular" ] && [ ! -L "$wants_regular" ]; then ok; else fail "wants bus-up retry: regular file under *.wants/ is never touched"; fi

    # Service-only record, unit absent, actions fail: ambiguous (cannot
    # prove convergence). Rollback must fail and keep the record; wants
    # cleanup is attempted best-effort but must not mark success.
    sandbox="/tmp/rollback-test-usersvc-wantsvanish"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants" \
        "$sandbox/home/alice/.config/systemd/user/custom.target.wants"
    target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    wants_regular="$sandbox/home/alice/.config/systemd/user/custom.target.wants/demo-user.service"
    ln -s ../demo-user.service "$wants_link"
    printf 'REGULAR\n' > "$wants_regular"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "wants service-only ambiguous: rollback must fail (rc=$rc)"; fi
    assert_contains "keeping service record for retry" "$(cat "$sandbox/out.txt")" "wants service-only ambiguous: retryable failure is reported"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "wants service-only ambiguous: service record kept"
    if [ -L "$wants_link" ]; then ok; else fail "wants service-only ambiguous: preserve the symlink without verified teardown"; fi
    if [ -f "$wants_regular" ] && [ ! -L "$wants_regular" ]; then ok; else fail "wants service-only ambiguous: regular file under *.wants/ is never touched"; fi
}

# ---------------------------------------------------------------------------
# 115. user daemon-reload + restart after file restore (#70 Phase 2):
#     was_active=true -> daemon-reload after phase-A actions, then
#     restart; was_active=false -> daemon-reload, no restart;
#     state_unknown -> neither reload nor restart. The active case
#     also proves temporal order against the FILE phase: the stub's
#     daemon-reload snapshot must see the restored ORIGINAL content,
#     not the pre-rollback CUSTOM content. (17 checks: 7 + 5 + 5)
# ---------------------------------------------------------------------------
test_user_service_daemon_reload() {
    local sandbox="/tmp/rollback-test-usersvc-reloadactive"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"

    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "reload active: rollback succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "reload active: tracked file restored before reload phase"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload active: daemon-reload runs on the owner bus"
    assert_contains "--user start demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload active: start runs when was_active is true"
    assert_eq "daemon-reload-saw:ORIGINAL" "$(grep '^daemon-reload-saw:' "$sandbox/systemctl.log" | head -n 1 || true)" "reload active: daemon-reload sees restored file content (temporal order)"
    local disable_line daemon_line enable_line start_line
    disable_line="$(grep -n -- '--user disable demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    daemon_line="$(grep -n -- '--user daemon-reload' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    enable_line="$(grep -n -- '--user enable demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    start_line="$(grep -n -- '--user start demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    if [ -n "$disable_line" ] && [ -n "$daemon_line" ] && [ -n "$enable_line" ] && [ -n "$start_line" ] && [ "$disable_line" -lt "$daemon_line" ] && [ "$daemon_line" -lt "$enable_line" ] && [ "$enable_line" -lt "$start_line" ]; then
        ok
    else
        fail "reload active: log order must be phase-A disable, then daemon-reload, then enable, then start (disable=$disable_line daemon-reload=$daemon_line enable=$enable_line start=$start_line)"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload active: service record dropped"

    # was_active=false: daemon-reload still runs, restart must not.
    sandbox="/tmp/rollback-test-usersvc-reloadinactive"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "reload inactive: rollback succeeds"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload inactive: daemon-reload still runs"
    if grep -qE -- "--user (restart|start) demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload inactive: start/restart must not run when was_active is false"
    else
        ok
    fi
    assert_eq "ORIGINAL" "$(cat "$target")" "reload inactive: tracked file restored"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload inactive: service record dropped"

    # state_unknown: no daemon-reload and no restart by design.
    sandbox="/tmp/rollback-test-usersvc-reloadunknown"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":true,"user":"alice","state_unknown":true}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "reload unknown: rollback succeeds"
    if grep -qE -- "--user (daemon-reload|restart|start|enable|disable)" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload unknown: no service actions may run for state_unknown"
    else
        ok
    fi
    assert_eq "ORIGINAL" "$(cat "$target")" "reload unknown: tracked file still restored"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload unknown: service record dropped"
    if [ -e "$sandbox/state/enabled" ] && [ -e "$sandbox/state/active" ]; then
        ok
    else
        fail "reload unknown: service state untouched (no reload/restart action)"
    fi
}

# ---------------------------------------------------------------------------
# Phase 4a (#70) user-service additions (#116-#126 below): 132 checks total
# (24 mixed combos + 6 exact-uid rollback + 10 action-failure keep/drop
# + 12 bus-down rerun + 11 reload-failure retry + 12 capture uid-fail/
# corrupt/dry-run + 15 coexist rollback/two-user + 5 root record
# + 10 ghost wants/already-gone + 23 malformed variants + 4 timeout),
# in addition to the Phase 1/2 checks above. Phase 4a also adds 3
# asserts to #106 (is-active log line; was_active=false on the bus-down
# and absent capture records) and replaces #108's vacuous grep-else
# with a pre-created empty-log assert (net 0). The final-fixer
# additions below (#127-#128: 20 reload-verb-failure + 9 capture
# state-query timeout/signal) add 29 more, and the R1 wants-cleanup
# hardening below (#129-#133: 6 symlinked-wants-dir + 5 symlinked-
# ancestor + 8 foreign/relative + 5 non-unit file + 7 created-drop)
# + 4 (#125 name preview) + 1 (#124 retry cleanup) adds 36 more, so
# the isolated user-service section (#106-#133) total is
# 158 + 3 + 132 + 29 + 32 = 354.
# Standalone cases below use mktemp sandboxes under /tmp/rollback-test-*
# (matching the section allowed-prefix pattern) with cleanup; the
# helper-based #116 keeps the helper's fixed-sandbox convention.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# 116. mixed was_enabled/was_active combos (#70 Phase 4a, M1): the
#     rollback helper's on/off pairs cover (1,1) and (0,0); here
#     (1,0) must enable+stop (never disable/start) and (0,1) must
#     disable+start (never enable/stop). (24 checks: 10 + 2 per mix)
# ---------------------------------------------------------------------------
test_user_service_rollback_mixed() {
    run_user_service_rollback_case "mixedonoff" 1 0 on 1 0
    local sandbox="/tmp/rollback-test-usersvc-mixedonoff"
    # R4: teardown may disable before file restore; phase C must re-enable
    # against the restored definition. Final state is asserted by the helper.
    if grep -q -- "--user enable demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        ok
    else
        fail "mixed (1,0): enable must run to restore enabled state"
    fi
    if grep -q -- "--user start demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "mixed (1,0): start must not run when was_active is false"
    else
        ok
    fi
    rm -rf "$sandbox"

    run_user_service_rollback_case "mixedoffon" 0 1 off 0 1
    sandbox="/tmp/rollback-test-usersvc-mixedoffon"
    # R4: teardown may stop before file restore; phase C must restart when
    # was_active is true. Final state is asserted by the helper.
    if grep -q -- "--user start demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        ok
    else
        fail "mixed (0,1): start must run to restore active state"
    fi
    if grep -q -- "--user enable demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "mixed (0,1): enable must not run when was_enabled is false"
    else
        ok
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 117. exact UID/sudo target on rollback (#70 Phase 4a, M2): the
#     rollback actions (not just capture) must address the exact
#     owner: sudo.log carries the full "-u alice env -u ... XDG_..."
#     prefix and systemctl.log the exact XDG_RUNTIME_DIR line.
#     (6 checks)
# ---------------------------------------------------------------------------
test_user_service_exact_uid_rollback() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc58.XXXXXX)"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"

    local alice_uid="1000"
    if id -u alice > /dev/null 2>&1; then
        alice_uid="$(id -u alice)"
    fi
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "exact uid rollback: succeeds"
    assert_contains "-u alice env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$alice_uid systemctl --user" "$(cat "$sandbox/sudo.log")" "exact uid rollback: sudo target prefix carries the exact runtime dir"
    assert_contains "systemctl XDG_RUNTIME_DIR=/run/user/$alice_uid --user enable demo-user.service" "$(cat "$sandbox/systemctl.log")" "exact uid rollback: systemctl log carries the exact runtime dir"
    assert_eq "ORIGINAL" "$(cat "$target")" "exact uid rollback: existing unit file restored"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "exact uid rollback: service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "exact uid rollback: file record dropped"
    rm -rf "$sandbox"
}

test_user_service_probe_launch_failure() {
    local sandbox rc probe
    sandbox="$(mktemp -d /tmp/rollback-test-probe.XXXXXX)"
    mkdir -p "$sandbox/manifest" "$sandbox/backups"
    write_user_service_stubs "$sandbox"
    # Raise at subprocess launch, before the stub could return an exit code.
    # A needs_reload record probes once on entry and again before phase C.
    cat > "$sandbox/stub/sitecustomize.py" << 'PY_PROBE'
import os, subprocess
original_run = subprocess.run
probes = 0

def run(args, *rest, **kwargs):
    global probes
    if args[-2:] == ["--user", "show-environment"]:
        probes += 1
        if probes == int(os.environ["FAIL_PROBE"]):
            raise OSError("injected launch failure")
    return original_run(args, *rest, **kwargs)

subprocess.run = run
PY_PROBE
    for probe in 1 2; do
        : > "$sandbox/unrelated"
        cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$sandbox/unrelated","component":"demo","components":["demo"],"was_existing":false,"backup_path":""}],"services":[{"name":"probe.service","component":"demo","user":"alice","was_enabled":false,"was_active":false,"rollback_phase":"needs_reload"}]}
JSON
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" PYTHONPATH="$2/stub" FAIL_PROBE="$3"
            export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rollback_component demo
        ' "$probe")"
        assert_eq 1 "$rc" "probe $probe launch failure marks rollback incomplete"
        assert_contains "user bus unavailable" "$(cat "$sandbox/out.txt")" "probe $probe reports unavailable owner bus"
        assert_contains "could not launch show-environment: injected launch failure" "$(cat "$sandbox/out.txt")" "probe $probe reports launch error"
        assert_eq 1 "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["services"]))' "$sandbox/manifest/install-manifest.json")" "probe $probe retains service for retry"
        if [ ! -e "$sandbox/unrelated" ]; then ok; else fail "probe $probe blocked unrelated rollback"; fi
        if grep -q daemon-reload "$sandbox/systemctl.log" 2> /dev/null; then fail "probe $probe allowed reload"; else ok; fi
    done
    rm -rf "$sandbox"
}

test_user_service_bounded_home_lookup() {
    local sandbox rc fault
    sandbox="$(mktemp -d /tmp/rollback-test-home.XXXXXX)"
    mkdir -p "$sandbox/manifest" "$sandbox/backups"
    write_user_service_stubs "$sandbox"
    cat > "$sandbox/stub/sitecustomize.py" << 'PY_HOME'
import os, pwd, subprocess
def forbidden_lookup(user):
    raise AssertionError("unexpected unbounded account lookup")
pwd.getpwnam = forbidden_lookup
original = subprocess.run
def run(args, *rest, **kwargs):
    if args[:2] == ["getent", "passwd"]:
        if os.environ["HOME_FAULT"] == "missing":
            return subprocess.CompletedProcess(args, 2, "", "")
        if os.environ["HOME_FAULT"] == "timeout":
            raise subprocess.TimeoutExpired(args, 5)
        return subprocess.CompletedProcess(args, 0, "other:x:0:0::/root:/bin/sh\n", "")
    return original(args, *rest, **kwargs)
subprocess.run = run
PY_HOME
    mkdir -p "$sandbox/root/.config/systemd/user"
    : > "$sandbox/root/.config/systemd/user/home-check.service"
    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"records":[{"target":"$sandbox/root/.config/systemd/user/home-check.service","user":"root","component":"demo","was_existing":false,"backup_path":""}],"services":[{"name":"home-check.service","component":"demo","user":"root","was_enabled":false,"was_active":false}]}
JSON
    for fault in timeout mismatch; do
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" PYTHONPATH="$2/stub" STUB_SYSTEMCTL_LOG="$2/systemctl.log" HOME_FAULT="$3"
        source "$1/lib/backup.sh"
        rollback_component demo
    ' "$fault")"
        assert_eq 1 "$rc" "account resolver $fault fails rollback"
        assert_contains "cannot determine UID and home" "$(cat "$sandbox/out.txt")" "account resolver $fault is retryable"
        assert_contains "cannot verify home" "$(cat "$sandbox/out.txt")" "account resolver $fault defers file without another lookup"
        assert_eq 1 "$(manifest_record_count "$sandbox")" "account resolver $fault retains file record"
        assert_eq 1 "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["services"]))' "$sandbox/manifest/install-manifest.json")" "account resolver $fault preserves service"
        if [ ! -s "$sandbox/systemctl.log" ]; then ok; else fail "account resolver $fault contacted a user manager"; fi
    done
    # A legacy unknown-state service is consumed before file recovery.
    # The second attempt must still use a bounded file-only lookup.
    sed -i 's/"was_enabled":/"state_unknown":true,"was_enabled":/' "$sandbox/manifest/install-manifest.json"
    for fault in timeout timeout mismatch missing; do
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" PYTHONPATH="$2/stub" STUB_SYSTEMCTL_LOG="$2/systemctl.log" HOME_FAULT="$3"
            source "$1/lib/backup.sh"
            rollback_component demo
        ' "$fault")"
        assert_eq 1 "$rc" "$fault lookup leaves file rollback incomplete"
        assert_contains "cannot verify home" "$(cat "$sandbox/out.txt")" "$fault lookup avoids unbounded lookup"
        assert_eq 1 "$(manifest_record_count "$sandbox")" "$fault lookup retains dependent record"
        assert_eq 0 "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "$fault has no pending service"
        if [ -f "$sandbox/root/.config/systemd/user/home-check.service" ]; then ok; else fail "$fault removed the unit"; fi
    done
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" PYTHONPATH="$2/stub" HOME_FAULT=timeout
        source "$1/lib/backup.sh"
        DRY_RUN=1 rollback_component demo
    ')"
    assert_eq 0 "$rc" "timeout preview remains read-only"
    assert_contains "cannot verify home" "$(cat "$sandbox/out.txt")" "preview reports uncertain account"
    if cmp -s "$sandbox/before" "$sandbox/manifest/install-manifest.json"; then ok; else fail "preview changed manifest"; fi
    rm -rf "$sandbox"
}

test_user_service_bounded_uid_lookup() {
    # root is known to NSS, so any initial in-process lookup would bypass
    # both injected failures. No user manager may be contacted in either case.
    local sandbox rc fault
    sandbox="$(mktemp -d /tmp/rollback-test-uid.XXXXXX)"
    mkdir -p "$sandbox/manifest" "$sandbox/backups"
    write_user_service_stubs "$sandbox"
    printf '%s\n' '{"records":[],"services":[{"name":"uid-check.service","component":"demo","user":"root","was_enabled":false,"was_active":false}]}' > "$sandbox/manifest/install-manifest.json"
    for fault in timeout unavailable; do
        if [ "$fault" = timeout ]; then
            # Without a timeout this would succeed and consume the record.
            printf '%s\n' '#!/usr/bin/env python3' 'import time' 'time.sleep(8)' 'print(0)' > "$sandbox/stub/id"
        else
            # Hide the system id only inside the Python rollback process.
            # An invalid executable alone would allow a PATH fallback.
            printf '#!/bin/sh\nPATH=/nonexistent exec "%s" "$@"\n' "$(command -v python3)" > "$sandbox/stub/python3"
            chmod +x "$sandbox/stub/python3"
        fi
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rollback_component demo
        ')"
        assert_eq 1 "$rc" "UID resolver $fault fails rollback"
        assert_contains "cannot determine UID" "$(cat "$sandbox/out.txt")" "UID resolver $fault is retryable"
        assert_eq 1 "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["services"]))' "$sandbox/manifest/install-manifest.json")" "UID resolver $fault preserves the service"
        if [ ! -s "$sandbox/systemctl.log" ]; then ok; else fail "UID resolver $fault contacted a user manager"; fi
    done
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 118. action failure keep (#70 Phase 4a, M5; R2 convergence): (i) enable
#     fails on a present unit -> rc!=0, service record KEPT and the
#     dependent unit file/record KEPT for a plain retry; (ii) unit absent
#     and actions fail -> ambiguous (cannot prove convergence) so rc!=0,
#     service record KEPT (no silent vanished-drop success). Wants cleanup
#     is attempted best-effort but must not mark success.
# ---------------------------------------------------------------------------
test_user_service_action_failure() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc59a.XXXXXX)"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"

    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1 STUB_FAIL_VERB=disable
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "action-fail present unit: rollback must fail (rc=$rc)"; fi
    assert_contains "systemctl disable demo-user.service failed (rc=3)" "$(cat "$sandbox/out.txt")" "action-fail present unit: forced disable failure is reported"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "action-fail present unit: service record kept for retry"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "action-fail present unit: file record kept for retry"
    if [ -e "$target" ]; then ok; else fail "action-fail present unit: unit file kept for retry"; fi
    if [ -e "$sandbox/state/enabled" ]; then ok; else fail "action-fail present unit: failed disable must not clear the enabled flag"; fi

    # Plain retry without recreating files: action succeeds, state is
    # converged, and both records are dropped.
    local retry_snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$retry_snippet" "$target")"
    assert_eq "0" "$rc" "action-fail present unit retry: plain second uninstall succeeds without recreating files"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "action-fail present unit retry: service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "action-fail present unit retry: file record dropped"
    assert_eq "ORIGINAL" "$(cat "$target")" "action-fail present unit retry: existing unit file restored after convergence"
    rm -rf "$sandbox"

    # Unit absent: cat fails and actions fail -> ambiguous, not a safe
    # vanished-drop success. Keep the record for retry and report failure.
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc59b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    local wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    ln -s ../demo-user.service "$wants_link"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "action-fail absent unit: rollback must fail on ambiguous convergence (rc=$rc)"; fi
    assert_contains "keeping service record for manual reconciliation" "$(cat "$sandbox/out.txt")" "action-fail absent unit: retryable failure is reported"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "action-fail absent unit: service record kept for retry"
    if [ -L "$wants_link" ]; then ok; else fail "action-fail absent unit: preserve the symlink when the positive baseline cannot be restored"; fi
    assert_contains "--user cat demo-user.service" "$(cat "$sandbox/systemctl.log")" "action-fail absent unit: cat was attempted"
    if grep -qE -- '--user (enable|disable|stop|start) demo-user\.service' "$sandbox/systemctl.log"; then
        fail "action-fail absent unit: no state actions may run when unit is absent"
    else
        ok
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 119. bus-down rerun semantics (#70 Phase 4a, M4b/d): (i) a bus-down
#     capture fails closed (no unknown record written) and a reachable
#     rerun then captures the known state normally; (ii) a bus-down
#     rollback run twice fails both times, keeps exactly one service
#     record and its dependent file record/file for a plain retry.
# ---------------------------------------------------------------------------
test_user_service_bus_down_rerun() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc60a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    : > "$sandbox/bus-down"

    local snippet='
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "bus-down rerun capture: bus-down capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "bus-down rerun capture: bus-down refusal is reported"
    local svc
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "bus-down rerun capture: no service record written while bus is down"

    rm -f "$sandbox/bus-down"
    : > "$sandbox/systemctl.log"
    run_sandboxed "$sandbox" "$snippet"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s), s[0].get("user"), s[0]["was_enabled"], s[0]["was_active"], "state_unknown" in s[0])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 alice True True False" "$svc" "bus-down rerun capture: reachable rerun captures known state after a failed bus-down attempt"
    assert_contains "--user show-environment" "$(cat "$sandbox/systemctl.log")" "bus-down rerun capture: rerun probes the now-reachable bus"
    assert_contains "--user is-enabled demo-user.service" "$(cat "$sandbox/systemctl.log")" "bus-down rerun capture: reachable rerun queries is-enabled in the truncated log"
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc60b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    : > "$sandbox/bus-down"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"
    local rollback_snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$rollback_snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "double bus-down rollback: first run must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "double bus-down rollback: first run keeps exactly one service record"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "double bus-down rollback: first run keeps the file record for retry"
    if [ -e "$target" ]; then ok; else fail "double bus-down rollback: first run keeps the created unit file for retry"; fi

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$rollback_snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "double bus-down rollback: second run must fail again (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "double bus-down rollback: second run still keeps exactly one service record"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "double bus-down rollback: second run still keeps the file record"
    assert_contains "user bus unavailable" "$(cat "$sandbox/out.txt")" "double bus-down rollback: second run fails from the bus probe again"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 119b. existing unknown record blocks re-capture even when bus is
#       up/known: a pre-seeded state_unknown record must not be
#       overwritten by a later known capture.
# ---------------------------------------------------------------------------
test_user_service_existing_unknown_blocks_recapture() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc60c.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice","state_unknown":true}],"groups":[]}\n' \
        > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "existing unknown blocks recapture: must fail closed (rc=$rc)"; fi
    assert_contains "has unknown pre-install state; refusing to continue" "$(cat "$sandbox/out.txt")" "existing unknown blocks recapture: refusal is reported"
    local svc
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s), s[0].get("state_unknown"), s[0].get("was_enabled"), s[0].get("was_active"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 True False False" "$svc" "existing unknown blocks recapture: manifest keeps the single unknown record unchanged"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 120. reload-phase probe failure keep+retry (#70 Phase 2 deferred,
#     Phase 4a): for one user record the rollback flow probes
#     show-environment exactly twice before the reload phase acts
#     (phase-A probe + reload-phase probe; the stub budget counts
#     show-environment calls only), so a budget of 1 lets phase A and
#     the file restore succeed and fails only the reload probe:
#     rc!=0, service record KEPT, file record already dropped. The
#     bus-up retry then succeeds and logs daemon-reload+restart.
#     (11 checks)
# ---------------------------------------------------------------------------
test_user_service_reload_failure_retry() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc61.XXXXXX)"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"

    local snippet_fail='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_fail" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "reload probe failure: rollback must fail (rc=$rc)"; fi
    assert_contains "show-environment failed for demo-user.service in reload phase" "$(cat "$sandbox/out.txt")" "reload probe failure: failure is reported from the reload phase"
    assert_eq "2" "$(cat "$sandbox/probe-count")" "reload probe failure: exactly the phase-A and reload probes ran"
    local teardown_line second_probe_line
    teardown_line="$(grep -nE -- '--user (stop|disable) demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    second_probe_line="$(grep -n -- '--user show-environment' "$sandbox/systemctl.log" | sed -n '2p' | cut -d: -f1 || true)"
    if [ -n "$teardown_line" ] && [ -n "$second_probe_line" ] && [ "$teardown_line" -lt "$second_probe_line" ]; then
        ok
    else
        fail "reload probe failure: log order must be phase-A teardown before the second (reload-phase) show-environment probe (teardown=$teardown_line second-probe=$second_probe_line)"
    fi
    assert_eq "ORIGINAL" "$(cat "$target")" "reload probe failure: tracked file already restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "reload probe failure: file record already dropped"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload probe failure: service record kept for retry"

    local snippet_ok='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_ok" "$target")"
    assert_eq "0" "$rc" "reload probe failure retry: rollback succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload probe failure retry: service record dropped"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload probe failure retry: daemon-reload runs on the retry"
    assert_contains "--user start demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload probe failure retry: start runs on the retry"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 121. capture uid-fail + corrupt + dry-run (#70 Phase 4a, M6/m2/m3):
#     (i) STUB_ID_FAIL=1 makes the capture uid lookup fail: capture
#     fails closed (rc!=0) and writes no service record; (ii) a
#     corrupt manifest makes manifest_add_service_user fail rc!=0
#     with the manifest byte-identical; (iii) dry-run capture records
#     nothing; (iv) dry-run rollback of a valid user record runs no
#     systemctl actions and mutates nothing.
# ---------------------------------------------------------------------------
test_user_service_capture_failures() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc62a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_ID_FAIL=1
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "uid-fail capture: must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "uid-fail capture: fail-closed refusal is reported"
    local svc
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "uid-fail capture: no service record written"
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc62b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    printf 'NOT-JSON\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "corrupt capture: manifest_add_service_user must fail (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "corrupt capture: manifest byte-identical after the refused write"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "corrupt capture: corruption is reported"
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc62c.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    assert_eq "0" "$rc" "dry-run capture: preview succeeds"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run capture: manifest unchanged"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "dry-run capture: no service record written"
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc62d.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "dry-run rollback: preview succeeds"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run rollback: manifest unchanged"
    if [ ! -s "$sandbox/systemctl.log" ]; then ok; else fail "dry-run rollback: no systemctl user actions may run"; fi
    if [ -e "$target" ]; then ok; else fail "dry-run rollback: tracked unit file must be left in place"; fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 122. coexist rollback + two-user (#70 Phase 4a, m6): (i) system and
#     user records for the same unit/component both roll back on
#     their own buses (system form without --user, user form with
#     --user) with differing was_enabled; (ii) alice+bob records for
#     the same unit capture distinctly (per-user stub state subdirs,
#     stub id answering bob) and roll back with each user's exact
#     sudo -u target and runtime dir. (15 checks: 6 + 9)
# ---------------------------------------------------------------------------
test_user_service_coexist_rollback_two_user() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc63a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo.service"
    printf 'UNIT\n' > "$target"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo.service","component":"demo","was_enabled":false,"was_active":true},{"name":"demo.service","component":"demo","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        unset XDG_RUNTIME_DIR
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "coexist rollback: succeeds"
    assert_contains "systemctl XDG_RUNTIME_DIR= disable demo.service" "$(cat "$sandbox/systemctl.log")" "coexist rollback: system record disables via the system bus"
    assert_contains "systemctl XDG_RUNTIME_DIR= start demo.service" "$(cat "$sandbox/systemctl.log")" "coexist rollback: system record starts via the system bus"
    assert_contains "--user enable demo.service" "$(cat "$sandbox/systemctl.log")" "coexist rollback: user record enables via the user bus"
    assert_contains "--user stop demo.service" "$(cat "$sandbox/systemctl.log")" "coexist rollback: user record stops via the user bus"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "coexist rollback: both records dropped"
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc63b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state/alice" "$sandbox/state/bob" \
        "$sandbox/home/alice/.config/systemd/user" "$sandbox/home/bob/.config/systemd/user"
    target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'UNIT\n' > "$target"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/alice/enabled"
    : > "$sandbox/state/alice/active"
    : > "$sandbox/state/bob/enabled"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
        manifest_add_service_user "demo-user.service" "demo" "bob"
    ' "$target"
    local summary
    summary="$(python3 -c '
import json, sys
svcs = sorted(json.load(open(sys.argv[1])).get("services", []), key=lambda s: s.get("user", ""))
print("%d:%s" % (len(svcs), ",".join("%s:%s:%s" % (s.get("user"), s["was_enabled"], s["was_active"]) for s in svcs)))
' "$sandbox/manifest/install-manifest.json")"
    assert_eq "2:alice:True:True,bob:True:False" "$summary" "two-user capture: distinct alice/bob records with per-user state"

    local alice_uid="1000"
    if id -u alice > /dev/null 2>&1; then
        alice_uid="$(id -u alice)"
    fi
    local bob_uid="1001"
    if id -u bob > /dev/null 2>&1; then
        bob_uid="$(id -u bob)"
    fi
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ $2/home/bob/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "two-user rollback: succeeds"
    assert_contains "-u alice env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$alice_uid systemctl --user enable demo-user.service" "$(cat "$sandbox/sudo.log")" "two-user rollback: alice sudo target is exact"
    assert_contains "-u bob env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$bob_uid systemctl --user enable demo-user.service" "$(cat "$sandbox/sudo.log")" "two-user rollback: bob sudo target is exact"
    assert_contains "systemctl XDG_RUNTIME_DIR=/run/user/$alice_uid --user enable demo-user.service" "$(cat "$sandbox/systemctl.log")" "two-user rollback: alice systemctl runtime dir is exact"
    assert_contains "systemctl XDG_RUNTIME_DIR=/run/user/$bob_uid --user enable demo-user.service" "$(cat "$sandbox/systemctl.log")" "two-user rollback: bob systemctl runtime dir is exact"
    if [ -e "$sandbox/state/alice/enabled" ] && [ -e "$sandbox/state/alice/active" ]; then
        ok
    else
        fail "two-user rollback: alice state restored enabled+active in her state subdir"
    fi
    if [ -e "$sandbox/state/bob/enabled" ] && [ ! -e "$sandbox/state/bob/active" ]; then
        ok
    else
        fail "two-user rollback: bob state restored enabled+inactive in his state subdir"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "two-user rollback: both records dropped"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 123. root user record (#70 Phase 4a, m5-test): a hand-seeded
#     user:"root" record. The current prefix logic has no root
#     exception (svc_user is truthy), so rollback addresses root's
#     own user bus via sudo -u root with XDG_RUNTIME_DIR=/run/user/0
#     and the record is a reload candidate.
#     Characterizes the generic lib/backup.sh root user-scope contract, not the ec enable path (which refuses root). (5 checks)
# ---------------------------------------------------------------------------
test_user_service_root_record() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc64.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/root/.config/systemd/user"
    local target="$sandbox/home/root/.config/systemd/user/demo-user.service"
    printf 'UNIT\n' > "$target"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":false,"user":"root"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/root/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "root user record: rollback succeeds"
    assert_contains "-u root env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/0 systemctl --user" "$(cat "$sandbox/sudo.log")" "root user record: sudo target prefix uses uid 0"
    assert_contains "systemctl XDG_RUNTIME_DIR=/run/user/0 --user enable demo-user.service" "$(cat "$sandbox/systemctl.log")" "root user record: enable runs on the root user bus"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "root user record: reload candidate runs daemon-reload"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "root user record: record dropped"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 124. ghost wants + already-gone (#70 Phase 2 deferred, Phase 4a):
#     (i) keep the service record and its wants symlink at the
#     sandbox home candidate (allowed-prefix/<home>/<ghost>/ tree the
#     production cleanup computes); (ii) a created file
#     target deleted before rollback takes the already-gone branch
#     (distinct from #114's present-target removal branch): bus-down
#     first keeps the service record and drops only the file record
#     (R1: file records alone never clean up wants links, so the
#     symlink survives until a service-record drop removes it);
#     bus-up retry then succeeds. (11 checks: 4 + 7)
# ---------------------------------------------------------------------------
test_user_service_ghost_wants_already_gone() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc65a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/crosghost70zz/.config/systemd/user/default.target.wants"
    local wants_link="$sandbox/home/crosghost70zz/.config/systemd/user/default.target.wants/ghost-user.service"
    ln -s ../ghost-user.service "$wants_link"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"ghost-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"crosghost70zz"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/crosghost70zz/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/crosghost70zz/.config/systemd/user/ghost-user.service"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "ghost wants: rollback must fail (rc=$rc)"; fi
    assert_contains "cannot determine UID" "$(cat "$sandbox/out.txt")" "ghost wants: UID failure is reported"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "ghost wants: service record retained"
    if [ -L "$wants_link" ]; then ok; else fail "ghost wants: wants symlink must survive failed lookup"; fi
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc65b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    ln -s ../demo-user.service "$wants_link"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    : > "$sandbox/bus-down"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"
    rm -f "$target"
    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "already-gone bus-down: first rollback must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "already-gone bus-down: service record kept for retry"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "already-gone bus-down: file record kept while matching service record is pending retry"
    if [ -L "$wants_link" ]; then ok; else fail "already-gone bus-down: wants symlink left in place while service rollback is pending"; fi

    rm -f "$sandbox/bus-down"
    printf 'DEPLOYED\n' > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "already-gone bus-up retry: rollback succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "already-gone bus-up retry: service record dropped"
    if [ ! -L "$wants_link" ]; then ok; else fail "already-gone bus-up retry: wants symlink removed on successful retry"; fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 125. malformed variants + vacuous assert fix (#70 Phase 4a, m4/m10):
#     #108's vacuous grep-else is replaced above with a pre-created
#     empty-log assert (net 0 there); here the writer refuses
#     "Alice"/"bad user"/"" user arguments and rollback keeps
#     user:null and user:"" service records (rc!=0, siblings
#     proceed), extending the #109 pattern; plus (R1 rebase nit) the
#     dry-run preview mirrors the real name check: a missing-name
#     service of the previewed component warns, another component
#     missing-name service stays silent. (23 checks: 9 + 10 + 4)
# ---------------------------------------------------------------------------
test_user_service_malformed_variants() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc66a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    local bad_user bad_rc
    for bad_user in "Alice" "bad user" ""; do
        bad_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_service_user "demo-user.service" "demo" "$3"
        ' "$bad_user")"
        if [ "$bad_rc" -ne 0 ]; then ok; else fail "writer malformed user '$bad_user' must be refused (rc=$bad_rc)"; fi
        assert_contains "Invalid user" "$(cat "$sandbox/out.txt")" "writer malformed user '$bad_user' is reported"
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "writer malformed user '$bad_user': manifest untouched, no record"
    done
    rm -rf "$sandbox"

    local bad_kind
    for bad_kind in null empty; do
        sandbox="$(mktemp -d /tmp/rollback-test-usersvc66b.XXXXXX)"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "ORIGINAL" > "$sandbox/etc/demo.conf"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        '
        echo "CUSTOM" > "$sandbox/etc/demo.conf"
        sudo python3 - "$sandbox/manifest/install-manifest.json" "$bad_kind" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
bad_user = None if sys.argv[2] == "null" else ""
d.setdefault("services", []).append({"name": "bad-user.service", "component": "demo", "was_enabled": True, "was_active": False, "user": bad_user})
json.dump(d, open(mp, "w"), indent=2)
EOF
        local rc
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "rollback malformed user ($bad_kind): rollback must fail (rc=$rc)"; fi
        assert_contains "user is not a valid username" "$(cat "$sandbox/out.txt")" "rollback malformed user ($bad_kind) is reported"
        assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "rollback malformed user ($bad_kind): good sibling file still restored"
        assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "rollback malformed user ($bad_kind): bad service record kept"
        assert_eq "0" "$(manifest_record_count "$sandbox")" "rollback malformed user ($bad_kind): good file record dropped"
        rm -rf "$sandbox"
    done

    # Dry-run preview name check (R1): a service with no name field
    # for the previewed component warns (mirroring the real rollback,
    # which checks name before user), while a missing-name service
    # of another component stays silent (untouched by this rollback).
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc66c.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[],"services":[{"component":"demo","was_enabled":true,"was_active":false,"user":"alice"},{"component":"other","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "preview missing-name: dry-run preview succeeds"
    assert_contains "name is not a non-empty string" "$(cat "$sandbox/out.txt")" "preview missing-name: in-scope missing name warns"
    assert_contains "not attributed to demo" "$(cat "$sandbox/out.txt")" "preview missing-name: other-component warning distinguishes its scope"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "preview missing-name: manifest unchanged by the preview"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 126. timeout execution (#70 Phase 1 LOW-3, Phase 4a): a capture probe
#     that sleeps past the 5s capture timeout classifies as
#     bus-unavailable: capture fails closed (rc!=0) with no service
#     record, well inside a tolerant 20s bound.
# ---------------------------------------------------------------------------
test_user_service_capture_timeout() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc67.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    local start_secs
    start_secs="$(date +%s)"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_SLEEP_VERB=show-environment STUB_SLEEP_SECS=6
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    local end_secs elapsed_secs
    end_secs="$(date +%s)"
    elapsed_secs=$((end_secs - start_secs))
    if [ "$rc" -ne 0 ]; then ok; else fail "capture timeout: capture must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "capture timeout: fail-closed refusal is reported"
    local svc
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "capture timeout: no service record written"
    assert_contains "--user show-environment" "$(cat "$sandbox/systemctl.log")" "capture timeout: the sleeping probe was attempted (and logged)"
    if [ "$elapsed_secs" -lt 20 ]; then
        ok
    else
        fail "capture timeout: capture took too long (elapsed=${elapsed_secs}s, bound 20s)"
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 127. reload-phase verb failures (#70 final fixer): #120 covers the
#     reload-phase show-environment probe failure; here the probe
#     succeeds but daemon-reload (a) or restart (b) fails via
#     STUB_FAIL_VERB (the stub's verb extraction takes the first
#     non-option arg, so "daemon-reload"/"restart" match their
#     gates). Each counts ONE service failure and removes the
#     record from restored_services (kept for retry) while the
#     file record is already restored/dropped; a verb-cleared
#     retry then succeeds. (20 checks: 10 + 10)
# ---------------------------------------------------------------------------
test_user_service_reload_verb_failures() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc68a.XXXXXX)"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"

    local snippet_fail='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_FAIL_VERB=daemon-reload
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_fail" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "reload daemon-reload failure: rollback must fail (rc=$rc)"; fi
    assert_contains "[FAILED] systemctl --user daemon-reload" "$(cat "$sandbox/out.txt")" "reload daemon-reload failure: failure is reported from the reload phase"
    assert_eq "ORIGINAL" "$(cat "$target")" "reload daemon-reload failure: tracked file already restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "reload daemon-reload failure: file record already dropped"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload daemon-reload failure: service record kept for retry"
    if grep -qE -- "--user (start|restart) demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload daemon-reload failure: start/restart must not be attempted after a failed daemon-reload"
    else
        ok
    fi

    local snippet_ok='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_ok" "$target")"
    assert_eq "0" "$rc" "reload daemon-reload failure retry: rollback succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload daemon-reload failure retry: service record dropped"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload daemon-reload failure retry: daemon-reload runs on the retry"
    assert_contains "--user start demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload daemon-reload failure retry: start runs on the retry"
    rm -rf "$sandbox"

    # (b) restart fails: daemon-reload runs (and succeeds) before the
    # failed restart attempt, and the record is likewise kept.
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc68b.XXXXXX)"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'CUSTOM\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":true,"backup_path":"%s"}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" "$sandbox/backups/manual/demo-user.service" > "$sandbox/manifest/install-manifest.json"
    snippet_fail='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_FAIL_VERB=start
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_fail" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "reload restart failure: rollback must fail (rc=$rc)"; fi
    assert_contains "[FAILED] systemctl --user start" "$(cat "$sandbox/out.txt")" "reload restart failure: failure is reported from the reload phase"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload restart failure: service record kept for retry"
    assert_eq "ORIGINAL" "$(cat "$target")" "reload restart failure: tracked file already restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "reload restart failure: file record already dropped"
    local daemon_line start_line
    daemon_line="$(grep -n -- '--user daemon-reload' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    start_line="$(grep -n -- '--user start demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    if [ -n "$daemon_line" ] && [ -n "$start_line" ] && [ "$daemon_line" -lt "$start_line" ]; then
        ok
    else
        fail "reload restart failure: log order must be daemon-reload before the failed start attempt (daemon-reload=$daemon_line start=$start_line)"
    fi

    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_ok" "$target")"
    assert_eq "0" "$rc" "reload restart failure retry: rollback succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload restart failure retry: service record dropped"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload restart failure retry: daemon-reload runs on the retry"
    assert_contains "--user start demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload restart failure retry: start runs on the retry"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 133. reload failure retry after created-unit file was already removed
#     (R2 finding 3): phase A converges and schedules daemon-reload, the
#     created unit file is removed, then daemon-reload fails. A plain
#     second uninstall (no file recreation) must retry daemon-reload (not
#     re-run state actions against a missing unit) and drop the record on
#     success.
# ---------------------------------------------------------------------------
test_user_service_reload_failure_retry_created_unit() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc-reload-created.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"

    local snippet_fail='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_FAIL_VERB=daemon-reload
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_fail" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "reload-fail created: first rollback must fail (rc=$rc)"; fi
    assert_contains "[FAILED] systemctl --user daemon-reload" "$(cat "$sandbox/out.txt")" "reload-fail created: daemon-reload failure reported"
    if [ ! -e "$target" ]; then ok; else fail "reload-fail created: unit file removed before reload attempt"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "reload-fail created: file record dropped after file phase"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload-fail created: service record kept for retry"

    local snippet_ok='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_ok" "$target")"
    assert_eq "0" "$rc" "reload-fail created retry: plain second uninstall succeeds without recreating files"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload-fail created retry: service record dropped"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload-fail created retry: daemon-reload retried"
    if grep -qE -- "--user (enable|disable|start|stop) demo-user" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload-fail created retry: phase-A state actions must not rerun"
    else
        ok
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 128. capture state-query timeout + signal death (#70 final fixer):
#     #126 covers a sleeping show-environment probe (bus-unavailable);
#     here the probe and cat succeed (unit present) but is-enabled
#     times out (a) or dies by signal (b, rc 139), and the cat-fail
#     cross-check is-active dies by signal (c): each is an unknown
#     capture case (124/137 timeout and rc>=128 signal branches,
#     never a guessed false or a known-absent conclusion) and must
#     fail closed with no service record written.
#     STUB_SLEEP_VERB=is-enabled matches the stub's verb extraction
#     (first non-option arg).
# ---------------------------------------------------------------------------
test_user_service_capture_state_query_failures() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc69a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_SLEEP_VERB=is-enabled STUB_SLEEP_SECS=6
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "state-query timeout capture: must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "state-query timeout capture: fail-closed refusal is reported"
    local svc
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "state-query timeout capture: no service record written"
    assert_contains "--user is-enabled demo-user.service" "$(cat "$sandbox/systemctl.log")" "state-query timeout capture: the sleeping is-enabled query was attempted (and logged)"
    rm -rf "$sandbox"

    # (b) is-enabled dies by signal (exit 139): unknown directly, no
    # guessed enabled state even though the stub state says enabled;
    # capture must fail closed.
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc69b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    printf 'UNIT\n' > "$sandbox/home/alice/.config/systemd/user/demo-user.service"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_FAIL_VERB=is-enabled STUB_VERB_EXIT_CODE=139
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "state-query signal capture: must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "state-query signal capture: fail-closed refusal is reported"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "state-query signal capture: no service record written"
    rm -rf "$sandbox"

    # (c) cat-fail cross-check: unit absent (cat fails), is-enabled
    # reports not-found (no state files) and is-active dies by
    # signal (exit 139) -> unknown, not known-absent; capture must
    # fail closed.
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc69c.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_FAIL_VERB=is-active STUB_VERB_EXIT_CODE=139
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "cross-check signal capture: must fail closed (rc=$rc)"; fi
    assert_contains "refusing to mutate service state" "$(cat "$sandbox/out.txt")" "cross-check signal capture: fail-closed refusal is reported"
    svc="$(python3 -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)).get("services", []) if __import__("os").path.exists(p) else []; print(len(s))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$svc" "cross-check signal capture: no service record written"
    assert_contains "--user is-active demo-user.service" "$(cat "$sandbox/systemctl.log")" "cross-check signal capture: the signal-killed is-active cross-check was attempted (and logged)"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 129. symlinked wants dir refused (R1/R2): default.target.wants is a
#     symlink to an outside dir holding a link named like the unit
#     and targeting the expected home unit. Wants cleanup must refuse to
#     follow it: rc!=0, service record KEPT for retry, outside link
#     intact. Because the service record is still pending, the dependent
#     unit file/record are also kept for a plain retry.
# ---------------------------------------------------------------------------
test_user_service_wants_symlinked_dir() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc70.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user" "$sandbox/outside"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    ln -s "$sandbox/outside" "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    ln -s "$target" "$sandbox/outside/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "symlinked wants dir: rollback must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "symlinked wants dir: service record kept for retry"
    if [ -L "$sandbox/outside/demo-user.service" ]; then ok; else fail "symlinked wants dir: outside link must stay intact"; fi
    if [ -e "$target" ]; then ok; else fail "symlinked wants dir: created unit file kept for retry while service is pending"; fi
    assert_eq "1" "$(manifest_record_count "$sandbox")" "symlinked wants dir: file record kept for retry"
    assert_contains "refusing to follow symlinked wants dir" "$(cat "$sandbox/out.txt")" "symlinked wants dir: refusal is reported"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 130. symlinked ancestor refused (R1): .config is a symlink to an
#     elsewhere tree. The vanished drop must refuse the dirfd walk
#     at that component: rc!=0, service record KEPT, and the link
#     behind the symlink untouched. (5 checks)
# ---------------------------------------------------------------------------
test_user_service_wants_symlinked_ancestor() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc71.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice" \
        "$sandbox/elsewhere/systemd/user/default.target.wants"
    ln -s "$sandbox/elsewhere" "$sandbox/home/alice/.config"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    touch "$target"
    ln -s "$target" "$sandbox/elsewhere/systemd/user/default.target.wants/demo-user.service"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/demo-user.service"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "symlinked ancestor: rollback must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "symlinked ancestor: service record kept for retry"
    if [ -L "$sandbox/elsewhere/systemd/user/default.target.wants/demo-user.service" ]; then ok; else fail "symlinked ancestor: link behind the symlink must stay intact"; fi
    assert_contains "refusing to follow symlinked ancestor" "$(cat "$sandbox/out.txt")" "symlinked ancestor: refusal is reported"
    assert_contains "[FAILED] wants-symlink cleanup" "$(cat "$sandbox/out.txt")" "symlinked ancestor: cleanup failure is reported"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 131. foreign link preserved + relative installer link removed
#     (R1/R2): on an ambiguous absent-unit failure (actions fail, state
#     not provably converged), wants cleanup is best-effort only: a wants
#     link pointing at /etc/systemd/user/<unit> (a lower-priority
#     pre-existing unit) is preserved, a relative ../<unit> link
#     resolving to the home unit is removed, and the service record is
#     kept for retry (no silent success).
# ---------------------------------------------------------------------------
test_user_service_wants_foreign_and_relative() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc72a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    local wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    ln -s /etc/systemd/user/demo-user.service "$wants_link"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1 STUB_LOAD_STATE=error
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "foreign wants link: ambiguous absent-unit rollback must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "foreign wants link: service record kept for retry"
    if [ -L "$wants_link" ]; then ok; else fail "foreign wants link: pre-existing /etc link must be preserved"; fi
    assert_contains "not verified absent" "$(cat "$sandbox/out.txt")" "foreign wants link: ambiguous load state reported"
    rm -rf "$sandbox"

    sandbox="$(mktemp -d /tmp/rollback-test-usersvc72b.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    ln -s ../demo-user.service "$wants_link"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "relative wants link: ambiguous absent-unit rollback must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "relative wants link: service record kept for retry"
    if [ -L "$wants_link" ]; then ok; else fail "relative wants link: ambiguous state must preserve target-matching links"; fi
    assert_contains "not verified absent" "$(cat "$sandbox/out.txt")" "relative wants link: ambiguous load state reported"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 132. non-unit created file never triggers wants cleanup (R1): a
#     created script file record with no service record is removed
#     by the file phase, and a same-basename wants link preseeded
#     beside it stays untouched (no basename inference). (5 checks)
# ---------------------------------------------------------------------------
test_user_service_wants_nonunit_file() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc73.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    local target="$sandbox/home/alice/.config/systemd/user/helper-script.sh"
    local wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/helper-script.sh"
    printf 'SCRIPT\n' > "$target"
    ln -s ../helper-script.sh "$wants_link"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "non-unit created file: rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "non-unit created file: created file removed by the file phase"; fi
    if [ -L "$wants_link" ]; then ok; else fail "non-unit created file: same-basename wants link must stay untouched"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "non-unit created file: file record dropped"
    if grep -q "REMOVED WANTS SYMLINK" "$sandbox/out.txt" 2> /dev/null; then
        fail "non-unit created file: no wants cleanup may run for a file record"
    else
        ok
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 133. was_enabled=false created-drop cleanup (R1): bus-up rollback
#     of an installer-created home unit records was_enabled=false,
#     so phase A disables (the stub only clears its enabled flag and
#     leaves any wants link behind) and the created-drop cleanup
#     then removes the target-verified installer link. (7 checks)
# ---------------------------------------------------------------------------
test_user_service_wants_created_drop() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc74.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user/default.target.wants"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    local wants_link="$sandbox/home/alice/.config/systemd/user/default.target.wants/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    ln -s ../demo-user.service "$wants_link"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":false,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "created-drop cleanup: bus-up rollback succeeds"
    if [ ! -L "$wants_link" ]; then ok; else fail "created-drop cleanup: verified installer wants link removed"; fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "created-drop cleanup: service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "created-drop cleanup: file record dropped"
    if [ ! -e "$target" ]; then ok; else fail "created-drop cleanup: created unit file removed by the file phase"; fi
    assert_contains "[REMOVED WANTS SYMLINK]" "$(cat "$sandbox/out.txt")" "created-drop cleanup: cleanup removal is reported"
    assert_contains "--user disable demo-user.service" "$(cat "$sandbox/systemctl.log")" "created-drop cleanup: phase-A disable ran before cleanup"
    rm -rf "$sandbox"
}
test_user_service_capture
test_user_service_rollback
test_user_service_state_unknown_rollback
test_user_service_malformed_user
test_user_service_bus_down_rollback
test_service_system_user_coexist
test_user_service_ghost_user
test_user_service_bool_validation
test_user_service_wants_cleanup
test_user_service_daemon_reload
test_user_service_rollback_mixed
test_user_service_probe_launch_failure
test_user_service_bounded_uid_lookup
test_user_service_bounded_home_lookup
test_user_service_exact_uid_rollback
test_user_service_action_failure
test_user_service_bus_down_rerun
test_user_service_existing_unknown_blocks_recapture
test_user_service_reload_failure_retry
test_user_service_capture_failures
test_user_service_coexist_rollback_two_user
test_user_service_root_record
test_user_service_ghost_wants_already_gone
test_user_service_malformed_variants
test_user_service_capture_timeout
test_user_service_reload_verb_failures
test_user_service_capture_state_query_failures
test_user_service_reload_failure_retry_created_unit
test_user_service_wants_symlinked_dir
test_user_service_wants_symlinked_ancestor
test_user_service_wants_foreign_and_relative
test_user_service_wants_nonunit_file
test_user_service_wants_created_drop

# ---------------------------------------------------------------------------
# B4: pending per-user service keeps shared helper file record/target.
# Two users share the same helper; alice bus down, bob up. Rollback must
# fail but keep helper + alice records; bob is torn down. Retry with bus
# up converges and removes helper. Also pre-existing helper variant.
# ---------------------------------------------------------------------------
test_kbd_helper_shared_pending_service_keeps_helper() {
    local sandbox="/tmp/rollback-test-kbd-helper-pending"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state/alice" "$sandbox/state/bob" \
        "$sandbox/home/alice/.config/systemd/user" "$sandbox/home/bob/.config/systemd/user" \
        "$sandbox/usr/local/bin"
    local helper="$sandbox/usr/local/bin/kbd-follow-idle.sh"
    local alice_unit="$sandbox/home/alice/.config/systemd/user/kbd-backlight-follow-idle.service"
    local bob_unit="$sandbox/home/bob/.config/systemd/user/kbd-backlight-follow-idle.service"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$helper"
    printf 'DEPLOYED_ALICE\n' > "$alice_unit"
    printf 'DEPLOYED_BOB\n' > "$bob_unit"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/alice/enabled"
    : > "$sandbox/state/alice/active"
    : > "$sandbox/state/bob/enabled"
    : > "$sandbox/state/bob/active"
    # per-user bus-down: alice down, bob up
    : > "$sandbox/state/alice/bus-down"

    cat > "$sandbox/manifest/install-manifest.json" << JSON
{
  "version":"2.0",
  "records":[
    {"target":"$helper","component":"ec","components":["ec"],"was_existing":false,"backup_path":""},
    {"target":"$alice_unit","component":"ec","components":["ec"],"user":"alice","was_existing":false,"backup_path":""},
    {"target":"$bob_unit","component":"ec","components":["ec"],"user":"bob","was_existing":false,"backup_path":""}
  ],
  "services":[
    {"name":"kbd-backlight-follow-idle.service","component":"ec","was_enabled":false,"was_active":false,"user":"alice","required_targets":["$helper"]},
    {"name":"kbd-backlight-follow-idle.service","component":"ec","was_enabled":false,"was_active":false,"user":"bob","required_targets":["$helper"]}
  ],
  "groups":[]
}
JSON

    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ $2/home/bob/ $2/usr/local/bin/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state"
        export STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/kbd-backlight-follow-idle.service"
        source "$1/lib/backup.sh"
        rollback_component "ec"
    '

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "shared helper rollback must fail when alice bus is down (rc=$rc)"; fi
    # helper kept (required by pending alice service)
    if [ -e "$helper" ]; then ok; else fail "shared helper must be kept while alice service is pending"; fi
    # alice records kept
    if [ -e "$alice_unit" ]; then ok; else fail "alice unit kept while bus down"; fi
    local alice_svc
    alice_svc="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(1 for s in d.get("services",[]) if s.get("user")=="alice" and s.get("name")=="kbd-backlight-follow-idle.service"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$alice_svc" "alice service record kept while bus down"
    # bob torn down (service record removed, unit removed)
    local bob_svc
    bob_svc="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(1 for s in d.get("services",[]) if s.get("user")=="bob" and s.get("name")=="kbd-backlight-follow-idle.service"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$bob_svc" "bob service record removed after successful teardown"
    if [ ! -e "$bob_unit" ]; then ok; else fail "bob unit removed after successful teardown"; fi
    # helper file record still present
    local helper_rec
    helper_rec="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(1 for r in d.get("records",[]) if r.get("target")==sys.argv[2]))' "$sandbox/manifest/install-manifest.json" "$helper")"
    assert_eq "1" "$helper_rec" "helper file record kept while alice service pending"

    # Retry with alice bus up: converges and removes helper.
    rm -f "$sandbox/state/alice/bus-down"
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out2.txt" "$snippet")"
    assert_eq "0" "$rc" "retry with bus up converges"
    if [ ! -e "$helper" ]; then ok; else fail "helper removed after convergence"; fi
    if [ ! -e "$alice_unit" ]; then ok; else fail "alice unit removed after convergence"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "all records removed after convergence"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "all service records removed after convergence"

    # Pre-existing helper variant: helper was_existing=true, backup restored.
    local sandbox2="/tmp/rollback-test-kbd-helper-pending-preexist"
    rm -rf "$sandbox2"
    mkdir -p "$sandbox2/backups" "$sandbox2/manifest" "$sandbox2/state/alice" "$sandbox2/state/bob" \
        "$sandbox2/home/alice/.config/systemd/user" "$sandbox2/home/bob/.config/systemd/user" \
        "$sandbox2/usr/local/bin" "$sandbox2/backups/orig/usr/local/bin"
    local helper2="$sandbox2/usr/local/bin/kbd-follow-idle.sh"
    local alice2="$sandbox2/home/alice/.config/systemd/user/kbd-backlight-follow-idle.service"
    local bob2="$sandbox2/home/bob/.config/systemd/user/kbd-backlight-follow-idle.service"
    printf '#!/usr/bin/env bash\necho deployed\n' > "$helper2"
    printf '#!/usr/bin/env bash\necho original\n' > "$sandbox2/backups/orig/usr/local/bin/kbd-follow-idle.sh"
    printf 'DEPLOYED_ALICE\n' > "$alice2"
    printf 'DEPLOYED_BOB\n' > "$bob2"
    write_user_service_stubs "$sandbox2"
    : > "$sandbox2/state/alice/bus-down"
    cat > "$sandbox2/manifest/install-manifest.json" << JSON
{
  "version":"2.0",
  "records":[
    {"target":"$helper2","component":"ec","components":["ec"],"was_existing":true,"backup_path":"$sandbox2/backups/orig/usr/local/bin/kbd-follow-idle.sh"},
    {"target":"$alice2","component":"ec","components":["ec"],"user":"alice","was_existing":false,"backup_path":""},
    {"target":"$bob2","component":"ec","components":["ec"],"user":"bob","was_existing":false,"backup_path":""}
  ],
  "services":[
    {"name":"kbd-backlight-follow-idle.service","component":"ec","was_enabled":false,"was_active":false,"user":"alice","required_targets":["$helper2"]},
    {"name":"kbd-backlight-follow-idle.service","component":"ec","was_enabled":false,"was_active":false,"user":"bob","required_targets":["$helper2"]}
  ],
  "groups":[]
}
JSON
    local snippet2='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ $2/home/bob/ $2/usr/local/bin/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state"
        export STUB_UNIT_FILE="$2/home/alice/.config/systemd/user/kbd-backlight-follow-idle.service"
        source "$1/lib/backup.sh"
        rollback_component "ec"
    '
    rc="$(run_sandboxed_capture "$sandbox2" "$sandbox2/out.txt" "$snippet2")"
    if [ "$rc" -ne 0 ]; then ok; else fail "pre-existing helper variant: rollback must fail while alice bus is down (rc=$rc)"; fi
    assert_eq "$(printf '#!/usr/bin/env bash\necho deployed\n')" "$(cat "$helper2")" "pre-existing helper kept unchanged while alice service pending"
    rm -f "$sandbox2/state/alice/bus-down"
    rc="$(run_sandboxed_capture "$sandbox2" "$sandbox2/out2.txt" "$snippet2")"
    assert_eq "0" "$rc" "pre-existing helper variant: retry converges"
    assert_eq "$(printf '#!/usr/bin/env bash\necho original\n')" "$(cat "$helper2")" "pre-existing helper restored after convergence"
}

test_service_capture_refuses_unsupported_is_enabled() {
    local sandbox="/tmp/rollback-test-unsupported-isenabled"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/manifest" "$sandbox/stub" "$sandbox/state" "$sandbox/backups"
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
verb=""; for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; fi ;; esac; done
case "$verb" in
  cat) exit 0 ;;
  is-enabled) echo "${STUB_IS_ENABLED_OUTPUT:-static}"; exit 0 ;;
  is-active) exit 1 ;;
  *) exit 0 ;;
esac
EOF
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    chmod +x "$sandbox/stub/systemctl" "$sandbox/stub/sudo"

    local rc out
    out="$(
        export PATH="$sandbox/stub:$PATH"
        export CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest"
        export CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups"
        source "$REPO_ROOT/lib/backup.sh"
        manifest_add_service "demo.service" "demo" capture 2>&1
    )" && rc=0 || rc=$?
    assert_eq "1" "$rc" "unsupported is-enabled static: manifest_add_service refuses"
    assert_contains "unsupported systemd is-enabled state" "$out" "unsupported is-enabled static: error mentions unsupported state"
    local n
    n="$(python3 -c 'import json,os,sys; p=sys.argv[1]; print(0 if not os.path.exists(p) else len(json.load(open(p)).get("services",[])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$n" "unsupported is-enabled static: no service record written"

    rm -rf "$sandbox/manifest" "$sandbox/backups"
    mkdir -p "$sandbox/manifest" "$sandbox/backups"
    out="$(
        export PATH="$sandbox/stub:$PATH"
        export STUB_IS_ENABLED_OUTPUT="masked"
        export CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest"
        export CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups"
        source "$REPO_ROOT/lib/backup.sh"
        manifest_add_service "demo.service" "demo" capture 2>&1
    )" && rc=0 || rc=$?
    assert_eq "1" "$rc" "unsupported is-enabled masked: manifest_add_service refuses"
    assert_contains "unsupported systemd is-enabled state" "$out" "unsupported is-enabled masked: error mentions unsupported state"
}

test_rollback_enable_after_restore_uses_restored_definition() {
    local sandbox="/tmp/rollback-test-enable-after-restore"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" "$sandbox/stub" "$sandbox/systemd"
    local target="$sandbox/systemd/demo.service"
    cat > "$target" << 'UNIT'
[Unit]
Description=Demo
[Service]
ExecStart=/bin/true
[Install]
WantedBy=deployed.target
UNIT
    cat > "$sandbox/backups/manual/demo.service" << 'UNIT'
[Unit]
Description=Demo
[Service]
ExecStart=/bin/true
[Install]
WantedBy=restored.target
UNIT

    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
verb=""; unit=""
for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;; esac; done
case "$verb" in
  cat) [ -e "${STUB_UNIT_FILE:-/nonexistent}" ] && exit 0; echo "No files found for $unit." >&2; exit 1 ;;
  is-enabled) if [ -f "${STUB_STATE_DIR:-/tmp}/enabled" ]; then echo enabled; exit 0; fi; echo disabled; exit 1 ;;
  is-active)  if [ -f "${STUB_STATE_DIR:-/tmp}/active" ]; then exit 0; fi; exit 1 ;;
  disable) rm -f "${STUB_STATE_DIR:-/tmp}/enabled" ;;
  stop) rm -f "${STUB_STATE_DIR:-/tmp}/active" ;;
  daemon-reload)
    printf 'daemon-reload-saw:%s\n' "$(grep '^WantedBy=' "${STUB_UNIT_FILE:-/nonexistent}" 2>/dev/null || true)" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
    ;;
  enable)
    printf 'enable-saw:%s\n' "$(grep '^WantedBy=' "${STUB_UNIT_FILE:-/nonexistent}" 2>/dev/null || true)" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
    mkdir -p "${STUB_STATE_DIR:-/tmp}"; : > "${STUB_STATE_DIR:-/tmp}/enabled"
    ;;
  start) mkdir -p "${STUB_STATE_DIR:-/tmp}"; : > "${STUB_STATE_DIR:-/tmp}/active" ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/active"

    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"demo","components":["demo"],"was_existing":true,"backup_path":"$sandbox/backups/manual/demo.service"}],"services":[{"name":"demo.service","component":"demo","was_enabled":true,"was_active":true,"enabled_state":"enabled"}],"groups":[]}
JSON

    local snippet='
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state"
        export STUB_UNIT_FILE="$3"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/systemd/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/ /var/lib/alsa/"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "enable-after-restore: rollback succeeds"
    assert_eq "WantedBy=restored.target" "$(grep '^WantedBy=' "$target")" "enable-after-restore: restored definition on disk"
    assert_contains "daemon-reload-saw:WantedBy=restored.target" "$(cat "$sandbox/systemctl.log")" "enable-after-restore: daemon-reload sees restored definition"
    assert_contains "enable-saw:WantedBy=restored.target" "$(cat "$sandbox/systemctl.log")" "enable-after-restore: enable sees restored definition"
    local daemon_line enable_line
    daemon_line="$(grep -n -- ' daemon-reload$' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    enable_line="$(grep -n -- ' enable demo.service$' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    if [ -n "$daemon_line" ] && [ -n "$enable_line" ] && [ "$daemon_line" -lt "$enable_line" ]; then
        ok
    else
        fail "enable-after-restore: daemon-reload must happen before enable (daemon-reload=$daemon_line enable=$enable_line)"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "enable-after-restore: service record dropped"

    # B2 (bot blocker 2): missing/unrestorable backup must not allow phase C
    # to enable/start the deployed definition or drop the service record.
    local sandbox2="/tmp/rollback-test-enable-after-restore-missing-backup"
    rm -rf "$sandbox2"
    mkdir -p "$sandbox2/backups/manual" "$sandbox2/manifest" "$sandbox2/state" "$sandbox2/stub" "$sandbox2/systemd"
    local target2="$sandbox2/systemd/demo.service"
    cat > "$target2" << 'UNIT'
[Unit]
Description=Demo
[Service]
ExecStart=/bin/true
[Install]
WantedBy=deployed.target
UNIT
    cat > "$sandbox2/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    cat > "$sandbox2/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
verb=""; unit=""
for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;; esac; done
case "$verb" in
  cat) [ -e "${STUB_UNIT_FILE:-/nonexistent}" ] && exit 0; echo "No files found for $unit." >&2; exit 1 ;;
  is-enabled) if [ -f "${STUB_STATE_DIR:-/tmp}/enabled" ]; then echo enabled; exit 0; fi; echo disabled; exit 1 ;;
  is-active)  if [ -f "${STUB_STATE_DIR:-/tmp}/active" ]; then exit 0; fi; exit 1 ;;
  disable) rm -f "${STUB_STATE_DIR:-/tmp}/enabled" ;;
  stop) rm -f "${STUB_STATE_DIR:-/tmp}/active" ;;
  daemon-reload)
    printf 'daemon-reload-saw:%s\n' "$(grep '^WantedBy=' "${STUB_UNIT_FILE:-/nonexistent}" 2>/dev/null || true)" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
    ;;
  enable)
    printf 'enable-saw:%s\n' "$(grep '^WantedBy=' "${STUB_UNIT_FILE:-/nonexistent}" 2>/dev/null || true)" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
    mkdir -p "${STUB_STATE_DIR:-/tmp}"; : > "${STUB_STATE_DIR:-/tmp}/enabled"
    ;;
  start) mkdir -p "${STUB_STATE_DIR:-/tmp}"; : > "${STUB_STATE_DIR:-/tmp}/active" ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox2/stub/sudo" "$sandbox2/stub/systemctl"
    : > "$sandbox2/state/enabled"
    : > "$sandbox2/state/active"
    cat > "$sandbox2/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target2","component":"demo","components":["demo"],"was_existing":true,"backup_path":"$sandbox2/backups/manual/demo.service"}],"services":[{"name":"demo.service","component":"demo","was_enabled":true,"was_active":true,"enabled_state":"enabled"}],"groups":[]}
JSON
    # First run: backup missing => file restore fails; phase C must NOT run.
    rc="$(run_sandboxed_capture "$sandbox2" "$sandbox2/out.txt" "$snippet" "$target2")"
    assert_eq "1" "$rc" "enable-after-restore/missing-backup: rollback fails when backup missing"
    assert_eq "WantedBy=deployed.target" "$(grep '^WantedBy=' "$target2")" "enable-after-restore/missing-backup: deployed definition unchanged"
    if grep -q -- " daemon-reload$" "$sandbox2/systemctl.log" 2> /dev/null; then
        fail "enable-after-restore/missing-backup: daemon-reload must not run before file restore succeeds"
    else
        ok
    fi
    if grep -q -- " enable demo.service$" "$sandbox2/systemctl.log" 2> /dev/null; then
        fail "enable-after-restore/missing-backup: enable must not run before file restore succeeds"
    else
        ok
    fi
    if grep -q -- " start demo.service$" "$sandbox2/systemctl.log" 2> /dev/null; then
        fail "enable-after-restore/missing-backup: start must not run before file restore succeeds"
    else
        ok
    fi
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services", [])))' "$sandbox2/manifest/install-manifest.json")" "enable-after-restore/missing-backup: service record kept"
    assert_eq "needs_reload" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); s=d.get("services",[]); print(s[0].get("rollback_phase","") if s else "")' "$sandbox2/manifest/install-manifest.json")" "enable-after-restore/missing-backup: service record pending phase C"
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records", [])))' "$sandbox2/manifest/install-manifest.json")" "enable-after-restore/missing-backup: file record kept"

    # Retry while the missing backup belongs to a shared unit whose first
    # owner differs from the service owner. Phase C must check both owners.
    python3 - "$sandbox2/manifest/install-manifest.json" << 'PY_SHARED'
import json, sys
path = sys.argv[1]
with open(path) as stream:
    data = json.load(stream)
data["records"][0].update(component="other", components=["other", "demo"])
with open(path, "w") as stream:
    json.dump(data, stream)
PY_SHARED
    local shared_snippet="${snippet/rollback_component \"demo\"/rollback_component all}"
    : > "$sandbox2/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox2" "$sandbox2/shared.txt" "$shared_snippet" "$target2")"
    assert_eq "1" "$rc" "shared missing backup: rollback fails"
    assert_contains "matching unit file record is still pending; skipping phase C" "$(cat "$sandbox2/shared.txt")" "shared missing backup: secondary owner blocks reload"
    if grep -q 'daemon-reload' "$sandbox2/systemctl.log"; then fail "shared missing backup: unexpected reload"; else ok; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["services"]))' "$sandbox2/manifest/install-manifest.json")" "shared missing backup: service retained"

    # Repair backup and retry: should converge against restored definition.
    cat > "$sandbox2/backups/manual/demo.service" << 'UNIT'
[Unit]
Description=Demo
[Service]
ExecStart=/bin/true
[Install]
WantedBy=restored.target
UNIT
    : > "$sandbox2/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox2" "$sandbox2/out2.txt" "$shared_snippet" "$target2")"
    assert_eq "0" "$rc" "enable-after-restore/missing-backup: retry succeeds after backup repair"
    assert_eq "WantedBy=restored.target" "$(grep '^WantedBy=' "$target2")" "enable-after-restore/missing-backup: restored definition after retry"
    assert_contains "daemon-reload-saw:WantedBy=restored.target" "$(cat "$sandbox2/systemctl.log")" "enable-after-restore/missing-backup: reload sees restored definition on retry"
    assert_contains "enable-saw:WantedBy=restored.target" "$(cat "$sandbox2/systemctl.log")" "enable-after-restore/missing-backup: enable sees restored definition on retry"
    daemon_line="$(grep -n -- ' daemon-reload$' "$sandbox2/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    enable_line="$(grep -n -- ' enable demo.service$' "$sandbox2/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    if [ -n "$daemon_line" ] && [ -n "$enable_line" ] && [ "$daemon_line" -lt "$enable_line" ]; then
        ok
    else
        fail "enable-after-restore/missing-backup: daemon-reload must happen before enable on retry (daemon-reload=$daemon_line enable=$enable_line)"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services", [])))' "$sandbox2/manifest/install-manifest.json")" "enable-after-restore/missing-backup: service record dropped after retry"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records", [])))' "$sandbox2/manifest/install-manifest.json")" "enable-after-restore/missing-backup: file record dropped after retry"
}

test_manifest_add_service_absent_baseline() {
    local sandbox="/tmp/rollback-test-svc-absent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
cmd="$1"
case "$cmd" in
  cat) exit 1 ;;
  show-environment) exit 0 ;;
  show) echo "not-found"; exit 0 ;;
  is-active) echo inactive; exit 3 ;;
  is-enabled) echo "not-found"; exit 1 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/systemctl"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "c640-battery-limit.service" "ec"
    ')"
    assert_eq "0" "$rc" "manifest_add_service absent baseline: succeeds for verified absent unit"
    local rec
    rec="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services",[]); print(len(s), s[0].get("was_enabled"), s[0].get("was_active"), s[0].get("enabled_state")) if s else print("0")' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 False False disabled" "$rec" "manifest_add_service absent baseline: records disabled/inactive baseline"
}

test_system_service_verified_absent_converges() {
    local sandbox="/tmp/rollback-test-system-verified-absent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" "$sandbox/stub" "$sandbox/systemd"
    local target="$sandbox/systemd/c640-battery-limit.service"
    local backup="$sandbox/backups/manual/c640-battery-limit.service.bak"
    cat > "$backup" << 'UNIT'
[Unit]
Description=Battery limit original

[Service]
ExecStart=/bin/true

[Install]
WantedBy=multi-user.target
UNIT
    # Deployed file is missing at rollback time (verified-absent probe).
    rm -f "$target"
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
verb=""; unit=""
for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;; esac; done
case "$verb" in
  cat) [ -e "${STUB_UNIT_FILE:-/nonexistent}" ] && exit 0; echo "No files found for $unit." >&2; exit 1 ;;
  show-environment) exit 0 ;;
  show) echo "not-found"; exit 0 ;;
  is-enabled) echo "not-found"; exit 1 ;;
  is-active) echo "inactive"; exit 3 ;;
  daemon-reload|enable|start|disable|stop) exit 0 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl"
    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"ec","components":["ec"],"was_existing":true,"backup_path":"$backup"}],"services":[{"name":"c640-battery-limit.service","component":"ec","was_enabled":true,"was_active":true,"enabled_state":"enabled"}],"groups":[]}
JSON
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "ec"
    ' "$target")"
    assert_eq "0" "$rc" "system verified-absent: rollback succeeds"
    if cmp -s "$backup" "$target"; then ok; else fail "system verified-absent: original backup restored"; fi
    assert_contains "systemctl daemon-reload" "$(cat "$sandbox/systemctl.log")" "system verified-absent: daemon-reload after restore"
    assert_contains "systemctl enable c640-battery-limit.service" "$(cat "$sandbox/systemctl.log")" "system verified-absent: re-enabled original service"
    assert_contains "systemctl start c640-battery-limit.service" "$(cat "$sandbox/systemctl.log")" "system verified-absent: restarted original service"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "system verified-absent: service record dropped after reconciliation"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox/manifest/install-manifest.json")" "system verified-absent: file record dropped after restore"
}

test_system_service_active_but_disabled_baseline_converges() {
    local sandbox="/tmp/rollback-test-battery-active-disabled"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" "$sandbox/stub" "$sandbox/systemd"
    local target="$sandbox/systemd/c640-battery-limit.service"
    cat > "$target" << 'UNIT'
[Unit]
Description=Battery limit
[Service]
ExecStart=/bin/true
[Install]
WantedBy=multi-user.target
UNIT
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
verb=""; unit=""
for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;; esac; done
case "$verb" in
  cat) [ -e "${STUB_UNIT_FILE:-/nonexistent}" ] && exit 0; echo "No files found for $unit." >&2; exit 1 ;;
  show-environment) exit 0 ;;
  show) echo "not-found"; exit 0 ;;
  is-enabled) if [ -f "${STUB_STATE_DIR:-/tmp}/enabled" ]; then echo enabled; exit 0; fi; echo disabled; exit 1 ;;
  is-active)  if [ -f "${STUB_STATE_DIR:-/tmp}/active" ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  disable) rm -f "${STUB_STATE_DIR:-/tmp}/enabled" ;;
  stop) rm -f "${STUB_STATE_DIR:-/tmp}/active" ;;
  daemon-reload) exit 0 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl"
    # Active but disabled now; baseline was absent/disabled/inactive (fresh install).
    : > "$sandbox/state/active"
    rm -f "$sandbox/state/enabled"

    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"ec","components":["ec"],"was_existing":false,"backup_path":""}],"services":[{"name":"c640-battery-limit.service","component":"ec","was_enabled":false,"was_active":false,"enabled_state":"disabled"}],"groups":[]}
JSON
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state"
        export STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "ec"
    ' "$target")"
    assert_eq "0" "$rc" "battery active-but-disabled baseline: rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "battery active-but-disabled baseline: unit file removed"; fi
    assert_contains " stop c640-battery-limit.service" "$(cat "$sandbox/systemctl.log")" "battery active-but-disabled baseline: stop attempted"
    assert_contains " disable c640-battery-limit.service" "$(cat "$sandbox/systemctl.log")" "battery active-but-disabled baseline: disable attempted"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "battery active-but-disabled baseline: service record dropped"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox/manifest/install-manifest.json")" "battery active-but-disabled baseline: file record dropped"
    if [ ! -e "$sandbox/state/active" ]; then ok; else fail "battery active-but-disabled baseline: service stopped"; fi
    if [ ! -e "$sandbox/state/enabled" ]; then ok; else fail "battery active-but-disabled baseline: service not enabled"; fi
}

test_system_service_cat_manager_failure_keeps_record_for_retry() {
    local sandbox="/tmp/rollback-test-system-cat-failure"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" "$sandbox/stub" "$sandbox/systemd"
    local target="$sandbox/systemd/demo.service"
    cat > "$target" << 'UNIT'
[Unit]
Description=Demo
[Service]
ExecStart=/bin/true
[Install]
WantedBy=multi-user.target
UNIT
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
verb=""; unit=""
for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;; esac; done
case "$verb" in
  cat)
    if [ -f "${STUB_STATE_DIR:-/tmp}/cat_fail" ]; then echo "Failed to connect to bus" >&2; exit 1; fi
    [ -e "${STUB_UNIT_FILE:-/nonexistent}" ] && exit 0; echo "No files found for $unit." >&2; exit 1 ;;
  show-environment)
    if [ -f "${STUB_STATE_DIR:-/tmp}/probe_fail" ]; then echo "Failed to connect to bus" >&2; exit 1; fi
    exit 0 ;;
  show) echo "${STUB_LOAD_STATE:-not-found}"; exit 0 ;;
  is-enabled) if [ -f "${STUB_STATE_DIR:-/tmp}/enabled" ]; then echo enabled; exit 0; fi; echo disabled; exit 1 ;;
  is-active)  if [ -f "${STUB_STATE_DIR:-/tmp}/active" ]; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  disable) rm -f "${STUB_STATE_DIR:-/tmp}/enabled" ;;
  stop) rm -f "${STUB_STATE_DIR:-/tmp}/active" ;;
  daemon-reload) exit 0 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl"
    : > "$sandbox/state/active"
    : > "$sandbox/state/enabled"
    : > "$sandbox/state/cat_fail"
    : > "$sandbox/state/probe_fail"

    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"demo","components":["demo"],"was_existing":false,"backup_path":""}],"services":[{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false,"enabled_state":"disabled"}],"groups":[]}
JSON
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state"
        export STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "1" "$rc" "system cat manager failure: rollback fails closed"
    assert_contains "systemd manager is unavailable" "$(cat "$sandbox/out.txt")" "system cat manager failure: reports unverified absence"
    if [ -e "$target" ]; then ok; else fail "system cat manager failure: unit file kept for retry"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "system cat manager failure: service record kept"
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox/manifest/install-manifest.json")" "system cat manager failure: file record kept"
    if grep -q -- " stop demo.service$" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "system cat manager failure: stop must not run when absence unverified"
    else
        ok
    fi

    # Retry after manager recovers: now cat works, teardown converges.
    rm -f "$sandbox/state/cat_fail" "$sandbox/state/probe_fail"
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out2.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state"
        export STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "0" "$rc" "system cat manager failure: retry succeeds after recovery"
    if [ ! -e "$target" ]; then ok; else fail "system cat manager failure: unit file removed on retry"; fi
    assert_contains " stop demo.service" "$(cat "$sandbox/systemctl.log")" "system cat manager failure: stop runs on retry"
    assert_contains " disable demo.service" "$(cat "$sandbox/systemctl.log")" "system cat manager failure: disable runs on retry"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "system cat manager failure: service record dropped on retry"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox/manifest/install-manifest.json")" "system cat manager failure: file record dropped on retry"
}

test_system_service_cat_failure_ambiguous_loadstate_keeps_record() {
    local sandbox="/tmp/rollback-test-system-cat-ambiguous"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/state" "$sandbox/stub" "$sandbox/systemd"
    local target="$sandbox/systemd/demo.service"
    cat > "$target" << 'UNIT'
[Unit]
Description=Demo
[Service]
ExecStart=/bin/true
[Install]
WantedBy=multi-user.target
UNIT
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -n|-E|-H) shift ;; -u|--user) shift 2 ;; --) shift; break ;; [A-Za-z_]*=*) export "$1"; shift ;; *) break ;; esac; done
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
verb=""; unit=""
for a in "$@"; do case "$a" in --user|--now|-*) ;; *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;; esac; done
case "$verb" in
  cat) echo "Failed to read unit" >&2; exit 1 ;;
  show-environment) exit 0 ;;
  show) echo "loaded"; exit 0 ;;
  is-enabled) echo disabled; exit 1 ;;
  is-active) echo inactive; exit 3 ;;
  disable|stop|daemon-reload) exit 0 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl"
    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"demo","components":["demo"],"was_existing":false,"backup_path":""}],"services":[{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false,"enabled_state":"disabled"}],"groups":[]}
JSON
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_UNIT_FILE="$3"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "1" "$rc" "system cat ambiguous loadstate: rollback fails closed"
    assert_contains "not verified absent" "$(cat "$sandbox/out.txt")" "system cat ambiguous loadstate: reports ambiguous absence"
    if [ -e "$target" ]; then ok; else fail "system cat ambiguous loadstate: unit file kept"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "system cat ambiguous loadstate: service record kept"
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox/manifest/install-manifest.json")" "system cat ambiguous loadstate: file record kept"
}

test_pending_shared_unit_all_owners() {
    local sandbox target rc
    sandbox="$(mktemp -d /tmp/rollback-test-shared-unit.XXXXXX)"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    target="$sandbox/demo.service"
    echo installed > "$target"
    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"other","components":["other","demo"],"was_existing":false,"backup_path":""}],"services":[{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false,"enabled_state":"disabled","deploy_pending":true}],"groups":[]}
JSON
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component all
    ')"
    assert_eq "1" "$rc" "pending shared unit: rollback all fails closed"
    if [ -f "$target" ]; then ok; else fail "pending shared unit: file retained"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["services"]))' "$sandbox/manifest/install-manifest.json")" "pending shared unit: service retained"
}

test_deploy_pending_reconciliation_b3() {
    local sandbox target backup rc
    sandbox="$(mktemp -d /tmp/rollback-test-b3.XXXXXX)"
    mkdir -p "$sandbox/manifest" "$sandbox/backups" "$sandbox/stub" "$sandbox/etc/systemd/system"
    target="$sandbox/etc/systemd/system/demo.service"
    backup="$sandbox/backups/demo.service.bak"
    printf 'ORIGINAL-BACKUP\n' > "$backup"
    printf 'USER-EDITED-AFTER-FAILURE\n' > "$target"
    cat > "$sandbox/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target","component":"demo","components":["demo"],"was_existing":true,"backup_path":"$backup","deploy_pending":true}],"services":[{"name":"demo.service","component":"demo","was_enabled":true,"was_active":false,"enabled_state":"enabled","deploy_pending":true}],"groups":[]}
JSON
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$sandbox/stub/sudo" "$sandbox/stub/systemctl"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target")"
    assert_eq "1" "$rc" "B3 pending existing file edited: rollback fails closed"
    assert_contains "deploy-pending file record has unverified deployment outcome" "$(cat "$sandbox/out.txt")" "B3 pending existing file edited: reports ambiguous outcome"
    assert_contains "PENDING NO-OP" "$(cat "$sandbox/out.txt")" "B3 pending service: no-op"
    if grep -q 'REMOVED WANTS SYMLINK' "$sandbox/out.txt"; then fail "B3 pending service: wants link removed"; else ok; fi
    assert_eq "USER-EDITED-AFTER-FAILURE" "$(cat "$target")" "B3 pending existing file edited: file not overwritten"
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox/manifest/install-manifest.json")" "B3 pending existing file edited: record kept"
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("services",[])))' "$sandbox/manifest/install-manifest.json")" "B3 pending service: baseline retained for unresolved unit"

    # new artifact written before completion marker cleared
    local sandbox2 target2
    sandbox2="$(mktemp -d /tmp/rollback-test-b3b.XXXXXX)"
    mkdir -p "$sandbox2/manifest" "$sandbox2/stub"
    target2="$sandbox2/hook.sh"
    printf '#!/bin/sh\n# installer artifact\n' > "$target2"
    cat > "$sandbox2/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target2","component":"demo","components":["demo"],"was_existing":false,"backup_path":"","deploy_pending":true}],"services":[],"groups":[]}
JSON
    cat > "$sandbox2/stub/sudo" << 'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
    chmod +x "$sandbox2/stub/sudo"
    rc="$(run_sandboxed_capture "$sandbox2" "$sandbox2/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target2")"
    assert_eq "1" "$rc" "B3 pending new artifact: rollback fails closed"
    assert_contains "unverified deployment outcome" "$(cat "$sandbox2/out.txt")" "B3 pending new artifact: reports ambiguity"
    if [ -f "$target2" ]; then ok; else fail "B3 pending new artifact: file left in place"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox2/manifest/install-manifest.json")" "B3 pending new artifact: record kept"

    # new-file pending but already gone: safe to drop
    local sandbox3 target3
    sandbox3="$(mktemp -d /tmp/rollback-test-b3c.XXXXXX)"
    mkdir -p "$sandbox3/manifest" "$sandbox3/stub"
    target3="$sandbox3/gone.sh"
    cat > "$sandbox3/manifest/install-manifest.json" << JSON
{"version":"2.0","records":[{"target":"$target3","component":"demo","components":["demo"],"was_existing":false,"backup_path":"","deploy_pending":true}],"services":[],"groups":[]}
JSON
    cat > "$sandbox3/stub/sudo" << 'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
    chmod +x "$sandbox3/stub/sudo"
    rc="$(run_sandboxed_capture "$sandbox3" "$sandbox3/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$target3")"
    assert_eq "0" "$rc" "B3 pending new file already gone: converges"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d.get("records",[])))' "$sandbox3/manifest/install-manifest.json")" "B3 pending new file already gone: record dropped"
}

test_pending_shared_unit_all_owners
test_deploy_pending_reconciliation_b3
test_manifest_add_service_absent_baseline
test_system_service_verified_absent_converges
test_system_service_active_but_disabled_baseline_converges
test_system_service_cat_manager_failure_keeps_record_for_retry
test_system_service_cat_failure_ambiguous_loadstate_keeps_record
test_kbd_helper_shared_pending_service_keeps_helper
test_service_capture_refuses_unsupported_is_enabled
test_rollback_enable_after_restore_uses_restored_definition

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
