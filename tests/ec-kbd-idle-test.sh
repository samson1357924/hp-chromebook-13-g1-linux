#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/ec-kbd-idle-test.sh - Hermetic tests for EC kbd-follow-idle
# tracking (#47): the opt-in user unit/script are manifest-tracked
# (user-scoped file records + a per-user service record), uninstall
# restores/removes only tracked state via rollback_component, and an
# untracked pre-existing user unit/script is never touched. The
# installer uses the tracked EC controller to restore battery and
# fan modes. Untracked utilities and user services stay untouched.
#
# The real installer is sourced (CLI guarded by BASH_SOURCE) and its
# functions run against a sandboxed fake alice home, script and
# battery unit paths (CROS_* seams), stubbed sudo (exec stub) and
# systemctl (system/user state machine with an argv/env log), so no
# root, systemd or real home is touched:
#
#   bash tests/ec-kbd-idle-test.sh
# shellcheck disable=SC2034

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/ec/install-ec.sh"

# Keep sandbox backups private even under a group-writable login umask.
umask 077
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/ec-kbd-idle-test.XXXXXX")"
if [ -z "${SANDBOX:-}" ] || [ ! -d "$SANDBOX" ]; then
    echo "FAIL: mktemp did not create a sandbox directory (SANDBOX='${SANDBOX:-}')" >&2
    exit 1
fi
trap 'rm -rf "$SANDBOX"' EXIT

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
    # $1=needle $2=file $3=message
    if grep -qF -- "$1" "$2"; then
        ok
    else
        fail "$3 (missing: $1)"
    fi
}

assert_not_contains() {
    # $1=needle $2=file $3=message; a missing target file is a failure,
    # never a vacuous pass (n1: grep on a missing file must not pass)
    if [ ! -f "$2" ]; then
        fail "$3 (file missing: $2)"
        return
    fi
    if grep -qF -- "$1" "$2"; then
        fail "$3 (unexpected: $1)"
    else
        ok
    fi
}

assert_before() {
    # $1=earlier needle $2=later needle $3=file $4=message
    local early="" later=""
    early="$(grep -nF -- "$1" "$3" 2> /dev/null | head -n 1 | cut -d: -f1)"
    later="$(grep -nF -- "$2" "$3" 2> /dev/null | head -n 1 | cut -d: -f1)"
    if [ -n "$early" ] && [ -n "$later" ] && [ "$early" -lt "$later" ]; then
        ok
    else
        fail "$4 (earlier '$1' line=${early:-absent}, later '$2' line=${later:-absent} in $3)"
    fi
}

assert_before_last() {
    # $1=earlier needle $2=later needle $3=file $4=message
    # $1 must precede the LAST occurrence of $2 (not the first).
    local early="" later=""
    early="$(grep -nF -- "$1" "$3" 2> /dev/null | head -n 1 | cut -d: -f1)"
    later="$(grep -nF -- "$2" "$3" 2> /dev/null | tail -n 1 | cut -d: -f1)"
    if [ -n "$early" ] && [ -n "$later" ] && [ "$early" -lt "$later" ]; then
        ok
    else
        fail "$4 (earlier '$1' (first) line=${early:-absent}, later '$2' (last) line=${later:-absent} in $3)"
    fi
}

# ---------------------------------------------------------------------------
# Sandbox dirs + stubs. ALLOWED_PREFIXES carries the fake homes
# (ending /home/alice/ resp. /home/root/, which is how the user-scope
# check recognises a sandboxed home) plus the system-record trees.
# ---------------------------------------------------------------------------
export CROS_ENABLEMENT_ALLOW_UNVERIFIED=1
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/bin-ec/ $SANDBOX/home/alice/ $SANDBOX/home/root/ $SANDBOX/usr-local/ $SANDBOX/etc/"
export CROS_KBD_FOLLOW_IDLE_SCRIPT="$SANDBOX/usr-local/bin/kbd-follow-idle.sh"
export CROS_EC_CONTROL_BIN="$SANDBOX/bin-ec/c640-ec-control"
export CROS_BATTERY_LIMIT_UNIT_FILE="$SANDBOX/etc/systemd/system/c640-battery-limit.service"
export LOG_FILE="$SANDBOX/test.log"
export SANDBOX
mkdir -p "$SANDBOX/bin" "$SANDBOX/bin-ec" "$SANDBOX/backups" "$SANDBOX/manifest"

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$SANDBOX/sudo.log"
if [ "${STUB_FAIL_CLEAR:-}" = 1 ]; then
    case "${3:-}" in
        *"mp, comp, user, svc_name, t1, t2 ="*)
            echo "injected failure before clearing deploy_pending" >&2
            exit 1 ;;
    esac
fi
target_user=""
while [ $# -gt 0 ]; do
    case "$1" in
        -n | -E | -H) shift ;;
        -u) target_user="$2"; shift 2 ;;
        --user) target_user="$2"; shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "$1"; shift ;;
        *) break ;;
    esac
done
if [ -n "$target_user" ]; then
    STUB_SUDO_USER="$target_user"
    export STUB_SUDO_USER
else
    unset STUB_SUDO_USER
fi
exec "$@"
EOF
cat > "$SANDBOX/bin/systemctl" << 'EOF'
#!/bin/sh
printf 'systemctl user=%s XDG_RUNTIME_DIR=%s %s\n' "${STUB_SUDO_USER:-}" "${XDG_RUNTIME_DIR:-}" "$*" >> "$SANDBOX/systemctl.log"
user_mode=0
for a in "$@"; do
    [ "$a" = "--user" ] && user_mode=1
done
if [ "$user_mode" = "1" ] && [ -e "$SANDBOX/bus-down" ]; then
    echo "Failed to connect to user scope bus via local transport: No such file or directory" >&2
    exit 1
fi
if [ "$user_mode" = "1" ]; then
    # Poison default (M2): a --user call that did not arrive via
    # production `sudo -u <user>` has no STUB_SUDO_USER and must not
    # fall back to alice state — it lands in state/poison-no-sudo so
    # dropping the sudo -u prefix breaks the alice-state scenarios.
    user_key="${STUB_SUDO_USER:-poison-no-sudo}"
else
    user_key="system"
fi
state_dir="$SANDBOX/state/$user_key"
verb=""
unit=""
for a in "$@"; do
    case "$a" in
        --user | --now | -*) ;;
        *) if [ -z "$verb" ]; then verb="$a"; elif [ -z "$unit" ]; then unit="$a"; fi ;;
    esac
done
# Per-verb injected failures (inactive by default): the argv/env log
# line above is already written, then the matching verb exits 3.
# User verbs: enable|daemon-reload|disable|start|stop|cat (etc. by
# exact verb match); system verbs: disable|daemon-reload|is-enabled
# (etc. by exact verb match). Verb extraction above skips --user and
# -* flags, so e.g. `systemctl --user enable --now <unit>` is verb
# enable and `systemctl disable --now <unit>` is verb disable.
if [ "$user_mode" = "1" ]; then
    if [ -n "${STUB_FAIL_USER_VERB:-}" ] && [ "$verb" = "$STUB_FAIL_USER_VERB" ]; then
        echo "stub systemctl: injected failure for user verb $verb" >&2
        exit 3
    fi
elif [ -n "${STUB_FAIL_SYSTEM_VERB:-}" ] && [ "$verb" = "$STUB_FAIL_SYSTEM_VERB" ]; then
    echo "stub systemctl: injected failure for system verb $verb" >&2
    exit 3
fi
case "$verb" in
    cat)
        if [ "$user_mode" = "1" ]; then
            if [ -e "$SANDBOX/home/$user_key/.config/systemd/user/$unit" ]; then
                exit 0
            fi
            echo "No files found for $unit." >&2
            exit 1
        fi
        exit 0
        ;;
    show)
        if [ "$user_mode" = 0 ] && [ -n "${STUB_ABSENCE_RC:-}" ]; then
            echo not-found
            exit "$STUB_ABSENCE_RC"
        fi
        if [ "$user_mode" = 0 ]; then
            state=disabled
            active=inactive
            load=loaded
            [ -e "$state_dir/enabled" ] && state=enabled
            [ -e "$state_dir/active" ] && active=active
            if [ ! -e "$CROS_BATTERY_LIMIT_UNIT_FILE" ] && [ "$state:$active" = disabled:inactive ]; then
                load=not-found
                state=""
            fi
            printf 'LoadState=%s\nActiveState=%s\nUnitFileState=%s\nInvocationID=012345678901234567890123456789ab\n' "$load" "$active" "$state"
            exit 0
        fi
        if [ "$user_mode" = "1" ] && [ ! -e "$SANDBOX/home/$user_key/.config/systemd/user/$unit" ]; then
            echo not-found
        else
            echo loaded
        fi
        ;;
    is-enabled)
        if [ "${STUB_IS_ENABLED_OUTPUT+x}" = "x" ]; then
            printf '%s\n' "${STUB_IS_ENABLED_OUTPUT}"
            exit "${STUB_IS_ENABLED_RC:-0}"
        fi
        if [ -f "$state_dir/enabled" ]; then
            echo "enabled"
            exit 0
        fi
        echo "disabled"
        exit 1
        ;;
    is-active)
        if [ "$user_mode" = 0 ] && [ "${STUB_ACTIVITY_ABSENT:-0}" = 1 ]; then
            echo inactive
            exit 4
        fi
        if [ -f "$state_dir/active" ]; then
            echo "active"
            exit 0
        fi
        echo "inactive"
        exit 3
        ;;
    enable)
        mkdir -p "$state_dir"
        : > "$state_dir/enabled"
        case " $* " in *" --now "*) : > "$state_dir/active" ;; esac
        ;;
    disable) rm -f "$state_dir/enabled" ;;
    start) mkdir -p "$state_dir"; : > "$state_dir/active" ;;
    stop) rm -f "$state_dir/active" ;;
    *) exit 0 ;;
esac
EOF
cat > "$SANDBOX/bin/getent" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "passwd" ]; then
    case "${STUB_HOME:-}" in
        trailing) echo "alice:x:1000:1000::$SANDBOX/home/alice///:"; exit 0 ;;
        slow) sleep 7 ;;
        mismatch) echo "alice:x:1000:1000::$SANDBOX/home:"; exit 0 ;;
    esac
    case "${2:-}" in
        alice) printf 'alice:x:1000:1000::%s/home/alice:\n' "$SANDBOX"; exit 0 ;;
        root) printf 'root:x:0:0::%s/home/root:\n' "$SANDBOX"; exit 0 ;;
        *) exit 2 ;;
    esac
fi
for real_getent in /usr/bin/getent /bin/getent; do
    if [ -x "$real_getent" ]; then
        exec "$real_getent" "$@"
    fi
done
exit 1
EOF
cat > "$SANDBOX/bin/id" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/id.log"
if [ "${1:-}" = "-un" ]; then
    printf '%s\n' "${STUB_ID_UN:-alice}"; exit 0
fi
if [ "${1:-}" = "-u" ]; then
    case "${2:-}" in
        alice)
            # Real uid when a real alice exists, else fake 1000: keep
            # stub, pwd and any uid-derived asserts in agreement.
            for real_id in /usr/bin/id /bin/id; do
                if [ -x "$real_id" ] && "$real_id" -u alice > /dev/null 2>&1; then
                    exec "$real_id" "$@"
                fi
            done
            echo 1000; exit 0 ;;
        root) echo 0; exit 0 ;;
    esac
fi
for real_id in /usr/bin/id /bin/id; do
    if [ -x "$real_id" ]; then
        exec "$real_id" "$@"
    fi
done
exit 1
EOF
cat > "$CROS_EC_CONTROL_BIN" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/ec-control.log"
if [ "${STUB_EC_CONTROL_FAIL:-0}" = "1" ]; then
    exit 1
fi
exit 0
EOF
chmod +x "$SANDBOX/bin/sudo" "$SANDBOX/bin/systemctl" "$SANDBOX/bin/getent" \
    "$SANDBOX/bin/id" "$CROS_EC_CONTROL_BIN"
cp "$CROS_EC_CONTROL_BIN" "$SANDBOX/controller-stub"
export PATH="$SANDBOX/bin:$PATH"

# shellcheck source=../ec/install-ec.sh
source "$INSTALLER"
set +e

log_info() { :; }
log_success() { :; }
log_section() { :; }
ERROR_LOG="$SANDBOX/error.log"
log_error() { printf 'ERROR: %s\n' "$*" >> "$ERROR_LOG"; }
WARN_LOG="$SANDBOX/warn.log"
log_warn() { printf '%s\n' "$*" >> "$WARN_LOG"; }
DRYRUN_LOG="$SANDBOX/dryrun.log"
log_dryrun() { printf '%s\n' "$*" >> "$DRYRUN_LOG"; }

# Fake real user (alice normally; root in scenario 5). Home resolution
# goes through the getent stub above.
FAKE_USER="alice"
get_real_user() { printf '%s\n' "$FAKE_USER"; }

UNIT_NAME="kbd-backlight-follow-idle.service"
ALICE_UNIT="$SANDBOX/home/alice/.config/systemd/user/$UNIT_NAME"
ROOT_UNIT="$SANDBOX/home/root/.config/systemd/user/$UNIT_NAME"
SCRIPT_DST="$SANDBOX/usr-local/bin/kbd-follow-idle.sh"

reset_sandbox() {
    rm -rf "${SANDBOX:?}/backups" "${SANDBOX:?}/manifest" "${SANDBOX:?}/home" \
        "${SANDBOX:?}/usr-local" "${SANDBOX:?}/etc" "${SANDBOX:?}/state"
    mkdir -p "$SANDBOX/backups" "$SANDBOX/manifest" "$SANDBOX/usr-local/bin" \
        "$SANDBOX/etc/systemd/system" "$SANDBOX/state/alice" "$SANDBOX/state/system" \
        "$SANDBOX/state/root" "$SANDBOX/state/poison-no-sudo" "$SANDBOX/home/alice"
    rm -f "$SANDBOX/bus-down"
    unset STUB_FAIL_USER_VERB STUB_FAIL_SYSTEM_VERB STUB_EC_CONTROL_FAIL STUB_SUDO_USER STUB_IS_ENABLED_OUTPUT STUB_IS_ENABLED_RC
    CROS_EC_CONTROL_BIN="$SANDBOX/bin-ec/c640-ec-control"
    export CROS_EC_CONTROL_BIN
    cp "$SANDBOX/controller-stub" "$CROS_EC_CONTROL_BIN"
    : > "$SANDBOX/systemctl.log"
    : > "$SANDBOX/sudo.log"
    : > "$SANDBOX/id.log"
    : > "$SANDBOX/ec-control.log"
    : > "$ERROR_LOG"
    : > "$WARN_LOG"
    : > "$DRYRUN_LOG"
    FAKE_USER="alice"
    STUB_ID_UN="alice"
    export STUB_ID_UN
    DRY_RUN=0
}

manifest_field() {
    # $1=target $2=field; prints the value, NORECORD, or <absent>
    python3 -c '
import json, os, sys
mp, target, field = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(mp):
    print("NORECORD")
    raise SystemExit
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        print(r[field] if field in r else "<absent>")
        raise SystemExit
print("NORECORD")
' "$SANDBOX/manifest/install-manifest.json" "$1" "$2"
}

manifest_services() {
    python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", []), sort_keys=True))' \
        "$SANDBOX/manifest/install-manifest.json" 2> /dev/null || echo "[]"
}

# ---------------------------------------------------------------------------
# Scenario 1: no opt-in + pre-existing sentinel unit/script/enabled
# state -> uninstall leaves everything untouched (no --user calls, no
# rm, no battery-full/fan-auto)
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'SENTINEL-UNIT\n' > "$ALICE_UNIT"
printf 'SENTINEL-SCRIPT\n' > "$SCRIPT_DST"
: > "$SANDBOX/state/alice/enabled"
: > "$SANDBOX/state/alice/active"

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall1.out" 2>&1
rc=$?
assert_eq 1 "$rc" "S1: missing manifest with a present utility reports partial removal"
assert_contains "cannot prove ownership" "$ERROR_LOG" "S1: explains why no utility is removed"
if cmp -s "$SANDBOX/controller-stub" "$CROS_EC_CONTROL_BIN"; then ok; else fail "S1: untracked utility changed"; fi
assert_eq "SENTINEL-UNIT" "$(cat "$ALICE_UNIT")" "S1: untracked pre-existing user unit untouched"
assert_eq "SENTINEL-SCRIPT" "$(cat "$SCRIPT_DST")" "S1: untracked pre-existing script untouched"
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S1: pre-existing enabled state untouched"; fi
if [ -e "$SANDBOX/state/alice/active" ]; then ok; else fail "S1: pre-existing active state untouched"; fi
assert_not_contains "--user" "$SANDBOX/systemctl.log" "S1: uninstall makes no --user calls"
if grep -Eq ' (disable|stop|start|enable|restart) .*c640-battery-limit' "$SANDBOX/systemctl.log"; then
    fail "S1: untracked battery policy changed"
else
    ok
fi
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S1: no battery-full/fan-auto when battery-limit untracked"

# ---------------------------------------------------------------------------
# Scenario 2: opt-in over a pre-existing unit (custom content,
# enabled+active) -> uninstall restores content byte-identical and
# enabled state, and restores the pre-existing script
# ---------------------------------------------------------------------------
reset_sandbox
# Expected alice uid from the stub id (real uid when a real alice
# exists, else fake 1000), mirroring tests/rollback-test.sh. S2 has
# no id.log assert, so the extra stub id.log entry is harmless.
alice_uid="$(id -u alice)"
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'ORIGINAL-UNIT\n' > "$ALICE_UNIT"
printf 'ORIGINAL-SCRIPT\n' > "$SCRIPT_DST"
cp "$ALICE_UNIT" "$SANDBOX/unit.before"
cp "$SCRIPT_DST" "$SANDBOX/script.before"
: > "$SANDBOX/state/alice/enabled"
: > "$SANDBOX/state/alice/active"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable2.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S2: opt-in enable succeeds"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then
    fail "S2: opt-in overwrites the pre-existing user unit"
else
    ok
fi
assert_eq "alice" "$(manifest_field "$ALICE_UNIT" user)" "S2: user unit record is user-scoped (alice)"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"was_enabled": true'; then ok; else fail "S2: service record captures was_enabled=true"; fi
if printf '%s' "$svc_json" | grep -qF '"was_active": true'; then ok; else fail "S2: service record captures was_active=true"; fi
if printf '%s' "$svc_json" | grep -qF '"user": "alice"'; then ok; else fail "S2: service record carries user=alice"; fi
if printf '%s' "$svc_json" | grep -qF '"required_targets"' && printf '%s' "$svc_json" | grep -qF "$SCRIPT_DST"; then ok; else fail "S2: service record includes required_targets containing script dst"; fi
assert_contains "-u alice env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$alice_uid systemctl --user enable" "$SANDBOX/sudo.log" "S2: enable uses the exact sudo -u alice env XDG_RUNTIME_DIR=/run/user/$alice_uid systemctl --user enable form"

: > "$SANDBOX/systemctl.log"
: > "$SANDBOX/sudo.log"
: > "$SANDBOX/ec-control.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall2.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S2: uninstall succeeds"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S2: pre-existing unit content restored byte-identical"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.before"; then ok; else fail "S2: pre-existing script restored byte-identical"; fi
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S2: enabled state restored"; fi
assert_contains "--user enable $UNIT_NAME" "$SANDBOX/systemctl.log" "S2: rollback re-enables via --user"
assert_contains "--user start $UNIT_NAME" "$SANDBOX/systemctl.log" "S2: rollback restarts via --user"
assert_contains "-u alice env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$alice_uid systemctl --user enable" "$SANDBOX/sudo.log" "S2: rollback re-enable uses the exact sudo -u alice env XDG_RUNTIME_DIR=/run/user/$alice_uid form"

# ---------------------------------------------------------------------------
# Scenario 3: opt-in fresh -> uninstall removes unit+script and
# disables the service
# ---------------------------------------------------------------------------
reset_sandbox

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable3.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S3: fresh opt-in succeeds"
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then ok; else fail "S3: fresh opt-in installs unit+script"; fi
if [ -f "$ALICE_UNIT" ]; then
    assert_eq "644" "$(stat -c %a "$ALICE_UNIT")" "S3: installed unit mode is 644"
else
    fail "S3: installed unit missing, cannot check mode 644"
fi
if [ -e "$SANDBOX/state/alice/enabled" ] && [ -e "$SANDBOX/state/alice/active" ]; then
    ok
else
    fail "S3: fresh opt-in enables+starts the service"
fi
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"was_enabled": false'; then ok; else fail "S3: fresh capture records was_enabled=false (known absent, not unknown)"; fi
if printf '%s' "$svc_json" | grep -qF 'state_unknown'; then fail "S3: fresh capture must not record state_unknown"; else ok; fi

: > "$SANDBOX/systemctl.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall3.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S3: uninstall succeeds"
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S3: uninstall removes the installer-created unit"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S3: uninstall removes the installer-created script"; fi
if [ -e "$SANDBOX/state/alice/enabled" ] || [ -e "$SANDBOX/state/alice/active" ]; then
    fail "S3: uninstall disables+stops the service"
else
    ok
fi
assert_contains "--user disable $UNIT_NAME" "$SANDBOX/systemctl.log" "S3: rollback disables via --user"
assert_contains "--user stop $UNIT_NAME" "$SANDBOX/systemctl.log" "S3: rollback stops via --user"

# ---------------------------------------------------------------------------
# Scenario 3b. Simulate an independently stopped and removed user
# unit. A reachable user manager must confirm the negative baseline
# before rollback can restore an original definition or retire a fresh one.
for original in yes no; do
    reset_sandbox
    if [ "$original" = yes ]; then
        mkdir -p "$(dirname "$ALICE_UNIT")"
        echo ORIGINAL-MISSING-UNIT > "$ALICE_UNIT"
        touch "$SANDBOX/state/alice/enabled" "$SANDBOX/state/alice/active"
    fi
    DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable3b.out" 2>&1
    assert_eq 0 "$?" "S3b ($original): enable succeeds"
    rm -f "$ALICE_UNIT" "$SANDBOX/state/alice/enabled" "$SANDBOX/state/alice/active"
    : > "$SANDBOX/systemctl.log"
    DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall3b.out" 2>&1
    assert_eq 0 "$?" "S3b ($original): uninstall converges after verified absence"
    assert_contains "--user show --property=LoadState" "$SANDBOX/systemctl.log" "S3b ($original): owner manager queried"
    assert_contains "[VERIFIED ABSENT]" "$SANDBOX/uninstall3b.out" "S3b ($original): absence confirmed"
    assert_eq "[]" "$(manifest_services)" "S3b ($original): service record retired"
    assert_eq NORECORD "$(manifest_field "$ALICE_UNIT" target)" "S3b ($original): file record retired"
    if [ "$original" = yes ]; then
        assert_eq ORIGINAL-MISSING-UNIT "$(cat "$ALICE_UNIT")" "S3b: original definition restored"
        assert_contains "--user enable $UNIT_NAME" "$SANDBOX/systemctl.log" "S3b: original enabled state restored"
        assert_contains "--user start $UNIT_NAME" "$SANDBOX/systemctl.log" "S3b: original running state restored"
    else
        if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S3b: fresh unit remains absent"; fi
        assert_not_contains "--user enable $UNIT_NAME" "$SANDBOX/systemctl.log" "S3b: fresh unit stays disabled"
    fi
done

# ---------------------------------------------------------------------------
# Older systemd reports no stdout from is-enabled for a missing unit.
# A manager-confirmed absence and explicit inactive result are both required.
reset_sandbox
export STUB_IS_ENABLED_OUTPUT="" STUB_IS_ENABLED_RC=1
DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/v252.out" 2>&1
assert_eq 0 "$?" "v252: confirmed absent user unit can be installed"
assert_contains '"was_enabled": false' <(manifest_services) "v252: disabled baseline recorded"
rm -f "$ALICE_UNIT" "$SANDBOX/state/alice/enabled" "$SANDBOX/state/alice/active"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/v252-rollback.out" 2>&1
assert_eq 0 "$?" "v252: confirmed absence also permits rollback"
assert_eq "[]" "$(manifest_services)" "v252: absent service record retired"
for failure in show is-active loaded masked; do
    reset_sandbox
    export STUB_IS_ENABLED_OUTPUT="" STUB_IS_ENABLED_RC=1
    case "$failure" in
        loaded)
            mkdir -p "$(dirname "$ALICE_UNIT")"
            echo ORIGINAL > "$ALICE_UNIT"
            ;;
        masked) export STUB_IS_ENABLED_OUTPUT=masked ;;
        *) export STUB_FAIL_USER_VERB="$failure" ;;
    esac
    DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/v252-$failure.out" 2>&1
    assert_eq 1 "$?" "v252 ($failure): cannot prove safe baseline"
    assert_eq NORECORD "$(manifest_field "$ALICE_UNIT" target)" "v252 ($failure): unit not deployed"
    assert_not_contains "--user enable" "$SANDBOX/systemctl.log" "v252 ($failure): service untouched"
done

# ---------------------------------------------------------------------------
# Scenario 4: dry-run uninstall touches nothing (sentinels, deployed
# content, stub state and manifest all unchanged; no --user calls)
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'ORIGINAL-UNIT\n' > "$ALICE_UNIT"
printf 'ORIGINAL-SCRIPT\n' > "$SCRIPT_DST"
: > "$SANDBOX/state/alice/enabled"
: > "$SANDBOX/state/alice/active"
DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable4.out" 2>&1
cp "$ALICE_UNIT" "$SANDBOX/unit.deployed"
cp "$SCRIPT_DST" "$SANDBOX/script.deployed"
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"
cp -a "$SANDBOX/backups" "$SANDBOX/backups.before"
: > "$SANDBOX/systemctl.log"
: > "$SANDBOX/ec-control.log"

DRY_RUN=1 uninstall_ec_tools > "$SANDBOX/uninstall4.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S4: dry-run uninstall succeeds as a preview"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.deployed"; then ok; else fail "S4: dry-run leaves the deployed unit untouched"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.deployed"; then ok; else fail "S4: dry-run leaves the deployed script untouched"; fi
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S4: dry-run leaves stub service state unchanged"; fi
if cmp -s "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"; then
    ok
else
    fail "S4: dry-run leaves the manifest unchanged"
fi
assert_eq "" "$(cat "$SANDBOX/systemctl.log")" "S4: dry-run makes no systemctl calls (no --user)"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S4: dry-run runs no battery-full (ec-control log untouched)"
if diff -r -q "$SANDBOX/backups.before" "$SANDBOX/backups" > /dev/null 2>&1; then
    ok
else
    fail "S4: dry-run leaves backup files byte-unchanged"
fi
DRY_RUN=0

# ---------------------------------------------------------------------------
# Scenario 5: root invocation (real_user=root) -> uninstall leaves an
# untracked /root user unit untouched
# ---------------------------------------------------------------------------
reset_sandbox
FAKE_USER="root"
mkdir -p "$(dirname "$ROOT_UNIT")"
printf 'SENTINEL-ROOT-UNIT\n' > "$ROOT_UNIT"
: > "$SANDBOX/state/root/enabled"

rm "$CROS_EC_CONTROL_BIN"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall5.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S5: root uninstall succeeds"
assert_eq "SENTINEL-ROOT-UNIT" "$(cat "$ROOT_UNIT")" "S5: untracked root unit untouched"
assert_not_contains "--user" "$SANDBOX/systemctl.log" "S5: root uninstall makes no --user calls"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S5: root uninstall runs no EC reset"

# ---------------------------------------------------------------------------
# Scenario 5b: generic rollback skips an out-of-scope system file with
# no service record. EC uninstall must report the retained ownership.
# ---------------------------------------------------------------------------
reset_sandbox
held_target="$SANDBOX/retained-ec-file"
printf 'ORIGINAL\n' > "$held_target"
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","was_existing":false}],"services":[],"groups":[]}' \
    "$held_target" > "$SANDBOX/manifest/install-manifest.json"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall5b.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S5b: retained EC ownership fails uninstall"
assert_contains "Unresolved ec file records remain" "$ERROR_LOG" "S5b: ownership check reports incomplete rollback"
assert_eq "ec" "$(manifest_field "$held_target" component)" "S5b: record kept for retry"
assert_eq "ORIGINAL" "$(cat "$held_target")" "S5b: skipped system target untouched"

# ---------------------------------------------------------------------------
# Scenario 6: battery-full gating (E6) — tracked and currently
# enabled battery-limit unit file -> battery-full runs
# and the owned utility also restores fan-auto. Disable precedes
# the final (last) system daemon-reload
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""},{"target":"%s","component":"ec","was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" "$CROS_EC_CONTROL_BIN" > "$SANDBOX/manifest/install-manifest.json"
: > "$SANDBOX/state/system/enabled"

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall6.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S6: uninstall with tracked battery-limit succeeds"
assert_contains "battery-full" "$SANDBOX/ec-control.log" "S6: tracked battery-limit runs battery-full"
assert_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S6: tracked battery service is disabled before rollback"
assert_contains "fan-auto" "$SANDBOX/ec-control.log" "S6: tracked utility restores fan mode"
assert_before_last "disable --now c640-battery-limit.service" "daemon-reload" "$SANDBOX/systemctl.log" "S6: battery disable precedes the final (last) system daemon-reload"

# ---------------------------------------------------------------------------
# Scenario 7 (R2/P2#2): user bus unavailable at enable time -> enable
# fails closed BEFORE mutation (no unknown record, no files installed)
# with a clear remedy.
# ---------------------------------------------------------------------------
reset_sandbox
: > "$SANDBOX/bus-down"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable7.out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then ok; else fail "S7: bus-unavailable enable must return nonzero (rc=$rc)"; fi
assert_contains "Cannot reliably capture" "$ERROR_LOG" "S7: enable failure reports unreliable capture"
assert_contains "refusing to mutate service state" "$ERROR_LOG" "S7: enable failure is fail-closed"
assert_contains "show-environment" "$SANDBOX/systemctl.log" "S7: capture probes the user bus via show-environment"
if [ ! -e "$ALICE_UNIT" ] && [ ! -e "$SCRIPT_DST" ]; then
    ok
else
    fail "S7: bus-down attempt must not install unit/script before capture is known"
fi
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"state_unknown"'; then fail "S7: bus-unavailable capture must not record state_unknown"; else ok; fi
if printf '%s' "$svc_json" | grep -qF '"kbd-backlight-follow-idle.service"'; then fail "S7: bus-unavailable capture must not record service record"; else ok; fi

# ---------------------------------------------------------------------------
# Scenario 8: explicit opt-in with resolved user root -> fails rc=1,
# creates nothing. FAKE_USER and STUB_ID_UN agree on root, so this
# simulates resolved-user=root on whichever preference branch the
# runner's EUID selects (the id -un stub when EUID!=0, the
# get_real_user stub when EUID=0) — it does not diverge the seams.
# ---------------------------------------------------------------------------
reset_sandbox
FAKE_USER="root"
STUB_ID_UN="root"
export STUB_ID_UN

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable8.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S8: explicit enable as root fails rc=1"
assert_contains "non-root" "$ERROR_LOG" "S8: root enable reports the non-root requirement"
if [ ! -e "$ROOT_UNIT" ]; then ok; else fail "S8: root enable creates no user unit"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S8: root enable creates no helper script"; fi

# ---------------------------------------------------------------------------
# Scenario 9: explicit opt-in with an invalid username -> fails rc=1
# before any id -u/getent probe of that name, creates nothing
# ---------------------------------------------------------------------------
reset_sandbox
FAKE_USER="bad user"
STUB_ID_UN="bad user"
export STUB_ID_UN

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable9.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S9: explicit enable with invalid username fails rc=1"
assert_contains "Invalid username" "$ERROR_LOG" "S9: invalid username is reported"
assert_not_contains "-u bad user" "$SANDBOX/id.log" "S9: invalid username rejected before the id -u probe"
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S9: invalid-username enable creates no user unit"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S9: invalid-username enable creates no helper script"; fi

# ---------------------------------------------------------------------------
for fault in slow mismatch; do
    reset_sandbox
    STUB_HOME="$fault" DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/home.out" 2>&1
    assert_eq "1" "$?" "S9: reject $fault home lookup"
    if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S9: $fault home deployed script"; fi
done

reset_sandbox
STUB_HOME=trailing DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/home.out" 2>&1
assert_eq 0 "$?" "S9: accept trailing slashes on user home"
assert_eq "$ALICE_UNIT" "$(manifest_field "$ALICE_UNIT" target)" "S9: record normalized user unit"

# Scenario 10a: divergent seams, non-root runner preference — EUID!=0
# selects `id -un` (alice) over get_real_user (root), so the enable
# succeeds for alice. Pins the EUID!=0 preference: always using
# get_real_user would resolve root and fail rc=1. Assumes a non-root
# runner (as in the CI lint job); under EUID=0 the installer uses
# get_real_user by design and the EUID=0 branch stays inspect-only
# under this suite.
# ---------------------------------------------------------------------------
reset_sandbox
FAKE_USER="root"
STUB_ID_UN="alice"
export STUB_ID_UN

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable10a.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S10a: divergent seams (id -un=alice, get_real_user=root) enable succeeds for alice"
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then ok; else fail "S10a: divergent-seam enable installs unit+script for alice"; fi
if [ -e "$SANDBOX/state/alice/enabled" ] && [ -e "$SANDBOX/state/alice/active" ]; then
    ok
else
    fail "S10a: divergent-seam enable enables+starts the service for alice"
fi
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"was_enabled": false'; then ok; else fail "S10a: fresh capture records was_enabled=false (known absent, not unknown)"; fi
if printf '%s' "$svc_json" | grep -qF 'state_unknown'; then fail "S10a: fresh capture must not record state_unknown"; else ok; fi

# ---------------------------------------------------------------------------
# Scenario 10b: divergent seams, other direction — EUID!=0 selects
# `id -un` (root) over get_real_user (alice), so the enable fails
# rc=1 as root and installs nothing. Pins the preference the other
# way: always using get_real_user would enable successfully for
# alice. Same non-root-runner assumption as S10a.
# ---------------------------------------------------------------------------
reset_sandbox
FAKE_USER="alice"
STUB_ID_UN="root"
export STUB_ID_UN

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable10b.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S10b: divergent seams (id -un=root, get_real_user=alice) enable fails rc=1"
assert_contains "non-root" "$ERROR_LOG" "S10b: root-resolved enable reports the non-root requirement"
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S10b: root-resolved enable creates no user unit"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S10b: root-resolved enable creates no helper script"; fi

# ---------------------------------------------------------------------------
# Scenario 11: unit source missing from both ec/systemd/user and
# power/systemd/user -> rc=1 before any backup/install and before
# the dry-run gate (no dry-run preview, nothing installed). Hiding
# is via a sandbox copy tree: SCRIPT_DIR/ROOT_DIR are pointed at a
# tree with no unit in either location but a helper script present,
# then restored.
# ---------------------------------------------------------------------------
reset_sandbox
MISSING_UNIT_TREE="$SANDBOX/missing-unit-tree"
mkdir -p "$MISSING_UNIT_TREE/ec/systemd/user" "$MISSING_UNIT_TREE/power/systemd/user"
cp "$REPO_ROOT/power/kbd-follow-idle.sh" "$MISSING_UNIT_TREE/power/kbd-follow-idle.sh"
saved_script_dir="$SCRIPT_DIR"
saved_root_dir="$ROOT_DIR"
SCRIPT_DIR="$MISSING_UNIT_TREE/ec"
ROOT_DIR="$MISSING_UNIT_TREE"

DRY_RUN=1 enable_kbd_follow_idle > "$SANDBOX/enable11.out" 2>&1
rc=$?
SCRIPT_DIR="$saved_script_dir"
ROOT_DIR="$saved_root_dir"
DRY_RUN=0
assert_eq "1" "$rc" "S11: dry-run with missing unit source fails rc=1"
assert_contains "not found; refusing to enable kbd-follow-idle without it" "$ERROR_LOG" "S11: missing unit source is reported"
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S11: missing-unit enable installs no helper script"; fi
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S11: missing-unit enable installs no user unit"; fi
assert_eq "NORECORD" "$(manifest_field "$ALICE_UNIT" user)" "S11: missing-unit enable records no backup/manifest entry"
assert_eq "" "$(cat "$DRYRUN_LOG")" "S11: missing-unit check runs before the dry-run gate (no preview)"

# ---------------------------------------------------------------------------
# Scenario 12: enable --now fails midway (M3) over a pre-existing
# enabled+active unit -> rc=1 after daemon-reload, the remedy carries
# both conditional clauses, the known capture is recorded (not
# unknown), tracked files remain, and a clean rerun succeeds without
# changing the first-wins service record. Between the failed enable
# and the rerun the stub service state is mutated to disabled+inactive
# so a recapture on rerun would yield F/F if first-wins dedup were
# broken; the unchanged T/T record then genuinely pins first-wins.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'ORIGINAL-UNIT\n' > "$ALICE_UNIT"
printf 'ORIGINAL-SCRIPT\n' > "$SCRIPT_DST"
: > "$SANDBOX/state/alice/enabled"
: > "$SANDBOX/state/alice/active"
export STUB_FAIL_USER_VERB=enable

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable12.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S12: enable --now failure returns rc=1"
assert_before "--user daemon-reload" "--user enable --now $UNIT_NAME" "$SANDBOX/systemctl.log" "S12: daemon-reload is attempted before enable"
assert_not_contains "captured as unknown" "$ERROR_LOG" "S12: remedy does not suggest unknown capture"
assert_contains "A rerun preserves the original rollback baseline" "$ERROR_LOG" "S12: enable failure remedy states rollback restores a known capture"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"was_enabled": true'; then ok; else fail "S12: service record captures was_enabled=true despite the enable failure"; fi
if printf '%s' "$svc_json" | grep -qF '"was_active": true'; then ok; else fail "S12: service record captures was_active=true despite the enable failure"; fi
if printf '%s' "$svc_json" | grep -qF 'state_unknown'; then fail "S12: known capture must not record state_unknown"; else ok; fi
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then ok; else fail "S12: tracked unit+script remain installed after the enable failure"; fi
svc_before="$(manifest_services)"
unset STUB_FAIL_USER_VERB
# Simulate a legacy record. Rerun must restore the missing metadata.
python3 - "$MANIFEST_FILE" << 'PYTHON'
import json, sys
data = json.load(open(sys.argv[1]))
for field in ("required_targets", "enabled_state"):
    del data["services"][0][field]
with open(sys.argv[1], "w") as f:
    json.dump(data, f)
PYTHON
# Mutate stub service state to disabled+inactive: a broken dedup
# recapture on rerun would now yield F/F, so the svc_json equality
# assert below genuinely pins the first-wins T/T record.
rm -f "$SANDBOX/state/alice/enabled" "$SANDBOX/state/alice/active"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable12rerun.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S12: rerun enable succeeds after clearing the injected failure"
assert_eq "$svc_before" "$(manifest_services)" "S12: rerun leaves the first service record unchanged (first-wins)"

# ---------------------------------------------------------------------------
# Scenario 13: user daemon-reload fails -> rc=1, enable is not
# attempted afterwards, the remedy is reported, tracked files remain
# ---------------------------------------------------------------------------
reset_sandbox
export STUB_FAIL_USER_VERB=daemon-reload

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable13.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S13: user daemon-reload failure returns rc=1"
assert_contains "--user daemon-reload" "$SANDBOX/systemctl.log" "S13: user daemon-reload was attempted"
assert_not_contains "--user enable" "$SANDBOX/systemctl.log" "S13: enable is not attempted after the daemon-reload failure"
assert_contains "A rerun preserves the original rollback baseline" "$ERROR_LOG" "S13: daemon-reload failure reports the rollback remedy"
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then ok; else fail "S13: tracked unit+script remain after the daemon-reload failure"; fi

# ---------------------------------------------------------------------------
# Scenario 14 (P2#2/R2): bus-down capture fails closed BEFORE mutation
# (no unknown record, no files installed, no service mutation). A
# logged-in rerun captures a known baseline and enables; uninstall then
# removes the fresh installer-owned state cleanly.
# ---------------------------------------------------------------------------
reset_sandbox
: > "$SANDBOX/bus-down"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable14.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S14: bus-down enable fails closed rc=1"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"state_unknown"'; then fail "S14: bus-down capture must not persist state_unknown record"; else ok; fi
if printf '%s' "$svc_json" | grep -qF '"kbd-backlight-follow-idle.service"'; then fail "S14: bus-down capture must not persist service record"; else ok; fi
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S14: bus-down attempt must not install unit file"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S14: bus-down attempt must not install script"; fi
if [ ! -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S14: bus-down attempt must not enable service"; fi
assert_contains "refusing to mutate service state" "$ERROR_LOG" "S14: bus-down failure explains fail-closed reason"
# B1: capture refusal must not commit any unit file record; an intervening
# user-created unit must survive uninstall without rerun.
if [ -f "$MANIFEST_FILE" ] && python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); sys.exit(0 if any(r.get("target")==sys.argv[2] for r in m.get("records",[])) else 1)' "$MANIFEST_FILE" "$ALICE_UNIT"; then
    fail "S14: bus-down refusal must not commit unit file record"
else
    ok
fi
mkdir -p "$(dirname "$ALICE_UNIT")"
printf 'USER-CREATED-AFTER-REFUSAL\n' > "$ALICE_UNIT"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall14-refused.out" 2>&1
rc=$?
assert_eq 1 "$rc" "S14: no ownership after refused attempt"
assert_contains "cannot prove ownership" "$ERROR_LOG" "S14: missing manifest leaves EC paths intact"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S14: no hardware reset"
if cmp -s "$ALICE_UNIT" <(printf 'USER-CREATED-AFTER-REFUSAL\n'); then ok; else fail "S14: intervening user-created unit survives uninstall without rerun"; fi
rm -f "$ALICE_UNIT"

rm -f "$SANDBOX/bus-down"
DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable14rerun.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S14: rerun with the bus up succeeds"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"state_unknown"'; then fail "S14: rerun records unknown state"; else ok; fi
if printf '%s' "$svc_json" | grep -qF '"was_enabled": false'; then ok; else fail "S14: rerun captures known was_enabled=false baseline"; fi
if printf '%s' "$svc_json" | grep -qF '"was_active": false'; then ok; else fail "S14: rerun captures known was_active=false baseline"; fi
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S14: rerun leaves the stub service enabled"; fi
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then ok; else fail "S14: rerun leaves unit+script installed"; fi

: > "$SANDBOX/systemctl.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall14.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S14: uninstall after rerun succeeds"
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S14: uninstall removes fresh unit file"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S14: uninstall removes fresh script"; fi
if [ ! -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S14: uninstall leaves service disabled"; fi
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"kbd-backlight-follow-idle.service"'; then fail "S14: uninstall drops service record"; else ok; fi

# ---------------------------------------------------------------------------
# Scenario 14b (P2#2/R2): foreign pre-existing unit, bus-down attempt
# fails closed before mutation; online rerun captures known baseline and
# enables; uninstall restores original content/state.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'FOREIGN-UNIT\n' > "$ALICE_UNIT"
printf 'FOREIGN-SCRIPT\n' > "$SCRIPT_DST"
cp "$ALICE_UNIT" "$SANDBOX/unit.before"
cp "$SCRIPT_DST" "$SANDBOX/script.before"
: > "$SANDBOX/state/alice/enabled"
: > "$SANDBOX/bus-down"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable14b.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S14b: bus-down enable fails closed rc=1 for foreign unit"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"state_unknown"'; then fail "S14b: no unknown record persisted"; else ok; fi
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S14b: foreign unit unchanged on failed bus-down attempt"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.before"; then ok; else fail "S14b: foreign script unchanged on failed bus-down attempt"; fi
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S14b: foreign enabled state unchanged on failed bus-down attempt"; fi
# B1: no unit file record committed; intervening user-edited unit survives uninstall without rerun.
if [ -f "$MANIFEST_FILE" ] && python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); sys.exit(0 if any(r.get("target")==sys.argv[2] for r in m.get("records",[])) else 1)' "$MANIFEST_FILE" "$ALICE_UNIT"; then
    fail "S14b: bus-down refusal must not commit unit file record"
else
    ok
fi
printf 'INTERVENING-EDIT\n' > "$ALICE_UNIT"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall14b-refused.out" 2>&1
rc=$?
assert_eq 1 "$rc" "S14b: no ownership after refused attempt"
assert_contains "cannot prove ownership" "$ERROR_LOG" "S14b: missing manifest leaves EC paths intact"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S14b: no hardware reset"
if cmp -s "$ALICE_UNIT" <(printf 'INTERVENING-EDIT\n'); then ok; else fail "S14b: intervening user-edited unit survives uninstall without rerun"; fi
# Restore foreign baseline for rerun portion.
printf 'FOREIGN-UNIT\n' > "$ALICE_UNIT"
printf 'FOREIGN-SCRIPT\n' > "$SCRIPT_DST"

rm -f "$SANDBOX/bus-down"
DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable14brerun.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S14b: rerun with bus up succeeds for foreign unit"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"state_unknown"'; then fail "S14b: rerun records unknown"; else ok; fi
if printf '%s' "$svc_json" | grep -qF '"was_enabled": true'; then ok; else fail "S14b: rerun captures foreign was_enabled=true"; fi
if printf '%s' "$svc_json" | grep -qF '"was_active": false'; then ok; else fail "S14b: rerun captures foreign was_active=false"; fi

: > "$SANDBOX/systemctl.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall14b.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S14b: uninstall succeeds"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S14b: foreign unit content restored"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.before"; then ok; else fail "S14b: foreign script content restored"; fi
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S14b: foreign enabled state restored"; fi
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"kbd-backlight-follow-idle.service"'; then fail "S14b: uninstall drops service record"; else ok; fi

# ---------------------------------------------------------------------------
# Scenario 14c (B1): unsupported is-enabled state (static) fails closed
# before mutation/ownership recording; intervening user-created/edited
# unit survives uninstall without rerun.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'FOREIGN-STATIC-UNIT\n' > "$ALICE_UNIT"
printf 'FOREIGN-SCRIPT\n' > "$SCRIPT_DST"
cp "$ALICE_UNIT" "$SANDBOX/unit.before"
STUB_IS_ENABLED_OUTPUT="static"
STUB_IS_ENABLED_RC=0
export STUB_IS_ENABLED_OUTPUT STUB_IS_ENABLED_RC

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable14c.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S14c: static is-enabled state fails closed rc=1"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"kbd-backlight-follow-idle.service"'; then fail "S14c: static refusal must not persist service record"; else ok; fi
if [ -f "$MANIFEST_FILE" ] && python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); sys.exit(0 if any(r.get("target")==sys.argv[2] for r in m.get("records",[])) else 1)' "$MANIFEST_FILE" "$ALICE_UNIT"; then
    fail "S14c: static refusal must not commit unit file record"
else
    ok
fi
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S14c: foreign unit unchanged on static refusal"; fi
printf 'INTERVENING-EDIT-AFTER-STATIC\n' > "$ALICE_UNIT"
# Without any EC utility or unit there is no unowned system path to flag.
rm "$CROS_EC_CONTROL_BIN"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall14c-refused.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S14c: uninstall after static refusal succeeds"
if cmp -s "$ALICE_UNIT" <(printf 'INTERVENING-EDIT-AFTER-STATIC\n'); then ok; else fail "S14c: intervening user-edited unit survives uninstall without rerun"; fi
unset STUB_IS_ENABLED_OUTPUT STUB_IS_ENABLED_RC

# ---------------------------------------------------------------------------
# Scenario 14d: manifest_clear_deploy_pending is fail-closed and scoped (B2)
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$SANDBOX/manifest" "$SANDBOX/hook" "$SANDBOX/unitdir"
export MANIFEST_FILE="$SANDBOX/manifest/install-manifest.json"
HOOK_TARGET="$SANDBOX/hook/c640-ec-sleep.sh"
SRV_TARGET="$SANDBOX/unitdir/c640-battery-limit.service"
cat > "$MANIFEST_FILE" << JSON
{
  "records": [
    {"component":"ec","target":"$HOOK_TARGET","backup_path":"","was_existing":false,"deploy_pending":true},
    {"component":"ec","target":"$SRV_TARGET","backup_path":"","was_existing":false,"deploy_pending":true}
  ],
  "services": [
    {"name":"c640-battery-limit.service","component":"ec","enabled_state":"disabled","was_enabled":false,"was_active":false,"deploy_pending":true}
  ]
}
JSON

# file-only completion must not clear unrelated pending service marker
DRY_RUN=0 manifest_clear_deploy_pending "ec" "" "" "$HOOK_TARGET" "" > "$SANDBOX/s14d.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S14d: file-only clear succeeds"
hook_pending=$(
    python3 - "$MANIFEST_FILE" "$HOOK_TARGET" << 'PY'
import json,sys
m=json.load(open(sys.argv[1]))
recs=[r for r in m['records'] if r['target']==sys.argv[2]]
print('1' if recs and recs[0].get('deploy_pending') is True else '0')
PY
)
svc_pending=$(
    python3 - "$MANIFEST_FILE" << 'PY'
import json,sys
m=json.load(open(sys.argv[1]))
svcs=[s for s in m['services'] if s['name']=='c640-battery-limit.service']
print('1' if svcs and svcs[0].get('deploy_pending') is True else '0')
PY
)
assert_eq "0" "$hook_pending" "S14d: hook file pending marker cleared"
assert_eq "1" "$svc_pending" "S14d: unrelated pending service marker preserved"

# missing manifest fails closed
rm -f "$MANIFEST_FILE"
DRY_RUN=0 manifest_clear_deploy_pending "ec" "" "" "$HOOK_TARGET" "" > "$SANDBOX/s14d-missing.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S14d: missing manifest fails closed"

# injection blocks marker write and leaves pending marker
cat > "$MANIFEST_FILE" << JSON
{
  "records": [
    {"component":"ec","target":"$HOOK_TARGET","backup_path":"","was_existing":false,"deploy_pending":true}
  ],
  "services": []
}
JSON
STUB_FAIL_CLEAR=1 DRY_RUN=0 manifest_clear_deploy_pending "ec" "" "" "$HOOK_TARGET" "" > "$SANDBOX/s14d-inject.out" 2>&1
rc=$?
unset STUB_FAIL_CLEAR
assert_eq "1" "$rc" "S14d: injection fails closed"
hook_pending=$(
    python3 - "$MANIFEST_FILE" "$HOOK_TARGET" << 'PY'
import json,sys
m=json.load(open(sys.argv[1]))
recs=[r for r in m['records'] if r['target']==sys.argv[2]]
print('1' if recs and recs[0].get('deploy_pending') is True else '0')
PY
)
assert_eq "1" "$hook_pending" "S14d: injection leaves pending marker intact"

# ---------------------------------------------------------------------------
# Scenario 14e: clear-deploy-pending failure blocks enable (B2 install path)
# ---------------------------------------------------------------------------
reset_sandbox
export SUDO_USER=alice
STUB_FAIL_CLEAR=1 DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable14e.out" 2>&1
rc=$?
unset STUB_FAIL_CLEAR
assert_eq "1" "$rc" "S14e: marker-clear failure aborts install"
assert_not_contains "enable --now $UNIT_NAME" "$SANDBOX/systemctl.log" "S14e: no enable --now on clear failure"
assert_contains "injected failure before clearing deploy_pending" "$SANDBOX/enable14e.out" "S14e: reports clear failure"

# ---------------------------------------------------------------------------
# Scenario 15: mixed pre-existing state, enabled-only (M1 ec side) ->
# uninstall restores content byte-identical and re-enables + stops
# (enable+stop), never disable/start. Log truncated before uninstall
# so the negatives cover only the uninstall segment.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'ORIGINAL-UNIT\n' > "$ALICE_UNIT"
printf 'ORIGINAL-SCRIPT\n' > "$SCRIPT_DST"
cp "$ALICE_UNIT" "$SANDBOX/unit.before"
cp "$SCRIPT_DST" "$SANDBOX/script.before"
: > "$SANDBOX/state/alice/enabled"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable15.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S15: enabled-only opt-in succeeds"

: > "$SANDBOX/systemctl.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall15.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S15: enabled-only uninstall succeeds"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S15: pre-existing unit content restored byte-identical"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.before"; then ok; else fail "S15: pre-existing script restored byte-identical"; fi
assert_contains "--user enable $UNIT_NAME" "$SANDBOX/systemctl.log" "S15: rollback re-enables the was-enabled unit"
assert_contains "--user stop $UNIT_NAME" "$SANDBOX/systemctl.log" "S15: rollback stops the was-inactive unit"
assert_not_contains "--user start $UNIT_NAME" "$SANDBOX/systemctl.log" "S15: rollback does not start the was-inactive unit"

# ---------------------------------------------------------------------------
# Scenario 16: mixed pre-existing state, active-only (M1 ec side) ->
# uninstall restores content byte-identical and disables + starts
# (disable+start), never enable/stop. Log truncated before uninstall
# so the negatives cover only the uninstall segment.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$(dirname "$ALICE_UNIT")" "$(dirname "$SCRIPT_DST")"
printf 'ORIGINAL-UNIT\n' > "$ALICE_UNIT"
printf 'ORIGINAL-SCRIPT\n' > "$SCRIPT_DST"
cp "$ALICE_UNIT" "$SANDBOX/unit.before"
cp "$SCRIPT_DST" "$SANDBOX/script.before"
: > "$SANDBOX/state/alice/active"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable16.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S16: active-only opt-in succeeds"

: > "$SANDBOX/systemctl.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall16.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S16: active-only uninstall succeeds"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S16: pre-existing unit content restored byte-identical"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.before"; then ok; else fail "S16: pre-existing script restored byte-identical"; fi
assert_contains "--user disable $UNIT_NAME" "$SANDBOX/systemctl.log" "S16: rollback disables the was-disabled unit"
assert_contains "--user start $UNIT_NAME" "$SANDBOX/systemctl.log" "S16: rollback starts the was-active unit"
assert_not_contains "--user enable $UNIT_NAME" "$SANDBOX/systemctl.log" "S16: rollback does not enable the was-disabled unit"

# ---------------------------------------------------------------------------
# Scenario 17: corrupt manifest at uninstall -> rc=1 via rollback,
# tracked battery gate skipped (rc=2 path: no battery-full, no
# battery disable), aggregate error reported. The system enabled
# state is seeded (as in S19/S20) so an rc2-as-tracked mutation would
# reach the is-enabled gate and then battery-full, making the
# no-battery-full/no-disable asserts discriminate the rc=2 check.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' 'NOT-VALID-JSON{{{' > "$SANDBOX/manifest/install-manifest.json"
: > "$SANDBOX/state/system/enabled"
: > "$SANDBOX/ec-control.log"

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall17.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S17: uninstall with corrupt manifest fails rc=1"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S17: corrupt manifest skips battery-full (ec-control log empty)"
assert_not_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S17: corrupt manifest does not disable the battery service"
assert_contains "EC uninstall aborted" "$ERROR_LOG" "S17: corrupt manifest rejected before rollback"

# ---------------------------------------------------------------------------
# Scenario 18: tracked battery-limit unit file but NOT currently
# enabled (S6 setup without the enabled seed, unit file present) ->
# uninstall rc=0, quiesce the unit without using an untracked utility, rollback
# removes the tracked unit file
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$SANDBOX/manifest/install-manifest.json"
printf 'BATTERY-UNIT\n' > "$CROS_BATTERY_LIMIT_UNIT_FILE"

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall18.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S18: uninstall with tracked-but-disabled battery unit succeeds"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S18: tracked-but-disabled battery unit runs no battery-full"
assert_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S18: owned unit is quiesced before removal"
if [ ! -e "$CROS_BATTERY_LIMIT_UNIT_FILE" ]; then ok; else fail "S18: rollback removes the tracked battery unit file"; fi

# ---------------------------------------------------------------------------
# Scenario 19: tracked+enabled battery unit but the ec-control binary
# is missing. Skip hardware reset and disable the tracked unit.
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$SANDBOX/manifest/install-manifest.json"
: > "$SANDBOX/state/system/enabled"
rm "$CROS_EC_CONTROL_BIN"

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall19.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S19: uninstall succeeds when the ec-control binary is missing"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S19: missing utility cannot execute hardware restoration"
assert_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S19: battery disable is still attempted when the binary is missing"

# ---------------------------------------------------------------------------
# Scenario 20: both hardware resets fail and remain pending. Disable
# still attempted, uninstall rc=1
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""},{"target":"%s","component":"ec","was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" "$CROS_EC_CONTROL_BIN" > "$SANDBOX/manifest/install-manifest.json"
: > "$SANDBOX/state/system/enabled"
export STUB_EC_CONTROL_FAIL=1

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall20.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S20: failed hardware restoration is reported"
assert_contains "battery-full" "$SANDBOX/ec-control.log" "S20: battery-full is attempted (logged before the injected failure)"
assert_contains "Failed to restore automatic battery charging" "$ERROR_LOG" "S20: failed reset is reported"
assert_eq "battery fan" "$(manifest_pending_list)" "S20: failed hardware modes remain pending"
assert_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S20: battery disable is still attempted after the battery-full failure"

# ---------------------------------------------------------------------------
# Scenario 21: battery disable fails (injected system verb failure)
# -> fail closed and retain the file-only record for retry.
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$SANDBOX/manifest/install-manifest.json"
printf 'BATTERY-UNIT\n' > "$CROS_BATTERY_LIMIT_UNIT_FILE"
: > "$SANDBOX/state/system/enabled"
export STUB_FAIL_SYSTEM_VERB=disable

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall21.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S21: battery disable failure fails uninstall (retry state preserved)"
assert_contains "battery service disable failed" "$ERROR_LOG" "S21: battery disable failure is reported as error"
assert_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S21: battery disable is attempted (logged before the injected failure)"
if [ -e "$CROS_BATTERY_LIMIT_UNIT_FILE" ]; then ok; else fail "S21: failed stop lost unit"; fi
assert_contains "$CROS_BATTERY_LIMIT_UNIT_FILE" "$SANDBOX/manifest/install-manifest.json" "S21: retained legacy record"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S21: no reset under a running daemon"
unset STUB_FAIL_SYSTEM_VERB
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall21retry.out" 2>&1
assert_eq "0" "$?" "S21: retry completes"
if [ ! -e "$CROS_BATTERY_LIMIT_UNIT_FILE" ]; then ok; else fail "S21: retry left unit"; fi

reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":"","deploy_pending":true}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$SANDBOX/manifest/install-manifest.json"
: > "$SANDBOX/state/system/enabled"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall21pending.out" 2>&1
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S21: no battery reset for pending deployment"
assert_not_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S21: pending deployment does not control a foreign service"

# ---------------------------------------------------------------------------
# A new pending service cannot silently consume a completed legacy unit.
reset_sandbox
printf 'LEGACY\n' > "$CROS_BATTERY_LIMIT_UNIT_FILE"
touch "$SANDBOX/state/system/enabled" "$SANDBOX/state/system/active"
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","was_existing":false,"backup_path":""}],"services":[],"groups":[]}' "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$MANIFEST_FILE"
cp "$MANIFEST_FILE" "$SANDBOX/legacy.before"
manifest_add_service c640-battery-limit.service ec capture
CROS_MANIFEST_DEPLOY_PENDING=1 CROS_MANIFEST_COMMIT_CAPTURED_SERVICE=1 \
    backup_file_manifest_aware "$CROS_BATTERY_LIMIT_UNIT_FILE" ec > "$SANDBOX/mixed.out" 2>&1
assert_eq 1 "$?" "legacy completed record rejects pending service"
if cmp -s "$MANIFEST_FILE" "$SANDBOX/legacy.before"; then ok; else fail "legacy manifest changed"; fi
sed -i 's/"services":\[\]/"services":[{"component":"ec","name":"c640-battery-limit.service","was_enabled":true,"was_active":true,"deploy_pending":true}]/' "$MANIFEST_FILE"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/mixed-uninstall.out" 2>&1
assert_eq 1 "$?" "mixed pending deployment needs manual reconciliation"
assert_eq LEGACY "$(cat "$CROS_BATTERY_LIMIT_UNIT_FILE")" "legacy unit retained"
assert_contains "deploy_pending" "$MANIFEST_FILE" "mixed service retained"
assert_not_contains "disable" "$SANDBOX/systemctl.log" "legacy policy untouched"

for verb in cat is-active; do
    reset_sandbox
    mkdir -p "$(dirname "$ALICE_UNIT")"
    echo ORIGINAL > "$ALICE_UNIT"
    STUB_FAIL_USER_VERB="$verb" DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/ambiguous.out" 2>&1
    assert_eq 1 "$?" "$verb failure refuses capture despite reachable bus"
    assert_eq ORIGINAL "$(cat "$ALICE_UNIT")" "$verb failure preserves unit"
    assert_eq NORECORD "$(manifest_field "$ALICE_UNIT" target)" "$verb failure creates no unit record"
done

# A failed manager query may leave partial stdout behind.
reset_sandbox
STUB_FAIL_SYSTEM_VERB=cat STUB_IS_ENABLED_OUTPUT='' STUB_IS_ENABLED_RC=1 STUB_ABSENCE_RC=1 manifest_add_service c640-battery-limit.service ec capture > "$SANDBOX/failed-show.out" 2>&1
assert_eq 1 "$?" "failed LoadState with not-found output cannot establish absence"
assert_eq "[]" "$(manifest_services)" "failed LoadState leaves no baseline"
STUB_FAIL_SYSTEM_VERB=cat STUB_IS_ENABLED_OUTPUT='' STUB_IS_ENABLED_RC=1 STUB_ABSENCE_RC=0 manifest_add_service c640-battery-limit.service ec capture > "$SANDBOX/absent.out" 2>&1
assert_eq 0 "$?" "successful LoadState confirms absence"
assert_eq 0 "$CROS_CAPTURED_SVC_WAS_ENABLED" "verified absent service was disabled"
assert_eq 0 "$CROS_CAPTURED_SVC_WAS_ACTIVE" "verified absent service was inactive"

# systemd v252 can return rc=1 with empty stdout for an absent unit.
for load_rc in 0 1; do
    STUB_FAIL_SYSTEM_VERB=cat STUB_ABSENCE_RC="$load_rc" STUB_IS_ENABLED_OUTPUT="" STUB_IS_ENABLED_RC=1 \
        manifest_add_service c640-battery-limit.service ec capture > "$SANDBOX/empty.out" 2>&1
    assert_eq "$load_rc" "$?" "empty is-enabled requires successful LoadState verification (rc=$load_rc)"
done
for conflict in active enabled unknown; do
    reset_sandbox
    mkdir -p "$SANDBOX/state/system"
    if [ "$conflict" = unknown ]; then
        export STUB_IS_ENABLED_OUTPUT=disabled STUB_IS_ENABLED_RC=124
    else
        : > "$SANDBOX/state/system/$conflict"
    fi
    STUB_FAIL_SYSTEM_VERB=cat STUB_ABSENCE_RC=0 manifest_add_service c640-battery-limit.service ec > "$SANDBOX/conflict.out" 2>&1
    assert_eq 1 "$?" "missing definition with $conflict state refuses capture"
    assert_eq "[]" "$(manifest_services)" "$conflict leaves no service ownership"
done
reset_sandbox
STUB_IS_ENABLED_OUTPUT=enabled STUB_IS_ENABLED_RC=1 manifest_add_service c640-battery-limit.service ec > "$SANDBOX/conflict.out" 2>&1
assert_eq 1 "$?" "loaded definition rejects enabled token with failed status"
assert_eq "[]" "$(manifest_services)" "failed status leaves no service ownership"

# The definition vanishes between successful enablement and activity probes.
for policy in enabled disabled; do
    reset_sandbox
    if [ "$policy" = enabled ]; then touch "$SANDBOX/state/system/enabled"; fi
    STUB_ACTIVITY_ABSENT=1 manifest_add_service c640-battery-limit.service ec > "$SANDBOX/vanished.out" 2>&1
    assert_eq 1 "$?" "present $policy unit rejects subsequent absent activity"
    assert_eq "[]" "$(manifest_services)" "vanished $policy unit leaves no service ownership"
done

reset_sandbox
manifest_add_service c640-battery-limit.service ec
assert_eq 0 "$?" "saved EC baseline"
cp "$MANIFEST_FILE" "$SANDBOX/ec.before"
STUB_FAIL_SYSTEM_VERB=is-enabled manifest_add_service c640-battery-limit.service ec capture > "$SANDBOX/recheck.out" 2>&1
assert_eq 1 "$?" "EC capture requires live state even on reinstall"
if cmp -s "$MANIFEST_FILE" "$SANDBOX/ec.before"; then ok; else fail "failed live check changed saved baseline"; fi

# Scenario 21b. Stop immediately after the installer has captured and
# committed an existing service, before copying or enabling anything.
reset_sandbox
echo FOREIGN-BATTERY-UNIT > "$CROS_BATTERY_LIMIT_UNIT_FILE"
touch "$SANDBOX/state/system/enabled" "$SANDBOX/state/system/active"
manifest_add_service c640-battery-limit.service ec capture
assert_eq 0 "$?" "S21b: captured live original service"
CROS_MANIFEST_DEPLOY_PENDING=1 CROS_MANIFEST_COMMIT_CAPTURED_SERVICE=1 \
    backup_file_manifest_aware "$CROS_BATTERY_LIMIT_UNIT_FILE" ec
assert_eq 0 "$?" "S21b: captured file and service pending together"
assert_contains "$CROS_EC_CONTROL_BIN" "$MANIFEST_FILE" "S21b: captured controller dependency"
assert_contains "/etc/default/c640-battery-limit" "$MANIFEST_FILE" "S21b: captured default dependency"
: > "$SANDBOX/systemctl.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall21b.out" 2>&1
assert_eq 1 "$?" "S21b: unresolved deployment requires reconciliation"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S21b: no battery reset"
assert_not_contains "disable" "$SANDBOX/systemctl.log" "S21b: no disable"
assert_not_contains "stop" "$SANDBOX/systemctl.log" "S21b: no stop"
assert_eq FOREIGN-BATTERY-UNIT "$(cat "$CROS_BATTERY_LIMIT_UNIT_FILE")" "S21b: original file unchanged"
assert_eq True "$(manifest_field "$CROS_BATTERY_LIMIT_UNIT_FILE" deploy_pending)" "S21b: pending file retained"
assert_contains '"was_active": true' "$MANIFEST_FILE" "S21b: original running state retained"
assert_contains '"was_enabled": true' "$MANIFEST_FILE" "S21b: original enabled state retained"

# ---------------------------------------------------------------------------
# Scenario 21c. Older captures omit required_targets. A failed system
# stop must keep both runtime files. Once stopped, resume only after the
# last missing original has been recovered.
reset_sandbox
export CROS_EC_BATTERY_DEFAULT="$SANDBOX/etc/c640-battery-limit"
export CROS_EC_CONTROL_BIN="$SANDBOX/usr-local/bin/c640-ec-control"
printf 'DEPLOYED\n' > "$CROS_EC_BATTERY_DEFAULT"
printf 'DEPLOYED\n' > "$CROS_EC_CONTROL_BIN"
cat > "$MANIFEST_FILE" << EOF
{"records":[
 {"component":"ec","target":"$CROS_EC_BATTERY_DEFAULT","was_existing":true,"backup_path":"$SANDBOX/backups/default"},
 {"component":"ec","target":"$CROS_EC_CONTROL_BIN","was_existing":true,"backup_path":"$SANDBOX/backups/helper"}
],"services":[{"name":"c640-battery-limit.service","component":"ec","was_active":true,"was_enabled":true}],"groups":[]}
EOF
printf 'ORIGINAL\n' > "$SANDBOX/backups/helper"
STUB_FAIL_SYSTEM_VERB=stop rollback_component all > "$SANDBOX/failed-stop.out" 2>&1
assert_eq 1 "$?" "S21c: all rollback reports battery stop failure"
assert_eq DEPLOYED "$(cat "$CROS_EC_CONTROL_BIN")" "S21c: stop failure keeps controller"
assert_contains "$CROS_EC_BATTERY_DEFAULT: required by a pending service" "$SANDBOX/failed-stop.out" "S21c: stop failure holds defaults"
rollback_component ec > "$SANDBOX/missing-default.out" 2>&1
assert_eq 1 "$?" "S21c: missing original default blocks restart"
assert_eq ORIGINAL "$(cat "$CROS_EC_CONTROL_BIN")" "S21c: controller restored after teardown"
assert_contains "needs_reload" "$MANIFEST_FILE" "S21c: active service baseline kept for retry"
assert_not_contains "start c640-battery-limit.service" "$SANDBOX/systemctl.log" "S21c: no start with missing default"
assert_not_contains "enable c640-battery-limit.service" "$SANDBOX/systemctl.log" "S21c: no enable with missing default"
printf 'ORIGINAL\n' > "$SANDBOX/backups/default"
rollback_component ec > "$SANDBOX/recovered-default.out" 2>&1
assert_eq 0 "$?" "S21c: retry after recovering default succeeds"
assert_eq ORIGINAL "$(cat "$CROS_EC_BATTERY_DEFAULT")" "S21c: original default restored"
assert_contains "start c640-battery-limit.service" "$SANDBOX/systemctl.log" "S21c: original running state restored"
assert_eq "[]" "$(manifest_services)" "S21c: completed service record released"
unset CROS_EC_BATTERY_DEFAULT

# ---------------------------------------------------------------------------
# Scenario 22: system daemon-reload failure aggregation. Happy
# uninstall + reload failure -> rc=1 despite rollback success (the
# tracked unit is removed). Corrupt manifest (rollback fails) +
# reload failure -> rc=1 and the aggregate rollback-failed error is
# still reported (set -e masking regression pin).
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$SANDBOX/manifest/install-manifest.json"
printf 'BATTERY-UNIT\n' > "$CROS_BATTERY_LIMIT_UNIT_FILE"
: > "$SANDBOX/state/system/enabled"
export STUB_FAIL_SYSTEM_VERB=daemon-reload

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall22.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S22: system daemon-reload failure makes uninstall rc=1 despite rollback success"
assert_contains "Failed to reload systemd during EC uninstall" "$WARN_LOG" "S22: daemon-reload failure warns (captured into rc, not masked)"
assert_contains "EC utilities partially removed" "$ERROR_LOG" "S22: daemon-reload failure surfaces in the aggregate error"
if [ ! -e "$CROS_BATTERY_LIMIT_UNIT_FILE" ]; then ok; else fail "S22: rollback removed the tracked battery unit before the daemon-reload failure"; fi

reset_sandbox
printf '%s\n' 'NOT-VALID-JSON{{{' > "$SANDBOX/manifest/install-manifest.json"
export STUB_FAIL_SYSTEM_VERB=daemon-reload

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall22b.out" 2>&1
rc=$?
assert_eq "1" "$rc" "S22: corrupt manifest plus daemon-reload failure returns rc=1"
assert_not_contains "daemon-reload" "$SANDBOX/systemctl.log" "S22: invalid manifest aborts before reload"
assert_contains "EC uninstall aborted" "$ERROR_LOG" "S22: preflight failure is reported"

# ---------------------------------------------------------------------------
# Scenario 23: dry-run enable. Valid -> preview only (rc=0, nothing
# installed or recorded, no systemctl calls). Invalid username (S9
# env) under dry-run -> rc=1 before the dry-run gate, nothing created.
# ---------------------------------------------------------------------------
reset_sandbox

DRY_RUN=1 enable_kbd_follow_idle > "$SANDBOX/enable23.out" 2>&1
rc=$?
DRY_RUN=0
assert_eq "0" "$rc" "S23: valid dry-run enable succeeds as a preview"
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S23: dry-run enable installs no user unit"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S23: dry-run enable installs no helper script"; fi
assert_eq "NORECORD" "$(manifest_field "$ALICE_UNIT" user)" "S23: dry-run enable creates no manifest record"
assert_eq "" "$(cat "$SANDBOX/systemctl.log")" "S23: dry-run enable makes no systemctl calls"
assert_contains "record its service state" "$DRYRUN_LOG" "S23: dry-run enable logs the preview needle"

reset_sandbox
FAKE_USER="bad user"
STUB_ID_UN="bad user"
export STUB_ID_UN

DRY_RUN=1 enable_kbd_follow_idle > "$SANDBOX/enable23invalid.out" 2>&1
rc=$?
DRY_RUN=0
assert_eq "1" "$rc" "S23: invalid-user dry-run enable fails rc=1"
if [ ! -e "$ALICE_UNIT" ]; then ok; else fail "S23: invalid-user dry-run enable creates no user unit"; fi
if [ ! -e "$SCRIPT_DST" ]; then ok; else fail "S23: invalid-user dry-run enable creates no helper script"; fi

# ---------------------------------------------------------------------------
# S23b: Restrict PATH to the stubs so timeout is genuinely unavailable.
# A generic preview must not run unbounded identity queries.
for tool in tr sed; do ln -s "$(command -v "$tool")" "$SANDBOX/bin/$tool"; done
for preview in 0 1; do
    reset_sandbox
    PATH="$SANDBOX/bin" DRY_RUN="$preview" enable_kbd_follow_idle > "$SANDBOX/no-timeout.out" 2>&1
    rc=$?
    if [ "$preview" = 1 ]; then
        assert_eq 0 "$rc" "S23b: missing timeout allows a limited preview"
        assert_contains "Cannot verify the user or home directory" "$WARN_LOG" "S23b: preview discloses unverified identity"
        assert_contains "enable $UNIT_NAME" "$DRYRUN_LOG" "S23b: preview names the intended service"
    else
        assert_eq 1 "$rc" "S23b: missing timeout blocks installation"
        assert_contains "without the timeout command" "$ERROR_LOG" "S23b: missing dependency named"
    fi
    assert_eq "" "$(cat "$SANDBOX/id.log" "$SANDBOX/sudo.log" "$SANDBOX/systemctl.log")" "S23b: no identity lookup, sudo or manager calls"
    if [ ! -e "$ALICE_UNIT" ] && [ ! -e "$SCRIPT_DST" ] && [ ! -e "$MANIFEST_FILE" ]; then ok; else fail "S23b: missing timeout changed installation"; fi
done

# ---------------------------------------------------------------------------
# Wiring: tracking precedes overwrite; enable uses the explicit-bus
# form and is not swallowed by || true / unconditional success
# ---------------------------------------------------------------------------
assert_eq "ok" "$(
    python3 - "$INSTALLER" << 'PY'
import sys
def idx(text, needle, where):
    try:
        return text.index(needle)
    except ValueError:
        raise SystemExit(f"wiring: missing needle {needle!r} in {where} of install-ec.sh") from None
t = open(sys.argv[1]).read()
errors = []
seg = t[idx(t, "enable_kbd_follow_idle() {", "enable_kbd_follow_idle"):]
backup_at = idx(seg, 'backup_file_manifest_aware "$unit_dst" "ec" 0 "$real_user"', "enable_kbd_follow_idle")
install_at = idx(seg, 'sudo -u "$real_user" install -D -m 0644 "$src_dir/$unit_name" "$unit_dst"', "enable_kbd_follow_idle")
if not backup_at < install_at:
    errors.append("user unit backup is not before the overwrite install")
capture_at = idx(seg, 'manifest_add_service_user "$unit_name" "ec" "$real_user"', "enable_kbd_follow_idle")
if not capture_at < install_at:
    errors.append("user service capture is not before the overwrite install")
if 'env -u DBUS_SESSION_BUS_ADDRESS "XDG_RUNTIME_DIR=/run/user/$real_uid" systemctl --user' not in seg:
    errors.append("enable does not use the explicit XDG_RUNTIME_DIR user bus form")
if '"${user_systemctl[@]}" enable --now "$unit_name"' not in seg:
    errors.append("enable --now invocation missing")
for line in seg.splitlines():
    if 'enable --now' in line and '||' in line:
        errors.append("enable --now failure is swallowed: " + line.strip())
uninstall_seg = t[idx(t, "uninstall_ec_tools() {", "uninstall_ec_tools"):idx(t, 'ACTION="install"', "uninstall_ec_tools")]
if '"$executor" fan-auto' not in uninstall_seg:
    errors.append("uninstall must use the selected restoration executor")
if 'sudo -u "$real_user" systemctl --user disable' in uninstall_seg:
    errors.append("uninstall still unconditionally disables the user kbd service")
if errors:
    print("; ".join(errors), file=sys.stderr)
    sys.exit(1)
print("ok")
PY
)" "enable/uninstall wiring for #47 tracking"

assert_eq "ok" "$(
    python3 - "$INSTALLER" << 'PY'
import re, sys
def idx(text, needle, where):
    try:
        return text.index(needle)
    except ValueError:
        raise SystemExit(f"wiring: missing needle {needle!r} in {where} of install-ec.sh") from None
t = open(sys.argv[1]).read()
enable_seg = t[idx(t, "enable_battery_service() {", "enable_battery_service"):idx(t, "uninstall_ec_tools() {", "uninstall_ec_tools")]
uninstall_seg = t[idx(t, "uninstall_ec_tools() {", "uninstall_ec_tools"):idx(t, 'ACTION="install"', "uninstall_ec_tools")]
m_enable = re.search(r'srv_dst="([^"]+)"', enable_seg)
if not m_enable:
    raise SystemExit("wiring: missing needle 'srv_dst=\"<unit-file>\"' battery unit-file literal in enable_battery_service() of install-ec.sh")
if m_enable.group(1) != "$EC_BATTERY_SERVICE" or 'manifest_ec_battery_state "$EC_BATTERY_SERVICE"' not in uninstall_seg:
    raise SystemExit("battery unit must use the same path for deployment and uninstall ownership")
print("ok")
PY
)" "battery unit-file literal matches between enable_battery_service and the uninstall default"

assert_eq "identical" "$(
    if cmp -s "$REPO_ROOT/ec/systemd/user/kbd-backlight-follow-idle.service" \
        "$REPO_ROOT/power/systemd/user/kbd-backlight-follow-idle.service"; then
        echo identical
    else
        echo "differ: $REPO_ROOT/ec/systemd/user/kbd-backlight-follow-idle.service != $REPO_ROOT/power/systemd/user/kbd-backlight-follow-idle.service"
    fi
)" "unit copies $REPO_ROOT/ec/systemd/user/kbd-backlight-follow-idle.service and $REPO_ROOT/power/systemd/user/kbd-backlight-follow-idle.service are byte-identical"

echo ""
echo "ec kbd-idle tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
