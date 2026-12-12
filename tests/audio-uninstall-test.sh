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

# ---------------------------------------------------------------------------
# Sandbox dirs + stubs. ALLOWED_PREFIXES carries the fake alice home
# ($SANDBOX/home/alice/ — ends with /home/alice/, which is how the
# user-scope check recognises a sandboxed home) plus the system-record
# sandbox trees, mirroring how tests/rollback-test.sh escapes scope.
# ---------------------------------------------------------------------------
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/home/alice/ $SANDBOX/alsa/ $SANDBOX/etc/"
export CROS_ASOUND_STATE_FILE="$SANDBOX/alsa/asound.state"
export LOG_FILE="$SANDBOX/test.log"
mkdir -p "$SANDBOX/bin" "$SANDBOX/bin-failcp" "$SANDBOX/backups" "$SANDBOX/manifest"

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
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
exec "$@"
EOF
cat > "$SANDBOX/bin-failcp/sudo" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "cp" ]; then
    echo "stub sudo: simulated cp failure" >&2
    exit 1
fi
exec "$@"
EOF
cat > "$SANDBOX/bin/systemctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/systemctl.log"
exit 0
EOF
cat > "$SANDBOX/bin/alsactl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/alsactl.log"
exit 0
EOF
cat > "$SANDBOX/bin/wpctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/wpctl.log"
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
exit 0
EOF
chmod +x "$SANDBOX/bin/sudo" "$SANDBOX/bin-failcp/sudo" \
    "$SANDBOX/bin/systemctl" "$SANDBOX/bin/alsactl" "$SANDBOX/bin/wpctl"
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

# Fake real user "alice" whose home is inside the sandbox. getent is a
# shell function here, so deploy_wireplumber's passwd lookup resolves
# to the fake home without touching the real /home/alice.
FAKE_USER="alice"
FAKE_HOME="$SANDBOX/home/alice"
get_real_user() { printf '%s\n' "$FAKE_USER"; }
get_real_user_uid() { printf '%s\n' "1000"; }
getent() { printf 'alice:x:1000:1000::%s:\n' "$FAKE_HOME"; }
# The strict wpctl helpers resolve the sidecar owner's uid with
# `id -u` and require /run/user/<uid> to exist; alice is fake, so map
# her to the test runner's real uid (whose runtime dir exists) and
# pass everything else through to the real id.
id() {
    if [ "${1:-}" = "-u" ] && [ "${2:-}" = "$FAKE_USER" ]; then
        command id -u
    else
        command id "$@"
    fi
}

UCM_DST="$SANDBOX/ucm"
WP_DST="$SANDBOX/etc/wireplumber/wireplumber.conf.d"
LEGACY_DIR="$FAKE_HOME/.config/wireplumber/wireplumber.conf.d"
LEGACY_RULES="$LEGACY_DIR/50-avs-rules.conf"
LEGACY_CHELL="$LEGACY_DIR/50-avs-chell.conf"
SIDECAR="$SANDBOX/backups/wpctl-default-alice.txt"

reset_sandbox() {
    rm -rf "${SANDBOX:?}/backups" "${SANDBOX:?}/manifest" "${SANDBOX:?}/home" \
        "${SANDBOX:?}/alsa" "${SANDBOX:?}/etc" "${SANDBOX:?}/ucm"
    mkdir -p "$SANDBOX/backups" "$SANDBOX/manifest" "$SANDBOX/alsa" "$WP_DST" "$UCM_DST"
    rm -f "$SANDBOX/wpctl-status.txt" "$SANDBOX/wpctl-status-n.txt"
    : > "$SANDBOX/wpctl.log"
    : > "$SANDBOX/alsactl.log"
    : > "$SANDBOX/systemctl.log"
    : > "$WARN_LOG"
    : > "$DRYRUN_LOG"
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

manifest_count() {
    python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' \
        "$SANDBOX/manifest/install-manifest.json" 2> /dev/null || echo "0"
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
assert_contains "set-default 45" "$SANDBOX/wpctl.log" "install pin calls wpctl set-default"

# Dry-run uninstall must mutate nothing.
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"
set_default_count_before="$(grep -c '^set-default' "$SANDBOX/wpctl.log" || true)"
DRY_RUN=1 uninstall_audio > "$SANDBOX/uninstall-dry.out" 2>&1
dry_rc=$?
assert_eq "0" "$dry_rc" "dry-run uninstall succeeds as a preview"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "dry-run uninstall leaves asound.state untouched"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "dry-run uninstall must not resurrect the legacy file"; fi
assert_eq "41" "$(sed -n '1p' "$SIDECAR")" "dry-run uninstall keeps the wpctl sidecar"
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
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall.out" 2>&1
uninstall_rc=$?
assert_eq "0" "$uninstall_rc" "uninstall succeeds"
assert_eq "LEGACY-RULES" "$(cat "$LEGACY_RULES")" "uninstall restores the legacy rules file"
assert_eq "LEGACY-CHELL" "$(cat "$LEGACY_CHELL")" "uninstall restores the legacy chell file"
if [ "$(id -u)" = "0" ]; then
    # Rollback lchowns from the backup; a root-owned backup for a
    # non-root record user falls back to that user's uid/gid.
    expected_uid="$rules_backup_uid"
    if [ "$expected_uid" = "0" ] && id alice > /dev/null 2>&1; then
        expected_uid="$(id -u alice)"
    fi
    assert_eq "$expected_uid" "$(stat -c %u "$LEGACY_RULES")" "restored legacy file carries the backup/record owner uid"
else
    ok
fi
assert_eq "ORIGINAL-STATE" "$(cat "$ASOUND_STATE")" "uninstall restores the pre-install asound.state"
if grep -qx "restore" "$SANDBOX/alsactl.log"; then
    ok
else
    fail "uninstall reapplies restored state via alsactl restore"
fi
assert_contains "set-default 63" "$SANDBOX/wpctl.log" "uninstall resolves the stored node name to its renumbered id and restores it"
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
assert_contains "restart" "$SANDBOX/systemctl.log" "uninstall restarts PipeWire/WirePlumber"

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
    export PATH="$SANDBOX/bin-failcp:$PATH"
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/deploy-failcp.out" 2>&1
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

# fix_mixers must store only after the asound snapshot point in install
# flow: snapshot_asound_state is called from install_audio step 3.
assert_contains "snapshot_asound_state" "$INSTALLER" "installer defines/calls the asound snapshot"

echo ""
echo "audio uninstall tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
