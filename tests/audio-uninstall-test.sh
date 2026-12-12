#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/audio-uninstall-test.sh - Hermetic tests for audio uninstall
# rollback (#48): legacy per-user WirePlumber overrides are recorded
# with a user-scoped manifest entry and restored on uninstall;
# asound.state is snapshotted before alsactl init/store mutates it
# (restored, or removed when it did not exist) and reapplied with
# alsactl restore; the pre-install wpctl default sink is snapshotted
# (first-wins sidecar) and restored on uninstall.
#
# The real installer is sourced (CLI guarded by BASH_SOURCE) and its
# functions run against a sandboxed fake home / ALSA state with stubbed
# sudo/wpctl/alsactl/systemctl, so no root, ALSA or PipeWire state is
# touched. Ownership is asserted only when running as root (the
# rollback lchown only fires for euid 0; see tests/rollback-test.sh).
#
#   bash tests/audio-uninstall-test.sh
# shellcheck disable=SC2034

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/audio/install-audio.sh"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/audio-uninstall-test.XXXXXX")"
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

assert_success() {
    if "$@"; then
        ok
    else
        fail "unexpected failure: $*"
    fi
}

assert_exact_line() {
    # $1=exact line $2=file $3=message
    if grep -qxF -- "$1" "$2" 2> /dev/null; then
        ok
    else
        fail "$3 (missing exact line: $1)"
    fi
}

assert_no_exact_line() {
    # $1=exact line $2=file $3=message
    if grep -qxF -- "$1" "$2" 2> /dev/null; then
        fail "$3 (unexpected exact line: $1)"
    else
        ok
    fi
}

assert_call_present() {
    # $1=fixed substring $2=message (searched in $CALL_LOG)
    if grep -qF -- "$1" "$CALL_LOG" 2> /dev/null; then
        ok
    else
        fail "$2 (missing call: $1)"
    fi
}

assert_no_call() {
    # $1=fixed substring $2=message (searched in $CALL_LOG)
    if grep -qF -- "$1" "$CALL_LOG" 2> /dev/null; then
        fail "$2 (unexpected call: $1)"
    else
        ok
    fi
}

call_first_line() {
    # $1=fixed substring; prints 1-based first matching CALL_LOG line
    grep -n -F -- "$1" "$CALL_LOG" 2> /dev/null | head -n 1 | cut -d: -f1
}

assert_call_before() {
    # $1=earlier substring $2=later substring $3=message (CALL_LOG order)
    local earlier later
    earlier="$(call_first_line "$1")"
    later="$(call_first_line "$2")"
    if [ -n "$earlier" ] && [ -n "$later" ] && [ "$earlier" -lt "$later" ]; then
        ok
    else
        fail "$3 (earlier '$1'@${earlier:-none} is not before later '$2'@${later:-none})"
    fi
}

assert_file_cmp() {
    # $1=expected file $2=actual file $3=message (byte-exact, cmp)
    if cmp -s "$1" "$2"; then
        ok
    else
        fail "$3 (files differ: $1 vs $2)"
    fi
}

# ---------------------------------------------------------------------------
# Sandbox dirs + stubs. ALLOWED_PREFIXES carries the fake alice home
# ($SANDBOX/home/alice/ — ends with /home/alice/, which is how the
# user-scope check recognises a sandboxed home) plus the system-record
# sandbox trees, mirroring how tests/rollback-test.sh escapes scope.
# ---------------------------------------------------------------------------
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/home/alice/ $SANDBOX/home/bob/ $SANDBOX/alsa/ $SANDBOX/etc/"
export CROS_ASOUND_STATE_FILE="$SANDBOX/alsa/asound.state"
# Hermetic per-user runtime dirs: the production seam defaults to
# /run/user, but tests point it at the sandbox so no real
# /run/user/<runner-uid> is ever consulted (alice=1000, bob=1001 below).
export CROS_RUNTIME_DIR_BASE="$SANDBOX/run-user"
export CALL_LOG="$SANDBOX/call.log"
export LOG_FILE="$SANDBOX/test.log"
mkdir -p "$SANDBOX/bin" "$SANDBOX/backups" "$SANDBOX/manifest" \
    "$CROS_RUNTIME_DIR_BASE/1000" "$CROS_RUNTIME_DIR_BASE/1001" "$CROS_RUNTIME_DIR_BASE/0"
: > "$CALL_LOG"

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
# Ordered CALL_LOG entry first (sudo-u=<user> prefix when -u present,
# plus any XDG_RUNTIME_DIR= assignment found in the argv), then
# env-switched failures, then strip sudo options and exec the real
# command as the invoker. The XDG show-environment query reaches the
# systemctl stub through this sudo stub (env ... systemctl --user
# show-environment): the systemctl stub prints the line and touches
# the show-environment marker.
sudo_user=""
sudo_user_next=0
xdg_runtime=""
orig="$*"
for arg in "$@"; do
    if [ "$sudo_user_next" = "1" ]; then
        sudo_user="$arg"
        sudo_user_next=0
        continue
    fi
    case "$arg" in
        -u | --user) sudo_user_next=1 ;;
        XDG_RUNTIME_DIR=*) xdg_runtime="${arg#XDG_RUNTIME_DIR=}" ;;
    esac
done
log_prefix=""
if [ -n "$sudo_user" ]; then
    log_prefix="sudo-u=$sudo_user "
fi
if [ -n "$xdg_runtime" ]; then
    log_prefix="${log_prefix}XDG_RUNTIME_DIR=$xdg_runtime "
fi
printf '%ssudo %s\n' "$log_prefix" "$orig" >> "$CALL_LOG"
while [ $# -gt 0 ]; do
    case "$1" in
        -n | -E | -H) shift ;;
        -u) shift 2 ;;
        --user) shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "$1"; shift ;;
        *) break ;;
    esac
done
cmd="${1:-}"
case "$cmd" in
    cp)
        if [ -n "${SUDO_CP_FAIL:-}" ]; then
            if [ "$SUDO_CP_FAIL" = "1" ]; then
                echo "stub sudo: simulated cp failure" >&2
                exit 1
            fi
            case "$orig" in
                *"$SUDO_CP_FAIL"*)
                    echo "stub sudo: simulated cp failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
    rm)
        if [ -n "${SUDO_RM_FAIL:-}" ]; then
            if [ "$SUDO_RM_FAIL" = "1" ]; then
                echo "stub sudo: simulated rm failure" >&2
                exit 1
            fi
            case "$orig" in
                *"$SUDO_RM_FAIL"*)
                    echo "stub sudo: simulated rm failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
    tee)
        if [ -n "${SUDO_TEE_FAIL:-}" ]; then
            if [ "$SUDO_TEE_FAIL" = "1" ]; then
                echo "stub sudo: simulated tee failure" >&2
                exit 1
            fi
            case "$orig" in
                *"$SUDO_TEE_FAIL"*)
                    echo "stub sudo: simulated tee failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
    python3)
        if [ -n "${MANIFEST_PY_FAIL:-}" ]; then
            case "$orig" in
                *install-manifest.json*)
                    echo "stub sudo: simulated manifest python3 failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
esac
exec "$@"
EOF
cat > "$SANDBOX/bin/systemctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/systemctl.log"
printf 'systemctl %s\n' "$*" >> "$CALL_LOG"
show_environment=0
for arg in "$@"; do
    if [ "$arg" = "show-environment" ]; then
        show_environment=1
        : > "$SANDBOX/show-environment-queried"
        break
    fi
done
if [ "${SYSTEMCTL_FAIL:-}" = "1" ]; then
    exit 1
fi
if [ "$show_environment" = "1" ] && [ -n "${TEST_XDG_CONFIG_HOME:-}" ]; then
    printf 'XDG_CONFIG_HOME=%s\n' "$TEST_XDG_CONFIG_HOME"
fi
exit 0
EOF
cat > "$SANDBOX/bin/alsactl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/alsactl.log"
printf 'alsactl %s\n' "$*" >> "$CALL_LOG"
if [ "${ALSACTL_FAIL:-}" = "1" ]; then
    exit 1
fi
exit 0
EOF
cat > "$SANDBOX/bin/amixer" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/amixer.log"
printf 'amixer %s\n' "$*" >> "$CALL_LOG"
exit 0
EOF
cat > "$SANDBOX/bin/sleep" << 'EOF'
#!/bin/sh
printf 'sleep %s\n' "$*" >> "$CALL_LOG"
exit 0
EOF
cat > "$SANDBOX/bin/wpctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/wpctl.log"
printf 'wpctl XDG_RUNTIME_DIR=%s %s\n' "${XDG_RUNTIME_DIR:-}" "$*" >> "$CALL_LOG"
if [ "${1:-}" = "status" ] && [ "${WPCTL_STATUS_EMPTY:-}" = "1" ]; then
    exit 0
fi
if [ "${1:-}" = "status" ] && [ "${WPCTL_STATUS_FAIL:-}" = "1" ]; then
    exit 1
fi
case "$1" in
    status)
        # Tests may point the stub at renumbered status output via
        # wpctl-status.txt (friendly) / wpctl-status-n.txt (node
        # names) to simulate a new WirePlumber session.
        if [ "${2:-}" = "-n" ] && [ -f "$SANDBOX/wpctl-status-n.txt" ]; then
            cat "$SANDBOX/wpctl-status-n.txt"
        elif [ -f "$SANDBOX/wpctl-status.txt" ]; then
            cat "$SANDBOX/wpctl-status.txt"
        else
            printf '%s\n' \
                'Audio' \
                ' ├─ Sinks:' \
                ' │  *   41. Built-in Audio Analog Stereo [vol: 0.40]' \
                ' │      45. SSM4567 HiFi [vol: 0.70]' \
                ' ├─ Sources:' \
                ' │  *   46. Built-in Audio Mic [vol: 0.50]'
        fi
        ;;
esac
if [ "${1:-}" = "set-default" ] && [ "${WPCTL_FAIL_SET_DEFAULT:-}" = "1" ]; then
    exit 1
fi
exit 0
EOF
chmod +x "$SANDBOX/bin/sudo" \
    "$SANDBOX/bin/systemctl" "$SANDBOX/bin/alsactl" "$SANDBOX/bin/wpctl" \
    "$SANDBOX/bin/amixer" "$SANDBOX/bin/sleep"
export SANDBOX
export PATH="$SANDBOX/bin:$PATH"

# shellcheck source=../audio/install-audio.sh
source "$INSTALLER"
set +e

log_info() { :; }
log_success() { :; }
log_error() { echo "ERROR: $*" >&2; }
WARN_LOG="$SANDBOX/warn.log"
log_warn() { printf '%s\n' "$*" >> "$WARN_LOG"; }
DRYRUN_LOG="$SANDBOX/dryrun.log"
log_dryrun() { printf '%s\n' "$*" >> "$DRYRUN_LOG"; }

# Fake real users "alice"/"bob" whose homes are inside the sandbox.
# getent is a shell function here, so deploy_wireplumber's passwd
# lookup resolves to the fake homes without touching real accounts.
# Scenarios override the effective real user via TEST_REAL_USER
# (unset = alice; set-but-empty stays empty for the root/empty skip
# scenarios, hence ${TEST_REAL_USER-alice} without the colon).
FAKE_USER="alice"
FAKE_HOME="$SANDBOX/home/alice"
FAKE_HOME_BOB="$SANDBOX/home/bob"
get_real_user() { printf '%s\n' "${TEST_REAL_USER-alice}"; }
get_real_user_uid() {
    case "${TEST_REAL_USER-alice}" in
        alice) printf '%s\n' "1000" ;;
        bob) printf '%s\n' "1001" ;;
        root) printf '%s\n' "0" ;;
        *) printf '%s\n' "1000" ;;
    esac
}
getent() {
    case "${2:-}" in
        alice) printf 'alice:x:1000:1000::%s:/bin/bash\n' "$FAKE_HOME" ;;
        bob) printf 'bob:x:1001:1001::%s:/bin/bash\n' "$FAKE_HOME_BOB" ;;
        *) return 2 ;;
    esac
}
# The strict wpctl helpers resolve the sidecar owner's uid/gid with
# `id -u`/`id -g` and require $CROS_RUNTIME_DIR_BASE/<uid> to exist;
# alice/bob are fake, so map them to fixed hermetic ids (1000/1001,
# matching the sandbox runtime dirs) and pass everything else
# (id -u for the runner, id -un, id alice existence probes) through
# to the real id. Hermeticity: no dependence on the runner's uid or
# on a real /run/user/<runner-uid> directory.
id() {
    case "${1:-}:${2:-}" in
        "-u:alice") printf '%s\n' "1000" ;;
        "-u:bob") printf '%s\n' "1001" ;;
        "-g:alice") printf '%s\n' "1000" ;;
        "-g:bob") printf '%s\n' "1001" ;;
        *) command id "$@" ;;
    esac
}

# E2E install_audio overrides (T1): DMI check is a no-op success, the
# UCM steps are marker stubs logged to CALL_LOG, and sleep is a noop
# (also logged). Everything else install_audio calls stays real:
# snapshot_asound_state, deploy_wireplumber, fix_mixers (against the
# amixer stub), alsactl/wpctl/systemctl stubs.
check_dmi_board() { return 0; }
fix_ucm_fallbacks() {
    printf '%s\n' "fix_ucm_fallbacks" >> "$CALL_LOG"
    return 0
}
fix_ucm_pcm_index() {
    printf '%s\n' "fix_ucm_pcm_index" >> "$CALL_LOG"
    return 0
}
sleep() {
    printf 'sleep %s\n' "$*" >> "$CALL_LOG"
}

UCM_DST="$SANDBOX/ucm"
WP_DST="$SANDBOX/etc/wireplumber/wireplumber.conf.d"
LEGACY_DIR="$FAKE_HOME/.config/wireplumber/wireplumber.conf.d"
LEGACY_RULES="$LEGACY_DIR/50-avs-rules.conf"
LEGACY_CHELL="$LEGACY_DIR/50-avs-chell.conf"
SIDECAR="$SANDBOX/backups/wpctl-default-alice.txt"
SIDECAR_BOB="$SANDBOX/backups/wpctl-default-bob.txt"
LEGACY_DIR_BOB="$FAKE_HOME_BOB/.config/wireplumber/wireplumber.conf.d"
LEGACY_CHELL_BOB="$LEGACY_DIR_BOB/50-avs-chell.conf"
LEGACY_RULES_BOB="$LEGACY_DIR_BOB/50-avs-rules.conf"

reset_sandbox() {
    rm -rf "${SANDBOX:?}/backups" "${SANDBOX:?}/manifest" "${SANDBOX:?}/home" \
        "${SANDBOX:?}/alsa" "${SANDBOX:?}/etc" "${SANDBOX:?}/ucm" \
        "${SANDBOX:?}/run-user"
    mkdir -p "$SANDBOX/backups" "$SANDBOX/manifest" "$SANDBOX/alsa" "$WP_DST" "$UCM_DST" \
        "$CROS_RUNTIME_DIR_BASE/1000" "$CROS_RUNTIME_DIR_BASE/1001" "$CROS_RUNTIME_DIR_BASE/0"
    rm -f "$SANDBOX/wpctl-status.txt" "$SANDBOX/wpctl-status-n.txt"
    rm -f "$SANDBOX/show-environment-queried"
    : > "$SANDBOX/wpctl.log"
    : > "$SANDBOX/alsactl.log"
    : > "$SANDBOX/systemctl.log"
    : > "$SANDBOX/amixer.log"
    : > "$WARN_LOG"
    : > "$DRYRUN_LOG"
    : > "$CALL_LOG"
    # Failure-mode / user-override env must never leak between scenarios.
    unset ALSACTL_FAIL WPCTL_FAIL_SET_DEFAULT WPCTL_STATUS_EMPTY \
        WPCTL_STATUS_FAIL SYSTEMCTL_FAIL SUDO_CP_FAIL SUDO_RM_FAIL \
        SUDO_TEE_FAIL MANIFEST_PY_FAIL TEST_XDG_CONFIG_HOME TEST_REAL_USER
    DRY_RUN=0
}

write_wpctl_default_fixtures() {
    # $1=default id $2=node name $3=friendly description; SSM4567 sink
    # is id 45 in both views (used by the E2E install pin scenarios).
    printf '%s\n' \
        'Audio' \
        ' ├─ Sinks:' \
        " │  *   $1. $2 [vol: 0.40]" \
        ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
        ' ├─ Sources:' \
        ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
        > "$SANDBOX/wpctl-status-n.txt"
    printf '%s\n' \
        'Audio' \
        ' ├─ Sinks:' \
        " │  *   $1. $3 [vol: 0.40]" \
        ' │      45. SSM4567 HiFi [vol: 0.70]' \
        ' ├─ Sources:' \
        ' │  *   46. Built-in Audio Mic [vol: 0.50]' \
        > "$SANDBOX/wpctl-status.txt"
}

manifest_field() {
    # $1=target $2=field; prints the value, NORECORD, <absent>, or
    # CORRUPT when the manifest exists but cannot be parsed (never
    # silently mask corruption as NORECORD/empty).
    python3 -c '
import json, os, sys
mp, target, field = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(mp):
    print("NORECORD")
    raise SystemExit
try:
    records = json.load(open(mp)).get("records", [])
except Exception:
    print("CORRUPT")
    raise SystemExit
for r in records:
    if isinstance(r, dict) and r.get("target") == target:
        print(r[field] if field in r else "<absent>")
        raise SystemExit
print("NORECORD")
' "$SANDBOX/manifest/install-manifest.json" "$1" "$2"
}

manifest_count() {
    # Record count, "0" when no manifest exists, or CORRUPT when a
    # present manifest cannot be parsed (asserts comparing against a
    # number therefore fail loudly on corruption instead of passing).
    if [ ! -f "$SANDBOX/manifest/install-manifest.json" ]; then
        printf '%s\n' "0"
        return 0
    fi
    python3 -c '
import json, sys
try:
    print(len(json.load(open(sys.argv[1])).get("records", [])))
except Exception:
    print("CORRUPT")
' "$SANDBOX/manifest/install-manifest.json"
}

# ---------------------------------------------------------------------------
# Scenario A: legacy overrides + pre-existing asound.state + wpctl pin
# install -> dry-run uninstall (no mutation) -> uninstall restores all
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-RULES\n' > "$LEGACY_RULES"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'ORIGINAL-STATE\n' > "$ASOUND_STATE"

printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    > "$SANDBOX/wpctl-status-n.txt"
wpctl_status_out="$(wpctl status)"
assert_eq "41" "$(wpctl_default_sink_id "$wpctl_status_out")" "default-sink parser finds the *-marked Sinks entry"
assert_eq "" "$(wpctl_default_sink_id "$(printf 'Audio\n ├─ Sources:\n │  *   46. Mic\n')")" "default-sink parser ignores a *-marked Source"
wpctl_names_out="$(wpctl status -n)"
assert_eq "alsa_output.test-analog-stereo" "$(wpctl_default_sink_name "$wpctl_names_out")" "default-sink name parser finds the *-marked node name"
renumbered_status="$(printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │      88. alsa_output.test-analog-stereo-surround [vol: 0.40]' \
    ' │      77. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' │  *   63. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' ├─ Sources:')"
assert_eq "63" "$(wpctl_sink_id_for_name "$renumbered_status" "alsa_output.test-analog-stereo")" "name resolution is exact: superstring sink listed first does not shadow the renumbered exact node"
assert_eq "" "$(wpctl_sink_id_for_name "$renumbered_status" "alsa_output.no-such-node")" "name resolution misses unknown nodes"
: > "$SANDBOX/wpctl.log"

assert_success snapshot_asound_state
assert_success deploy_wireplumber

if [ ! -e "$LEGACY_RULES" ] && [ ! -e "$LEGACY_CHELL" ]; then
    ok
else
    fail "legacy per-user configs should be removed at install"
fi
if [ -f "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "system WirePlumber config should be deployed"; fi
assert_file_cmp "$WP_SRC_AVS" "$WP_DST/50-avs-chell.conf" "deployed AVS WirePlumber config is byte-identical to its source"
assert_file_cmp "$WP_SRC_DISABLE" "$WP_DST/50-disable-suspend.conf" "deployed disable-suspend WirePlumber config is byte-identical to its source"

assert_eq "alice" "$(manifest_field "$LEGACY_RULES" user)" "legacy rules record carries user=alice"
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "legacy chell record carries user=alice"
rules_backup="$(manifest_field "$LEGACY_RULES" backup_path)"
chell_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "LEGACY-RULES" "$(cat "$rules_backup")" "legacy rules backup_path points at the timestamped copy"
assert_eq "LEGACY-CHELL" "$(cat "$chell_backup")" "legacy chell backup_path points at the timestamped copy"
assert_eq "audio" "$(manifest_field "$LEGACY_RULES" component)" "legacy record component is audio"
assert_eq "True" "$(manifest_field "$ASOUND_STATE" was_existing)" "asound record: was_existing for a pre-existing state file"
assert_eq "<absent>" "$(manifest_field "$ASOUND_STATE" user)" "asound record is a system record (no user field)"
asound_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
assert_eq "ORIGINAL-STATE" "$(cat "$asound_backup")" "asound backup holds the pre-install bytes"

# Simulate the install-time mutations, incl. the wpctl default pin.
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
prior_default="$(wpctl_default_sink_id "$(wpctl status)")"
prior_name="$(wpctl_default_sink_name "$(wpctl status -n)")"
: > "$SANDBOX/wpctl.log"
assert_success snapshot_wpctl_default "$prior_default" "$prior_name" "alice"
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "wpctl sidecar line 1 captures the pre-pin default id"
assert_eq "alsa_output.test-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "wpctl sidecar line 2 captures the pre-pin node name"
assert_success snapshot_wpctl_default "45" "alsa_output.test-ssm4567" "alice"
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "wpctl sidecar is first-wins (reinstall keeps the pre-install default)"
assert_eq "alsa_output.test-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "wpctl sidecar keeps the first captured node name"
assert_success wpctl_set_default_for_user "alice" "45"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "install pin calls wpctl set-default"

# Dry-run uninstall must mutate nothing.
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"
cp "$SANDBOX/systemctl.log" "$SANDBOX/systemctl.before"
set_default_count_before="$(grep -c '^set-default' "$SANDBOX/wpctl.log" || true)"
DRY_RUN=1 uninstall_audio > "$SANDBOX/uninstall-dry.out" 2>&1
dry_rc=$?
assert_eq "0" "$dry_rc" "dry-run uninstall succeeds as a preview"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "dry-run uninstall leaves asound.state untouched"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "dry-run uninstall must not resurrect the legacy file"; fi
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "dry-run uninstall keeps the wpctl sidecar"
assert_eq "alsa_output.test-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "dry-run uninstall leaves sidecar line 2 unchanged"
assert_file_cmp "$SANDBOX/systemctl.before" "$SANDBOX/systemctl.log" "dry-run uninstall does not call systemctl (restart log unchanged)"
if cmp -s "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"; then
    ok
else
    fail "dry-run uninstall leaves the manifest untouched"
fi
assert_eq "$set_default_count_before" "$(grep -c '^set-default' "$SANDBOX/wpctl.log" || true)" "dry-run uninstall does not call wpctl set-default"
if grep -qx "restore" "$SANDBOX/alsactl.log"; then
    fail "dry-run uninstall must not run alsactl restore"
else
    ok
fi

# Real uninstall restores everything. First simulate a new
# WirePlumber session renumbering node ids (prior default 41 -> 63),
# with a superstring sink (...-analog-stereo-surround, id 88) listed
# FIRST: exact-name resolution must still pick 63, not 88.
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │      88. alsa_output.test-analog-stereo-surround [vol: 0.40]' \
    ' │      77. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' │  *   63. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    > "$SANDBOX/wpctl-status-n.txt"
rules_backup_uid="$(stat -c %u "$rules_backup")"
rules_backup_gid="$(stat -c %g "$rules_backup")"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall.out" 2>&1
uninstall_rc=$?
assert_eq "0" "$uninstall_rc" "uninstall succeeds"
assert_eq "LEGACY-RULES" "$(cat "$LEGACY_RULES")" "uninstall restores the legacy rules file"
assert_eq "LEGACY-CHELL" "$(cat "$LEGACY_CHELL")" "uninstall restores the legacy chell file"
if [ "$(id -u)" = "0" ]; then
    # Rollback lchowns from the backup; a root-owned backup for a
    # non-root record user falls back to that user's uid/gid.
    expected_uid="$rules_backup_uid"
    expected_gid="$rules_backup_gid"
    if [ "$expected_uid" = "0" ] && id alice > /dev/null 2>&1; then
        expected_uid="$(id -u alice)"
    fi
    if [ "$expected_gid" = "0" ] && id alice > /dev/null 2>&1; then
        expected_gid="$(id -g alice)"
    fi
    assert_eq "$expected_uid" "$(stat -c %u "$LEGACY_RULES")" "restored legacy file carries the backup/record owner uid"
    assert_eq "$expected_gid" "$(stat -c %g "$LEGACY_RULES")" "T17: restored legacy file carries the backup/record owner gid"
else
    ok
fi
assert_eq "ORIGINAL-STATE" "$(cat "$ASOUND_STATE")" "uninstall restores the pre-install asound.state"
if grep -qx "restore" "$SANDBOX/alsactl.log"; then
    ok
else
    fail "uninstall reapplies restored state via alsactl restore"
fi
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "uninstall resolves the stored node name to its renumbered id and restores it"
if grep -qx "set-default 41" "$SANDBOX/wpctl.log"; then
    fail "uninstall must not pin the stale session-scoped id 41 when the name resolves"
else
    ok
fi
if grep -qx "set-default 88" "$SANDBOX/wpctl.log"; then
    fail "uninstall must not pin the superstring sink id 88 listed before the exact node"
else
    ok
fi
if [ ! -e "$SIDECAR" ]; then ok; else fail "wpctl sidecar removed after the restore attempt"; fi
assert_eq "0" "$(manifest_count)" "uninstall drops all audio manifest records"
assert_exact_line "--user restart pipewire wireplumber" "$SANDBOX/systemctl.log" "uninstall restarts PipeWire/WirePlumber"
if [ ! -e "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "post-uninstall deployed system WirePlumber config should be gone"; fi

# ---------------------------------------------------------------------------
# Scenario B: asound.state absent at install -> uninstall removes the
# file alsactl created
# ---------------------------------------------------------------------------
reset_sandbox
assert_success snapshot_asound_state
assert_eq "False" "$(manifest_field "$ASOUND_STATE" was_existing)" "asound record: was_existing=false when absent"
printf 'CREATED-BY-INSTALL\n' > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-absent.out" 2>&1
absent_rc=$?
assert_eq "0" "$absent_rc" "uninstall with an absent-before asound.state succeeds"
if [ ! -e "$ASOUND_STATE" ]; then ok; else fail "uninstall removes the asound.state alsactl created"; fi
if grep -qx "restore" "$SANDBOX/alsactl.log"; then
    fail "alsactl restore must be skipped when asound.state did not exist before install (rollback removed the file; nothing to reapply)"
else
    ok
fi
assert_eq "0" "$(manifest_count)" "absent-state record dropped after uninstall"

# ---------------------------------------------------------------------------
# Scenario C: legacy backup failure (cp fails) leaves the legacy file
# in place and records nothing for it (pre-existing failure posture)
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
(
    export SUDO_CP_FAIL=1
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/deploy-failcp.out" 2>&1
c_rc=$?
assert_eq "1" "$c_rc" "Scenario C: deploy rc=1 when the legacy cp fails"
assert_eq "LEGACY-CHELL" "$(cat "$LEGACY_CHELL")" "failed legacy backup leaves the legacy file in place"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "failed legacy backup records no manifest entry"
assert_contains "Backup failed; leaving" "$WARN_LOG" "failed legacy backup is warned about"

# ---------------------------------------------------------------------------
# Scenario D: legacy reinstall handling. A user-recreated override with
# NEW content must refresh the recorded backup before removal (else the
# rm deletes it unrestored); an identical recreate keeps the first
# backup; an absent-at-reinstall file leaves the record untouched.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "D1: first install removes the legacy file"; fi
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "D1: reinstall removes the recreated legacy file"; fi
v2_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V2-RECREATED" "$(cat "$v2_backup")" "D1: recreated V2 refreshes the recorded backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-d1.out" 2>&1
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "D1: uninstall restores recreated V2, not stale V1"

reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'SAME\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
first_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
printf 'SAME\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
assert_eq "$first_backup" "$(manifest_field "$LEGACY_CHELL" backup_path)" "D2: identical recreate keeps the first backup_path"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-d2.out" 2>&1
assert_eq "SAME" "$(cat "$LEGACY_CHELL")" "D2: uninstall restores the identical legacy file"

reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "D3: absent-at-reinstall legacy file stays absent"; fi
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "D3: absent-at-reinstall keeps the original record"
d3_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V1" "$(cat "$d3_backup")" "D3: absent-at-reinstall keeps the original backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-d3.out" 2>&1
assert_eq "V1" "$(cat "$LEGACY_CHELL")" "D3: uninstall restores the original legacy file"

# ---------------------------------------------------------------------------
# Scenario E2E (T1): real install_audio() end-to-end (UCM/DMI/sleep
# stubbed by the overrides above; snapshot/deploy/fix_mixers real
# against the alsactl/amixer/wpctl/systemctl stubs). CALL_LOG index
# ordering proves backup-before-mutate sequencing on the real path.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
DRY_RUN=0 install_audio > "$SANDBOX/e2e-install.out" 2>&1
e2e_rc=$?
assert_eq "0" "$e2e_rc" "E2E: install_audio succeeds against stubs"
assert_call_present "fix_ucm_fallbacks" "E2E: UCM fallback stub ran inside install_audio"
assert_call_present "fix_ucm_pcm_index" "E2E: UCM PCM-index stub ran inside install_audio"
assert_call_before "cp -a $ASOUND_STATE" "alsactl init" "E2E: asound snapshot cp precedes alsactl init"
assert_call_before "cp -a $ASOUND_STATE" "fix_ucm_fallbacks" "E2E: asound snapshot cp precedes the UCM fallback step (snapshot before any mutation)"
assert_call_before "alsactl init" "amixer" "E2E: amixer calls happen after alsactl init"
assert_call_before "amixer" "alsactl store" "E2E: alsactl store follows the amixer calls"
assert_call_present "cset name=DSP Volume 1500000000" "E2E: fix_mixers applies the SSM4567 DSP Volume cset"
assert_call_before "status -n" "set-default 45" "E2E: wpctl status snapshot precedes the set-default pin"
assert_call_before "wpctl-default-alice.txt" "set-default 45" "E2E: sidecar snapshot write (sudo mv to wpctl-default-alice.txt) precedes the set-default pin"
assert_call_present "systemctl --user restart pipewire wireplumber" "E2E: install restarts PipeWire/WirePlumber for the real user via restart_pw_for_user"
assert_call_before "alsactl store" "set-default 45" "E2E: pin happens after mixer store"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000 set-default 45" "E2E: pin ran in alice's sandbox runtime session"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "E2E: install pins the SSM4567 sink"
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "E2E: sidecar captures pre-pin default id 41"
assert_eq "alsa_output.old-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "E2E: sidecar line 2 captures the pre-pin node name"
assert_eq "OldSink" "$(sed -n '3p' "$SIDECAR")" "E2E: sidecar line 3 captures the pre-pin friendly description"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "E2E: legacy config removed by install_audio"; fi
assert_file_cmp "$WP_SRC_AVS" "$WP_DST/50-avs-chell.conf" "E2E: deployed AVS config byte-identical to source"
assert_file_cmp "$WP_SRC_DISABLE" "$WP_DST/50-disable-suspend.conf" "E2E: deployed disable-suspend config byte-identical to source"

# E2E-fail: the asound snapshot cp fails (only cps touching the asound
# path) -> install_audio aborts at its first step with no mutations.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-RULES\n' > "$LEGACY_RULES"
printf 'S0\n' > "$ASOUND_STATE"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export SUDO_CP_FAIL="$ASOUND_STATE"
DRY_RUN=0 install_audio > "$SANDBOX/e2e-fail.out" 2>&1
e2e_fail_rc=$?
unset SUDO_CP_FAIL
assert_eq "1" "$e2e_fail_rc" "E2E-fail: install rc=1 when the asound snapshot cp fails"
assert_call_present "cp -a $ASOUND_STATE" "E2E-fail: asound snapshot cp was attempted (and logged)"
assert_no_call "alsactl init" "E2E-fail: no alsactl init after snapshot failure"
assert_no_call "amixer" "E2E-fail: no amixer after snapshot failure"
assert_no_call "set-default" "E2E-fail: no wpctl pin after snapshot failure"
assert_no_call "fix_ucm_fallbacks" "E2E-fail: no UCM fallback step after snapshot failure"
assert_no_call "fix_ucm_pcm_index" "E2E-fail: no UCM PCM-index step after snapshot failure"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "E2E-fail: legacy WP files untouched by aborted install"
if [ ! -e "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "E2E-fail: no system WP config deployed by aborted install"; fi

# ---------------------------------------------------------------------------
# Scenario T5a: sidecar present + manifest deleted -> uninstall still
# restores the wpctl default by resolved name; dry variant keeps it.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "41" "alsa_output.test-analog-stereo" "OldSink" > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
DRY_RUN=1 uninstall_audio > "$SANDBOX/t5a-dry.out" 2>&1
t5a_dry_rc=$?
assert_eq "0" "$t5a_dry_rc" "T5a: dry no-manifest uninstall succeeds as a preview"
if [ -f "$SIDECAR" ]; then ok; else fail "T5a: dry run keeps the sidecar"; fi
assert_no_call "set-default" "T5a: dry run performs no set-default"
: > "$SANDBOX/wpctl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t5a.out" 2>&1
t5a_rc=$?
assert_eq "0" "$t5a_rc" "T5a: no-manifest uninstall with sidecar succeeds"
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T5a: set-default resolves the sidecar node name to its renumbered id"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T5a: sidecar removed after successful restore"; fi

# ---------------------------------------------------------------------------
# Scenario T5b: corrupt manifest + sidecar -> uninstall fails before
# any alsactl/wpctl/systemctl mutation; sidecar intact.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "41" "alsa_output.test-analog-stereo" "OldSink" > "$SIDECAR"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/expected-garbage"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
cp "$SIDECAR" "$SANDBOX/expected-sidecar"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t5b.out" 2>&1
t5b_rc=$?
if [ "$t5b_rc" -ne 0 ]; then ok; else fail "T5b: corrupt-manifest uninstall must fail"; fi
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "T5b: sidecar intact after corrupt-manifest abort"
assert_file_cmp "$SANDBOX/expected-sidecar" "$SIDECAR" "T5b: sidecar intact whole-file after corrupt-manifest abort"
assert_no_call "alsactl restore" "T5b: no alsactl restore attempted"
assert_no_call "set-default" "T5b: no wpctl set-default attempted"
assert_no_call "systemctl --user restart" "T5b: no systemctl restart attempted"
assert_eq "CORRUPT" "$(manifest_count)" "T5b/T12: manifest_count reports CORRUPT instead of masking it as 0"
assert_file_cmp "$SANDBOX/expected-garbage" "$SANDBOX/manifest/install-manifest.json" "T5b: corrupt manifest left byte-identical"

# ---------------------------------------------------------------------------
# Scenario T6: restore_wpctl_default table (direct, hand-written
# sidecars + stub fixtures).
# ---------------------------------------------------------------------------
# Node gone (neither node name nor description resolves): rc!=0, no
# stale-id pin, sidecar KEPT for retry.
reset_sandbox
printf '%s\n' "41" "alsa_output.gone-node" "GoneDesc" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. alsa_output.other-node [vol: 0.40]' \
    ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. OtherDesc [vol: 0.40]' \
    ' │      45. SSM4567 HiFi [vol: 0.70]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-gone.out" 2>&1
t6_rc=$?
if [ "$t6_rc" -ne 0 ]; then ok; else fail "T6 node-gone: restore must fail when the sink is gone"; fi
assert_no_call "set-default" "T6 node-gone: stored id is NOT pinned when the named sink is gone"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 node-gone: sidecar KEPT for retry"; fi
assert_contains "no longer present" "$WARN_LOG" "T6 node-gone: warning explains the deferral"

# Description fallback: node name gone but line-3 description resolves.
reset_sandbox
printf '%s\n' "41" "alsa_output.old-node" "Friendly Old Sink" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. alsa_output.other-node [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      77. Friendly Old Sink [vol: 0.40]' \
    ' │  *   63. OtherDesc [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-desc.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 desc-fallback: restore succeeds via line-3 description"
assert_exact_line "set-default 77" "$SANDBOX/wpctl.log" "T6 desc-fallback: pins the description-resolved id"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 desc-fallback: sidecar removed"; fi

# Legacy id-only sidecar (single line): pins the stored id, with warn.
reset_sandbox
printf '%s\n' "41" > "$SIDECAR"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-legacy.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 legacy-id: restore succeeds from the stored id"
assert_exact_line "set-default 41" "$SANDBOX/wpctl.log" "T6 legacy-id: pins the stored (session-scoped) id"
assert_contains "using stored id 41" "$WARN_LOG" "T6 legacy-id: unverified stored-id warning emitted"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 legacy-id: sidecar removed"; fi

# Duplicate exact node names: the first listed id wins.
reset_sandbox
printf '%s\n' "41" "alsa_output.dup" "" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      51. alsa_output.dup [vol: 0.40]' \
    ' │  *   63. alsa_output.dup [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-dup.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 duplicate: restore succeeds"
assert_exact_line "set-default 51" "$SANDBOX/wpctl.log" "T6 duplicate: first exact-name id is pinned"
assert_no_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T6 duplicate: later duplicate id is not pinned"

# Malformed sidecars (non-numeric id, bad user 9bad, empty file) in one
# pass: all removed, rc=0, warned. Dry variant keeps the file.
reset_sandbox
printf '%s\n' "abc" "alsa_output.x" "" > "$SIDECAR"
printf '%s\n' "41" "alsa_output.x" "" > "$SANDBOX/backups/wpctl-default-9bad.txt"
: > "$SANDBOX/backups/wpctl-default-empty.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-malformed.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 malformed: pass succeeds while dropping malformed sidecars"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 malformed: non-numeric-id sidecar removed"; fi
if [ ! -e "$SANDBOX/backups/wpctl-default-9bad.txt" ]; then ok; else fail "T6 malformed: bad-user (9bad) sidecar removed"; fi
if [ ! -e "$SANDBOX/backups/wpctl-default-empty.txt" ]; then ok; else fail "T6 malformed: empty sidecar removed"; fi
assert_contains "malformed wpctl default sidecar" "$WARN_LOG" "T6 malformed: removal is warned about"

reset_sandbox
printf '%s\n' "abc" "alsa_output.x" "" > "$SIDECAR"
DRY_RUN=1 restore_wpctl_default > "$SANDBOX/t6-malformed-dry.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 malformed-dry: preview succeeds"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 malformed-dry: malformed sidecar NOT removed in dry-run"; fi
assert_contains "would remove it" "$WARN_LOG" "T6 malformed-dry: dry warning announces the would-be removal"

# Two sidecars (alice + bob hand-placed): both restored by owner.
reset_sandbox
printf '%s\n' "41" "alsa_output.node-a" "" > "$SIDECAR"
printf '%s\n' "42" "alsa_output.node-b" "" > "$SIDECAR_BOB"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      61. alsa_output.node-a [vol: 0.40]' \
    ' │      62. alsa_output.node-b [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-two.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 two-sidecars: both owners restored in one pass"
assert_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T6 two-sidecars: alice node pinned at its resolved id"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T6 two-sidecars: bob node pinned at its resolved id"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001 set-default 62" "T6 two-sidecars: bob pin ran in bob's runtime session (1001)"
if [ ! -e "$SIDECAR" ] && [ ! -e "$SIDECAR_BOB" ]; then ok; else fail "T6 two-sidecars: both sidecars removed"; fi

# Other-user sidecar while TEST_REAL_USER=alice: still restored by
# the filename owner (bob, runtime 1001), never via alice's session.
reset_sandbox
printf '%s\n' "42" "alsa_output.node-b" "" > "$SIDECAR_BOB"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      62. alsa_output.node-b [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
export TEST_REAL_USER=alice
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-other.out" 2>&1
t6_rc=$?
unset TEST_REAL_USER
assert_eq "0" "$t6_rc" "T6 other-user: bob sidecar restored while real user is alice"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T6 other-user: bob node pinned at its resolved id"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001 set-default 62" "T6 other-user: pin used the filename owner's (bob) runtime dir"
if [ ! -e "$SIDECAR_BOB" ]; then ok; else fail "T6 other-user: bob sidecar removed"; fi

# ---------------------------------------------------------------------------
# Scenario T8: dry-run deploy/snapshot variants create nothing.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-RULES\n' > "$LEGACY_RULES"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
DRY_RUN=1 deploy_wireplumber > "$SANDBOX/t8-deploy.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry deploy succeeds as a preview"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T8: dry deploy leaves the legacy chell file in place"
if [ -f "$LEGACY_RULES" ]; then ok; else fail "T8: dry deploy leaves the legacy rules file in place"; fi
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T8: dry deploy creates no backup entries"
if [ ! -e "$SANDBOX/manifest/install-manifest.json" ]; then ok; else fail "T8: dry deploy creates no manifest"; fi
if [ ! -e "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "T8: dry deploy installs no system WP config"; fi

reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'S0\n' > "$SANDBOX/expected-s0"
DRY_RUN=1 snapshot_asound_state > "$SANDBOX/t8-snap-asound.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry asound snapshot succeeds as a preview"
assert_file_cmp "$SANDBOX/expected-s0" "$ASOUND_STATE" "T8: dry asound snapshot leaves the state file untouched"
DRY_RUN=1 snapshot_wpctl_default "41" "alsa_output.old-analog-stereo" "alice" "OldSink" > "$SANDBOX/t8-snap-wpctl.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry wpctl snapshot succeeds as a preview"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T8: dry wpctl snapshot creates no sidecar"; fi
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T8: dry snapshots create no backup entries"
if [ ! -e "$SANDBOX/manifest/install-manifest.json" ]; then ok; else fail "T8: dry snapshots create no manifest"; fi

# Dry snapshot with a corrupt manifest: preview warns "would abort"
# and continues rc=0; the real run still aborts rc!=0 unchanged.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/expected-garbage"
DRY_RUN=1 snapshot_asound_state > "$SANDBOX/t8-snap-corrupt.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8 dry corrupt snapshot: preview continues rc=0 despite the corrupt manifest"
assert_contains "would abort" "$WARN_LOG" "T8 dry corrupt snapshot: warns a real install would abort here"
DRY_RUN=0 snapshot_asound_state > "$SANDBOX/t8-snap-corrupt-real.out" 2>&1
t8_rc=$?
if [ "$t8_rc" -ne 0 ]; then ok; else fail "T8 dry corrupt snapshot: real run still aborts rc!=0 on the corrupt manifest"; fi
assert_file_cmp "$SANDBOX/expected-garbage" "$SANDBOX/manifest/install-manifest.json" "T8 dry corrupt snapshot: corrupt manifest left byte-identical by both runs"

# Dry snapshot with a recorded-but-missing backup (B3): a valid
# was_existing=true record whose backup_path no longer exists —
# preview warns "would abort" and continues rc=0; the real run
# aborts rc!=0.
# B2 (recorded_rc=2) is statically unreachable by construction: a "true" pre-read already proved this manifest parses cleanly.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'S0\n' > "$SANDBOX/expected-s0"
missing_asound_backup="$SANDBOX/backups/missing-asound-backup"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$missing_asound_backup"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=1 snapshot_asound_state > "$SANDBOX/t8-snap-missing.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8 dry missing-backup snapshot: preview continues rc=0 despite the missing recorded backup"
assert_contains "would abort" "$WARN_LOG" "T8 dry missing-backup snapshot: warns a real install would abort here"
assert_file_cmp "$SANDBOX/expected-s0" "$ASOUND_STATE" "T8 dry missing-backup snapshot: dry run leaves the state file untouched"
DRY_RUN=0 snapshot_asound_state > "$SANDBOX/t8-snap-missing-real.out" 2>&1
t8_rc=$?
if [ "$t8_rc" -ne 0 ]; then ok; else fail "T8 dry missing-backup snapshot: real run still aborts rc!=0 when the recorded backup is missing"; fi

# ---------------------------------------------------------------------------
# Scenario T9: failure switches.
# ---------------------------------------------------------------------------
# (i) MANIFEST_PY_FAIL during legacy deploy: legacy left, orphan
# backup cleaned (no new backup-base entries), warned.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
export MANIFEST_PY_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-manifestpy.out" 2>&1
t9_rc=$?
unset MANIFEST_PY_FAIL
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9(i): deploy fails when the manifest writer fails"; fi
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T9(i): legacy file left in place"
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T9(i): orphaned backup cleaned (no new backup-base entries)"
assert_call_present "cp -a $LEGACY_CHELL" "T9(i): legacy cp happened before the manifest failure (orphan was created, not never-created)"
assert_call_present "rm -f -- $SANDBOX/backups/" "T9(i): orphaned regular-file timestamped backup under backups/ was rm -f cleaned after the manifest failure (non-dir deletion)"
assert_contains "Backup failed; leaving" "$WARN_LOG" "T9(i): legacy backup failure is warned about"

# (i-symlink) MANIFEST_PY_FAIL with a dangling outside-pointing
# legacy symlink: cp -a preserves the link, so the orphan backup is
# a symlink whose strict realpath escapes the backup base. Deletion
# confinement is by the link's parent-resolved location, so the
# orphan link (and its timestamp tree) is unlinked with rm -f and
# removed, the outside target stays untouched, and the legacy link
# is left in place.
reset_sandbox
mkdir -p "$LEGACY_DIR"
outside_target="$SANDBOX/outside-target.conf"
ln -s "$outside_target" "$LEGACY_CHELL"
export MANIFEST_PY_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-manifestpy-link.out" 2>&1
t9_link_rc=$?
unset MANIFEST_PY_FAIL
if [ "$t9_link_rc" -ne 0 ]; then ok; else fail "T9(i-symlink): deploy fails when the manifest writer fails"; fi
if [ -L "$LEGACY_CHELL" ]; then ok; else fail "T9(i-symlink): legacy symlink left in place"; fi
assert_eq "$outside_target" "$(readlink "$LEGACY_CHELL")" "T9(i-symlink): legacy link target unchanged"
if [ ! -e "$outside_target" ] && [ ! -L "$outside_target" ]; then ok; else fail "T9(i-symlink): outside link target untouched (still absent)"; fi
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T9(i-symlink): orphan symlink backup and its timestamp tree removed from the backup base"
assert_call_present "cp -a $LEGACY_CHELL" "T9(i-symlink): legacy cp happened before the manifest failure (orphan link was created, not never-created)"
assert_call_present "rm -f -- $SANDBOX/backups/" "T9(i-symlink): orphaned symlink backup under backups/ was rm -f unlinked after the manifest failure"
if grep -qF "Refusing to remove orphaned backup" "$WARN_LOG"; then fail "T9(i-symlink): no outside-base refusal warning for an in-base symlink orphan"; else ok; fi
assert_contains "Backup failed; leaving" "$WARN_LOG" "T9(i-symlink): legacy backup failure is warned about"

# (ii) Corrupt manifest legacy deploy: left in place, rc!=0, and the
# strengthened manifest helpers report CORRUPT rather than 0/NORECORD.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/expected-garbage"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-corrupt.out" 2>&1
t9_rc=$?
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9(ii): deploy fails on a corrupt manifest"; fi
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T9(ii): legacy file left in place"
assert_eq "CORRUPT" "$(manifest_count)" "T9(ii)/T12: manifest_count reports CORRUPT"
assert_eq "CORRUPT" "$(manifest_field "$LEGACY_CHELL" user)" "T9(ii)/T12: manifest_field reports CORRUPT"
assert_file_cmp "$SANDBOX/expected-garbage" "$SANDBOX/manifest/install-manifest.json" "T9(ii): corrupt manifest left byte-identical"
assert_contains "Cannot tell whether" "$WARN_LOG" "T9(ii): corrupt-manifest legacy skip is warned about"

# (iii) SUDO_RM_FAIL on legacy remove: warn, file left, record exists.
# Folded into this same deploy (T10 dir): a directory at the rules
# legacy path is skipped rc!=0 in the same pass, intact, no record.
reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_RULES"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
export SUDO_RM_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-rm.out" 2>&1
t9_rc=$?
unset SUDO_RM_FAIL
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9(iii): deploy fails when the legacy rm fails"; fi
assert_contains "could not remove" "$WARN_LOG" "T9(iii): rm failure is warned about"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T9(iii): legacy file left in place"
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "T9(iii): manifest record exists despite the rm failure"
if [ -d "$LEGACY_RULES" ] && [ ! -L "$LEGACY_RULES" ]; then ok; else fail "T10 dir: directory left intact"; fi
assert_contains "is a directory" "$WARN_LOG" "T10 dir: directory skip is warned about"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_RULES" user)" "T10 dir: no manifest record for the directory path"

# (iv) SUDO_TEE_FAIL via the REAL install_audio step-4 guard: the
# sidecar tee fails, so the production guard skips the pin (no
# hand-replicated pin logic here), install still completes rc=0,
# and no sidecar is left behind.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export SUDO_TEE_FAIL=1
DRY_RUN=0 install_audio > "$SANDBOX/t9-tee-install.out" 2>&1
t9_rc=$?
unset SUDO_TEE_FAIL
assert_eq "0" "$t9_rc" "T9(iv): install completes rc=0 when the sidecar tee fails (pin skipped, install continues)"
assert_no_call "set-default" "T9(iv): real install_audio skips the pin after snapshot tee failure"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9(iv): no sidecar left by the failed snapshot in real install"; fi

# (v) WPCTL_STATUS_EMPTY (and the FAIL variant) via the REAL
# install_audio: an empty/failing status capture yields no Sinks
# section and no SSM sink, so step 4 skips the pin, install still
# completes rc=0, and the pin-skip warning fires in WARN_LOG.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export WPCTL_STATUS_EMPTY=1
DRY_RUN=0 install_audio > "$SANDBOX/t9-empty-install.out" 2>&1
t9_rc=$?
unset WPCTL_STATUS_EMPTY
assert_eq "0" "$t9_rc" "T9(v): install completes rc=0 when wpctl status is empty (pin skipped)"
assert_no_call "set-default" "T9(v): real install_audio does not pin after an empty status capture"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9(v): no sidecar from an empty capture in real install"; fi
assert_contains "No default sink captured" "$WARN_LOG" "T9(v): empty-capture pin skip is warned about"

reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export WPCTL_STATUS_FAIL=1
DRY_RUN=0 install_audio > "$SANDBOX/t9-statusfail-install.out" 2>&1
t9_rc=$?
unset WPCTL_STATUS_FAIL
assert_eq "0" "$t9_rc" "T9(v): install completes rc=0 when wpctl status fails (pin skipped)"
assert_no_call "set-default" "T9(v): real install_audio does not pin after a failing status capture"

# ALSACTL_FAIL is exercised folded into T11 cycle 1's uninstall
# (best-effort reapply warn + S0/wpctl restores still succeed).

# SYSTEMCTL_FAIL on uninstall: restart warned about, wpctl restore
# still runs and succeeds.
reset_sandbox
printf '%s\n' "41" "alsa_output.test-analog-stereo" "OldSink" > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
export SYSTEMCTL_FAIL=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/t9-systemctl.out" 2>&1
t9_rc=$?
unset SYSTEMCTL_FAIL
assert_eq "0" "$t9_rc" "T9 systemctl-fail: uninstall still completes the wpctl restore"
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T9 systemctl-fail: default restored despite restart failure"
assert_contains "Could not restart PipeWire" "$WARN_LOG" "T9 systemctl-fail: restart failure is warned about"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9 systemctl-fail: sidecar removed after successful restore"; fi

# WPCTL_FAIL_SET_DEFAULT on restore: rc!=0, sidecar kept for retry.
reset_sandbox
printf '%s\n' "41" "alsa_output.test-analog-stereo" "OldSink" > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
export WPCTL_FAIL_SET_DEFAULT=1
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t9-setdefault.out" 2>&1
t9_rc=$?
unset WPCTL_FAIL_SET_DEFAULT
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9 set-default-fail: restore must fail when wpctl set-default fails"; fi
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T9 set-default-fail: pin was attempted at the resolved id"
if [ -f "$SIDECAR" ]; then ok; else fail "T9 set-default-fail: sidecar KEPT for retry"; fi
assert_contains "sidecar kept" "$WARN_LOG" "T9 set-default-fail: deferral is warned about"

# ---------------------------------------------------------------------------
# Scenario T10: recreate+ (backup deleted, mode change, symlinks,
# directory at the legacy path).
# ---------------------------------------------------------------------------
# D4 (backup deleted, chell) + mode-only recreate (rules, chmod 600)
# share one reinstall cycle: the legacy loop handles each file's
# refresh reason independently in a single deploy pass. The recorded
# first-install state is seeded directly (manifest + backup files in
# writer format; the setup deploy itself is covered by D1/D2/D3), and
# the single real deploy under test is the reinstall.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
printf 'MODE-V1\n' > "$LEGACY_RULES"
chmod 600 "$LEGACY_RULES"
printf 'V2-RECREATED\n' > "$SANDBOX/expected-v2"
printf 'MODE-V1\n' > "$SANDBOX/expected-mode"
d4_first_backup="$SANDBOX/backups/seed$LEGACY_CHELL"
mode_first_backup="$SANDBOX/backups/seed$LEGACY_RULES"
mkdir -p "$(dirname "$d4_first_backup")" "$(dirname "$mode_first_backup")"
printf 'V1\n' > "$d4_first_backup"
printf 'MODE-V1\n' > "$mode_first_backup"
chmod 644 "$mode_first_backup"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$LEGACY_CHELL",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$d4_first_backup",
      "user": "alice"
    },
    {
      "target": "$LEGACY_RULES",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$mode_first_backup",
      "user": "alice"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
rm -f "$d4_first_backup"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ] && [ ! -e "$LEGACY_RULES" ]; then ok; else fail "T10 D4/mode: recreated files removed after refresh"; fi
d4_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_file_cmp "$SANDBOX/expected-v2" "$d4_backup" "T10 D4: refreshed backup holds V2 (first backup was deleted)"
mode_backup="$(manifest_field "$LEGACY_RULES" backup_path)"
if [ "$mode_backup" != "$mode_first_backup" ]; then ok; else fail "T10 mode: mode-only recreate records a fresh backup_path"; fi
assert_eq "600" "$(stat -c %a "$mode_backup")" "T10 mode: mode-only recreate force-refreshes to a mode-600 backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t10-d4-mode.out" 2>&1
t10_rc=$?
assert_eq "0" "$t10_rc" "T10 D4/mode: uninstall succeeds"
assert_file_cmp "$SANDBOX/expected-v2" "$LEGACY_CHELL" "T10 D4: uninstall restores V2"
assert_file_cmp "$SANDBOX/expected-mode" "$LEGACY_RULES" "T10 mode: uninstall restores the content"
assert_eq "600" "$(stat -c %a "$LEGACY_RULES")" "T10 mode: uninstall restores mode 600"

# Symlink legacies share one cycle (rules = valid in-home link,
# chell = dangling relative link): both recorded as links, removed
# as links (target never touched), restored as links.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LINK-TARGET\n' > "$FAKE_HOME/real-target.conf"
printf 'LINK-TARGET\n' > "$SANDBOX/expected-target"
ln -s "$FAKE_HOME/real-target.conf" "$LEGACY_RULES"
ln -s "nonexistent-relative.conf" "$LEGACY_CHELL"
assert_success deploy_wireplumber
if [ ! -L "$LEGACY_RULES" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "T10 symlink/dangling: legacy links removed at install"; fi
assert_file_cmp "$SANDBOX/expected-target" "$FAKE_HOME/real-target.conf" "T10 symlink: link target untouched by install"
link_backup="$(manifest_field "$LEGACY_RULES" backup_path)"
if [ -L "$link_backup" ]; then ok; else fail "T10 symlink: recorded backup preserves the symlink"; fi
dangling_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
if [ -L "$dangling_backup" ]; then ok; else fail "T10 dangling: recorded backup preserves the dangling link"; fi
DRY_RUN=0 uninstall_audio > "$SANDBOX/t10-symlinks.out" 2>&1
t10_rc=$?
assert_eq "0" "$t10_rc" "T10 symlink/dangling: uninstall succeeds"
if [ -L "$LEGACY_RULES" ]; then ok; else fail "T10 symlink: restored as a symlink"; fi
assert_eq "$FAKE_HOME/real-target.conf" "$(readlink "$LEGACY_RULES")" "T10 symlink: restored link points at the in-home target"
if [ -L "$LEGACY_CHELL" ] && [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "T10 dangling: restored as a dangling link"; fi
assert_eq "nonexistent-relative.conf" "$(readlink "$LEGACY_CHELL")" "T10 dangling: restored link target unchanged"
assert_file_cmp "$SANDBOX/expected-target" "$FAKE_HOME/real-target.conf" "T10 symlink: link target untouched by uninstall"

# (The directory-at-legacy-path case is folded into T9(iii) above.)

# ---------------------------------------------------------------------------
# Scenario T11: second install->uninstall cycle. Cycle 1 restores
# S0/default-A; cycle 2 (asound since changed to S1, default-B
# fixtures) snapshots the new baselines and restores S1/B.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'S0\n' > "$SANDBOX/expected-s0"
write_wpctl_default_fixtures "41" "alsa_output.a-analog-stereo" "ASink"
(
    set -e
    DRY_RUN=0 install_audio
) > "$SANDBOX/t11-install1.out" 2>&1
t11_rc=$?
assert_eq "0" "$t11_rc" "T11 cycle1/L9: install succeeds under a set -e subshell"
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "T11 cycle1: sidecar captures default A (41)"
printf 'MUT1\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "71" "alsa_output.a-analog-stereo" "ASink"
: > "$SANDBOX/wpctl.log"
# Cycle-1 uninstall folds in ALSACTL_FAIL: the reapply is best-effort
# (warned, rc stays 0) and must not block the S0/wpctl restores.
export ALSACTL_FAIL=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/t11-uninstall1.out" 2>&1
t11_rc=$?
unset ALSACTL_FAIL
assert_eq "0" "$t11_rc" "T11 cycle1: uninstall succeeds despite alsactl restore failure"
assert_file_cmp "$SANDBOX/expected-s0" "$ASOUND_STATE" "T11 cycle1: S0 restored"
assert_exact_line "set-default 71" "$SANDBOX/wpctl.log" "T11 cycle1: default A restored at its renumbered id"
assert_contains "alsactl restore failed" "$WARN_LOG" "T11 cycle1/T9: alsactl failure warned about (best-effort reapply)"
assert_exact_line "restore" "$SANDBOX/alsactl.log" "T11 cycle1/T9: alsactl restore was attempted"

# Cycle 2 without a full sandbox reset: the manifest is empty and the
# sidecar gone after cycle 1, exactly like a real second run. Only
# the logs/fixtures are reset between cycles.
: > "$SANDBOX/wpctl.log"
: > "$SANDBOX/alsactl.log"
: > "$SANDBOX/amixer.log"
: > "$CALL_LOG"
printf 'S1\n' > "$ASOUND_STATE"
printf 'S1\n' > "$SANDBOX/expected-s1"
write_wpctl_default_fixtures "52" "alsa_output.b-analog-stereo" "BSink"
DRY_RUN=0 install_audio > "$SANDBOX/t11-install2.out" 2>&1
t11_rc=$?
assert_eq "0" "$t11_rc" "T11 cycle2: second install succeeds"
assert_eq "52" "$(sed -n '1p' "$SIDECAR")" "T11 cycle2: sidecar recaptures the new pre-install default B (52)"
assert_eq "alsa_output.b-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "T11 cycle2: sidecar captures B's node name (stale A not kept)"
printf 'MUT2\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "72" "alsa_output.b-analog-stereo" "BSink"
: > "$SANDBOX/wpctl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t11-uninstall2.out" 2>&1
t11_rc=$?
assert_eq "0" "$t11_rc" "T11 cycle2: second uninstall succeeds"
assert_file_cmp "$SANDBOX/expected-s1" "$ASOUND_STATE" "T11 cycle2: S1 (not S0) restored"
assert_exact_line "set-default 72" "$SANDBOX/wpctl.log" "T11 cycle2: default B restored at its renumbered id"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T11 cycle2: sidecar removed"; fi

# ---------------------------------------------------------------------------
# Scenario T13: other-user / root / empty real-user legacy handling.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_DIR_BOB"
printf 'ALICE-V\n' > "$LEGACY_CHELL"
printf 'ALICE-V\n' > "$SANDBOX/expected-alice"
printf 'BOB-V\n' > "$LEGACY_CHELL_BOB"
printf 'BOB-V\n' > "$SANDBOX/expected-bob"
export TEST_REAL_USER=bob
# Folded in (XDG /etc): an out-of-home XDG_CONFIG_HOME is rejected
# and bob's ~/.config is migrated via the fallback, with a warning.
export TEST_XDG_CONFIG_HOME=/etc
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t13-bob.out" 2>&1
t13_rc=$?
unset TEST_REAL_USER TEST_XDG_CONFIG_HOME
assert_eq "0" "$t13_rc" "T13 bob: deploy succeeds for TEST_REAL_USER=bob"
assert_contains "falling back to ~/.config/wireplumber" "$WARN_LOG" "XDG /etc: out-of-home rejection is warned about (folded into T13 bob)"
if [ ! -e "$LEGACY_CHELL_BOB" ]; then ok; else fail "T13 bob: bob legacy migrated"; fi
assert_file_cmp "$SANDBOX/expected-alice" "$LEGACY_CHELL" "T13 bob: alice legacy untouched"
assert_eq "bob" "$(manifest_field "$LEGACY_CHELL_BOB" user)" "T13 bob: bob record carries user=bob"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "T13 bob: no alice record created"
# One getent assert documenting the stub passwd format the deploy
# code parses (field 6 = home); bob/ghost variants added no coverage
# beyond this format contract.
assert_eq "alice:x:1000:1000::$FAKE_HOME:/bin/bash" "$(getent passwd alice)" "T13 getent: alice resolves to the sandbox alice home (stub passwd format)"

reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_DIR_BOB"
printf 'ALICE-V\n' > "$LEGACY_CHELL"
printf 'ALICE-V\n' > "$SANDBOX/expected-alice"
printf 'BOB-V\n' > "$LEGACY_CHELL_BOB"
printf 'BOB-V\n' > "$SANDBOX/expected-bob"
export TEST_REAL_USER=root
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t13-root.out" 2>&1
t13_rc=$?
unset TEST_REAL_USER
assert_eq "0" "$t13_rc" "T13 root: legacy cleanup skipped rc=0"
assert_contains "Skipping legacy per-user WirePlumber cleanup" "$WARN_LOG" "T13 root: skip is warned about"
assert_file_cmp "$SANDBOX/expected-alice" "$LEGACY_CHELL" "T13 root: alice legacy untouched"
assert_file_cmp "$SANDBOX/expected-bob" "$LEGACY_CHELL_BOB" "T13 root: bob legacy untouched"

reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_DIR_BOB"
printf 'ALICE-V\n' > "$LEGACY_CHELL"
printf 'ALICE-V\n' > "$SANDBOX/expected-alice"
printf 'BOB-V\n' > "$LEGACY_CHELL_BOB"
printf 'BOB-V\n' > "$SANDBOX/expected-bob"
export TEST_REAL_USER=
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t13-empty.out" 2>&1
t13_rc=$?
unset TEST_REAL_USER
assert_eq "0" "$t13_rc" "T13 empty: legacy cleanup skipped rc=0"
assert_contains "Skipping legacy per-user WirePlumber cleanup" "$WARN_LOG" "T13 empty: skip is warned about"
assert_file_cmp "$SANDBOX/expected-alice" "$LEGACY_CHELL" "T13 empty: alice legacy untouched"
assert_file_cmp "$SANDBOX/expected-bob" "$LEGACY_CHELL_BOB" "T13 empty: bob legacy untouched"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "T13 empty: no alice record created"

# ---------------------------------------------------------------------------
# Scenario XDG: a custom in-home XDG_CONFIG_HOME is migrated. (The
# out-of-home /etc rejection case is folded into T13 bob above.)
# ---------------------------------------------------------------------------
reset_sandbox
XDG_FAKE_HOME="$FAKE_HOME/xdg-config"
mkdir -p "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d" "$LEGACY_DIR"
printf 'XDG-V\n' > "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf"
printf 'XDG-V\n' > "$SANDBOX/expected-xdg"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
export TEST_XDG_CONFIG_HOME="$XDG_FAKE_HOME"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg.out" 2>&1
xdg_rc=$?
unset TEST_XDG_CONFIG_HOME
assert_eq "0" "$xdg_rc" "XDG: deploy succeeds with an in-home XDG_CONFIG_HOME"
if [ -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG: systemctl --user show-environment stub path was queried (stub touched the marker file)"; fi
assert_call_present "systemctl --user show-environment" "XDG: show-environment queried through the sudo stub (CALL_LOG)"
if [ ! -e "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" ]; then ok; else fail "XDG: XDG legacy file migrated"; fi
assert_file_cmp "$SANDBOX/expected-config" "$LEGACY_CHELL" "XDG: ~/.config legacy file untouched"
assert_eq "alice" "$(manifest_field "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" user)" "XDG: XDG record carries user=alice"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "XDG: no ~/.config record created"

# Scenario XDG unset: show-environment succeeds with no
# XDG_CONFIG_HOME line (TEST_XDG_CONFIG_HOME unset, so the stub
# omits it) — legitimately unset, so ~/.config is migrated with NO
# fallback warning.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-unset.out" 2>&1
xdg_unset_rc=$?
assert_eq "0" "$xdg_unset_rc" "XDG unset: deploy succeeds when show-environment carries no XDG_CONFIG_HOME line"
if [ -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG unset: show-environment was queried (stub touched the marker file)"; fi
if grep -qF "Could not determine" "$WARN_LOG"; then fail "XDG unset: no fallback warning when XDG_CONFIG_HOME is legitimately unset"; else ok; fi
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "XDG unset: ~/.config legacy file migrated"; fi
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "XDG unset: ~/.config record carries user=alice"

# Scenario XDG runtime-absent: the strict uid/runtime gating skips
# the query entirely — fallback to ~/.config WITH a warning, and
# the show-environment marker is never touched.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
rm -rf "$CROS_RUNTIME_DIR_BASE/1000"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-noruntime.out" 2>&1
xdg_noruntime_rc=$?
assert_eq "0" "$xdg_noruntime_rc" "XDG runtime-absent: deploy still succeeds via the ~/.config fallback"
if [ ! -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG runtime-absent: show-environment not queried when the runtime dir is absent (strict gating)"; fi
assert_contains "Could not determine" "$WARN_LOG" "XDG runtime-absent: fallback is warned about"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "XDG runtime-absent: ~/.config legacy file migrated via fallback"; fi
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "XDG runtime-absent: ~/.config record carries user=alice"

# Scenario XDG systemctl-fail: the show-environment query itself fails
# (SYSTEMCTL_FAIL=1) — the stub touches the marker on attempt before
# failing, so the query was attempted — falling back to ~/.config
# with a warning; the custom XDG file is NOT migrated.
reset_sandbox
XDG_FAKE_HOME="$FAKE_HOME/xdg-config"
mkdir -p "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d" "$LEGACY_DIR"
printf 'XDG-V\n' > "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf"
printf 'XDG-V\n' > "$SANDBOX/expected-xdg"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
export TEST_XDG_CONFIG_HOME="$XDG_FAKE_HOME"
export SYSTEMCTL_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-sysfail.out" 2>&1
xdg_sysfail_rc=$?
unset TEST_XDG_CONFIG_HOME SYSTEMCTL_FAIL
assert_eq "0" "$xdg_sysfail_rc" "XDG systemctl-fail: deploy succeeds via the ~/.config fallback when show-environment fails"
if [ -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG systemctl-fail: show-environment was queried (stub touched the marker file on attempt, before failing)"; fi
assert_contains "falling back" "$WARN_LOG" "XDG systemctl-fail: fallback after failed query is warned about"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "XDG systemctl-fail: ~/.config legacy file migrated via fallback"; fi
assert_file_cmp "$SANDBOX/expected-xdg" "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" "XDG systemctl-fail: custom XDG legacy file NOT migrated (left in place)"
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "XDG systemctl-fail: ~/.config record carries user=alice"
assert_eq "NORECORD" "$(manifest_field "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" user)" "XDG systemctl-fail: no XDG record created"

# ---------------------------------------------------------------------------
# Wiring: snapshot/restore calls stay in the right order in the CLI paths
# ---------------------------------------------------------------------------
assert_eq "ok" "$(
    python3 - "$INSTALLER" << 'PY'
import sys
t = open(sys.argv[1]).read()
errors = []
# asound snapshot runs before alsactl init mutates state.
if not t.index("if ! snapshot_asound_state") < t.index("sudo alsactl init"):
    errors.append("asound snapshot is not before alsactl init")
# wpctl default snapshot precedes the set-default pin.
if not t.index('snapshot_wpctl_default "$prior_default"') < t.index('wpctl_set_default "$ssm_sink"'):
    errors.append("wpctl snapshot is not before the pin")
uninstall_seg = t[t.index("uninstall_audio()"):t.index("fix_ucm_fallbacks()")]
if "alsactl restore" not in uninstall_seg:
    errors.append("uninstall does not run alsactl restore")
if "restore_wpctl_default" not in uninstall_seg:
    errors.append("uninstall does not restore the wpctl default")
deploy_seg = t[t.index("deploy_wireplumber()"):t.index("\ninstall_audio() {")]
if 'backup_file_manifest_aware "$legacy" "audio" "$legacy_force" "$real_user"' not in deploy_seg:
    errors.append("legacy cleanup does not record a user-scoped manifest entry")
if "manifest_recorded_backup_path" not in deploy_seg or "cmp -s" not in deploy_seg:
    errors.append("legacy cleanup does not force-refresh a recreated override")
if "date '+%Y%m%d_%H%M%S'" in deploy_seg:
    errors.append("legacy cleanup still uses second-precision timestamps")
if errors:
    print("; ".join(errors), file=sys.stderr)
    sys.exit(1)
print("ok")
PY
)" "install/uninstall wiring order for #48 snapshots"

echo ""
echo "audio uninstall tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
