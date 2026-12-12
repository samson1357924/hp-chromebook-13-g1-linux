#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/ec-kbd-idle-test.sh - Hermetic tests for EC kbd-follow-idle
# tracking (#47): the opt-in user unit/script are manifest-tracked
# (user-scoped file records + a per-user service record), uninstall
# restores/removes only tracked state via rollback_component, and an
# untracked pre-existing user unit/script is never touched. The
# battery-full EC reset is gated on the tracked battery-limit unit
# file and fan-auto is never run from uninstall.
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

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/ec-kbd-idle-test.XXXXXX")"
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
    # $1=needle $2=file $3=message
    if grep -qF -- "$1" "$2"; then
        fail "$3 (unexpected: $1)"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# Sandbox dirs + stubs. ALLOWED_PREFIXES carries the fake homes
# (ending /home/alice/ resp. /home/root/, which is how the user-scope
# check recognises a sandboxed home) plus the system-record trees.
# ---------------------------------------------------------------------------
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/home/alice/ $SANDBOX/home/root/ $SANDBOX/usr-local/ $SANDBOX/etc/"
export CROS_KBD_FOLLOW_IDLE_SCRIPT="$SANDBOX/usr-local/bin/kbd-follow-idle.sh"
export CROS_EC_CONTROL_BIN="$SANDBOX/bin-ec/c640-ec-control"
export CROS_BATTERY_LIMIT_UNIT_FILE="$SANDBOX/etc/systemd/system/c640-battery-limit.service"
export LOG_FILE="$SANDBOX/test.log"
export SANDBOX
mkdir -p "$SANDBOX/bin" "$SANDBOX/bin-ec" "$SANDBOX/backups" "$SANDBOX/manifest"

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$SANDBOX/sudo.log"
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
    user_key="${STUB_SUDO_USER:-alice}"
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
    is-enabled) [ -f "$state_dir/enabled" ] ;;
    is-active) [ -f "$state_dir/active" ] ;;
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
exit 0
EOF
chmod +x "$SANDBOX/bin/sudo" "$SANDBOX/bin/systemctl" "$SANDBOX/bin/getent" \
    "$SANDBOX/bin/id" "$CROS_EC_CONTROL_BIN"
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
        "$SANDBOX/state/root" "$SANDBOX/home/alice"
    rm -f "$SANDBOX/bus-down"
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
    python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' \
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
assert_eq "0" "$rc" "S1: uninstall without opt-in succeeds"
assert_eq "SENTINEL-UNIT" "$(cat "$ALICE_UNIT")" "S1: untracked pre-existing user unit untouched"
assert_eq "SENTINEL-SCRIPT" "$(cat "$SCRIPT_DST")" "S1: untracked pre-existing script untouched"
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S1: pre-existing enabled state untouched"; fi
assert_not_contains "--user" "$SANDBOX/systemctl.log" "S1: uninstall makes no --user calls"
assert_not_contains "c640-battery-limit" "$SANDBOX/systemctl.log" "S1: untracked battery service is not disabled"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S1: no battery-full/fan-auto when battery-limit untracked"

# ---------------------------------------------------------------------------
# Scenario 2: opt-in over a pre-existing unit (custom content,
# enabled+active) -> uninstall restores content byte-identical and
# enabled state, and restores the pre-existing script
# ---------------------------------------------------------------------------
reset_sandbox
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
if printf '%s' "$svc_json" | grep -qF '"user": "alice"'; then ok; else fail "S2: service record carries user=alice"; fi

: > "$SANDBOX/systemctl.log"
: > "$SANDBOX/ec-control.log"
DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall2.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S2: uninstall succeeds"
if cmp -s "$ALICE_UNIT" "$SANDBOX/unit.before"; then ok; else fail "S2: pre-existing unit content restored byte-identical"; fi
if cmp -s "$SCRIPT_DST" "$SANDBOX/script.before"; then ok; else fail "S2: pre-existing script restored byte-identical"; fi
if [ -e "$SANDBOX/state/alice/enabled" ]; then ok; else fail "S2: enabled state restored"; fi
assert_contains "--user enable $UNIT_NAME" "$SANDBOX/systemctl.log" "S2: rollback re-enables via --user"
assert_contains "--user start $UNIT_NAME" "$SANDBOX/systemctl.log" "S2: rollback restarts via --user"

# ---------------------------------------------------------------------------
# Scenario 3: opt-in fresh -> uninstall removes unit+script and
# disables the service
# ---------------------------------------------------------------------------
reset_sandbox

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable3.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S3: fresh opt-in succeeds"
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then ok; else fail "S3: fresh opt-in installs unit+script"; fi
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

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall5.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S5: root uninstall succeeds"
assert_eq "SENTINEL-ROOT-UNIT" "$(cat "$ROOT_UNIT")" "S5: untracked root unit untouched"
assert_not_contains "--user" "$SANDBOX/systemctl.log" "S5: root uninstall makes no --user calls"
assert_eq "" "$(cat "$SANDBOX/ec-control.log")" "S5: root uninstall runs no EC reset"

# ---------------------------------------------------------------------------
# Scenario 6: battery-full gating (E6) — tracked and currently
# enabled battery-limit unit file -> battery-full runs
# (best-effort); fan-auto never runs
# ---------------------------------------------------------------------------
reset_sandbox
printf '{"version":"2.0","records":[{"target":"%s","component":"ec","components":["ec"],"was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
    "$CROS_BATTERY_LIMIT_UNIT_FILE" > "$SANDBOX/manifest/install-manifest.json"
: > "$SANDBOX/state/system/enabled"

DRY_RUN=0 uninstall_ec_tools > "$SANDBOX/uninstall6.out" 2>&1
rc=$?
assert_eq "0" "$rc" "S6: uninstall with tracked battery-limit succeeds"
assert_contains "battery-full" "$SANDBOX/ec-control.log" "S6: tracked battery-limit runs battery-full"
assert_contains "disable --now c640-battery-limit.service" "$SANDBOX/systemctl.log" "S6: tracked battery service is disabled before rollback"
assert_not_contains "fan-auto" "$SANDBOX/ec-control.log" "S6: fan-auto is never run from uninstall"

# ---------------------------------------------------------------------------
# Scenario 7: user bus unavailable at enable time -> enable fails
# loudly with the remedy; tracked files remain so a rerun is clean
# ---------------------------------------------------------------------------
reset_sandbox
: > "$SANDBOX/bus-down"

DRY_RUN=0 enable_kbd_follow_idle > "$SANDBOX/enable7.out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then ok; else fail "S7: bus-unavailable enable must return nonzero (rc=$rc)"; fi
assert_contains "logged in" "$ERROR_LOG" "S7: enable failure reports the logged-in/user-manager remedy"
assert_contains "captured as unknown" "$ERROR_LOG" "S7: remedy states unknown-captured pre-install state remains unknown on rerun"
assert_contains "if capture succeeded, rollback will restore it" "$ERROR_LOG" "S7: remedy states a known capture is restored by rollback"
assert_contains "show-environment" "$SANDBOX/systemctl.log" "S7: capture probes the user bus via show-environment"
if [ -f "$ALICE_UNIT" ] && [ -f "$SCRIPT_DST" ]; then
    ok
else
    fail "S7: tracked files remain installed for a clean rerun"
fi
assert_eq "alice" "$(manifest_field "$ALICE_UNIT" user)" "S7: user unit was still tracked before the failed enable"
svc_json="$(manifest_services)"
if printf '%s' "$svc_json" | grep -qF '"state_unknown": true'; then ok; else fail "S7: bus-unavailable capture records state_unknown"; fi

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
# Wiring: tracking precedes overwrite; enable uses the explicit-bus
# form and is not swallowed by || true / unconditional success
# ---------------------------------------------------------------------------
assert_eq "ok" "$(
    python3 - "$INSTALLER" << 'PY'
import sys
t = open(sys.argv[1]).read()
errors = []
seg = t[t.index("enable_kbd_follow_idle() {"):]
if not seg.index('backup_file_manifest_aware "$unit_dst" "ec" 0 "$real_user"') < seg.index('sudo -u "$real_user" install -D -m 0644 "$src_dir/$unit_name" "$unit_dst"'):
    errors.append("user unit backup is not before the overwrite install")
if not seg.index('manifest_add_service_user "$unit_name" "ec" "$real_user"') < seg.index('sudo -u "$real_user" install -D -m 0644 "$src_dir/$unit_name" "$unit_dst"'):
    errors.append("user service capture is not before the overwrite install")
if 'env -u DBUS_SESSION_BUS_ADDRESS "XDG_RUNTIME_DIR=/run/user/$real_uid" systemctl --user' not in seg:
    errors.append("enable does not use the explicit XDG_RUNTIME_DIR user bus form")
if '"${user_systemctl[@]}" enable --now "$unit_name"' not in seg:
    errors.append("enable --now invocation missing")
for line in seg.splitlines():
    if 'enable --now' in line and '||' in line:
        errors.append("enable --now failure is swallowed: " + line.strip())
uninstall_seg = t[t.index("uninstall_ec_tools() {"):t.index('ACTION="install"')]
if '"$ec_control_bin" fan-auto' in uninstall_seg:
    errors.append("uninstall still runs fan-auto")
if 'sudo -u "$real_user" systemctl --user disable' in uninstall_seg:
    errors.append("uninstall still unconditionally disables the user kbd service")
if errors:
    print("; ".join(errors), file=sys.stderr)
    sys.exit(1)
print("ok")
PY
)" "enable/uninstall wiring for #47 tracking"

echo ""
echo "ec kbd-idle tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
