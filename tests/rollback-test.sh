#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/rollback-test.sh - Sandboxed tests for lib/backup.sh backup/rollback
# primitives (install plan backup, manifest schema 2.0, service & group
# restoration). Run as root or with passwordless sudo:
#
#   sudo bash tests/rollback-test.sh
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

# EXIT-trap hermeticity (cases 44-50): remove ONLY this suite's own
# artifacts on the way out — the fixed sandboxes cases 44-46 create
# under /tmp/rollback-test-user-*, this suite's files under a test
# alice home and /root, the ghost/a-1 fixture files, and the mktemp
# sandboxes cases 47-50 track in TEST_SANDBOXES. The ghost/a-1/carol
# fixture files and the alice/ghost/a-1 home dirs are removed only
# when the TEST_CREATED_* flags say this suite created them (set
# after each case's pre-existing-file/dir guard passes), so a
# pre-existing file or empty home dir a case skipped over survives
# the trap. /home/alice is only ever rmdir'd (which fails harmlessly
# while it still holds anything, e.g. skeleton dotfiles or real
# content) — never rm -rf'd.
TEST_SANDBOXES=()
TEST_CREATED_ALSA_DIR=0
TEST_CREATED_ALICE_DIR=0
TEST_CREATED_A1_DIR=0
TEST_CREATED_A1_FILE=0
TEST_CREATED_CAROL=0
TEST_CREATED_CAROL_DIR=0
TEST_CREATED_CAROL_FILE=0
TEST_CAROL_DIR_PREEXISTED=0
TEST_CREATED_GHOST_DIR=0
TEST_CREATED_GHOST_FILE=0
TEST_ASOUND_SUITE_WRITTEN=0
LAST_TEST_SANDBOX=""

make_test_sandbox() {
    # Creates a mktemp sandbox tracked for trap cleanup; the path is
    # left in $LAST_TEST_SANDBOX. Must not be called in a subshell, or
    # the tracked-dir entry would be lost.
    LAST_TEST_SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/rollback-test-XXXXXX")"
    TEST_SANDBOXES+=("$LAST_TEST_SANDBOX")
    mkdir -p "$LAST_TEST_SANDBOX/backups" "$LAST_TEST_SANDBOX/manifest"
}

cleanup_test_artifacts() {
    local d
    for d in "${TEST_SANDBOXES[@]}"; do
        if [ -n "$d" ]; then
            rm -rf "$d" 2> /dev/null || true
        fi
    done
    rm -rf /tmp/rollback-test-user-* 2> /dev/null || true
    sudo rm -f /home/alice/cros-test48.conf /home/alice/cros-test48-*.conf /home/alice/shared48.conf 2> /dev/null || true
    if [ "${TEST_CREATED_GHOST_FILE:-0}" = "1" ]; then
        sudo rm -f /home/ghost999/g.conf 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_A1_FILE:-0}" = "1" ]; then
        sudo rm -f /home/a-1/e.conf 2> /dev/null || true
    fi
    sudo rm -f /root/cros-test48-root.conf 2> /dev/null || true
    if [ "${TEST_ASOUND_SUITE_WRITTEN:-0}" = "1" ] && [ -f /var/lib/alsa/asound.state ] \
        && grep -qE 'cros-test47-marker|^CUSTOM-47|^ALSACTL-CREATED' /var/lib/alsa/asound.state 2> /dev/null; then
        sudo rm -f /var/lib/alsa/asound.state 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CAROL:-0}" = "1" ]; then
        sudo userdel carol 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CAROL_FILE:-0}" = "1" ]; then
        sudo rm -f /var/home/carol/x.conf 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CAROL_DIR:-0}" = "1" ]; then
        sudo rm -rf /var/home/carol 2> /dev/null || true
    elif [ "${TEST_CAROL_DIR_PREEXISTED:-0}" = "1" ] && [ "${TEST_CREATED_CAROL_FILE:-0}" = "1" ]; then
        sudo rmdir /var/home/carol 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_ALSA_DIR:-0}" = "1" ]; then
        sudo rmdir /var/lib/alsa 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_GHOST_DIR:-0}" = "1" ]; then
        sudo rmdir /home/ghost999 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_A1_DIR:-0}" = "1" ]; then
        sudo rmdir /home/a-1 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_ALICE_DIR:-0}" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

trap cleanup_test_artifacts EXIT

manifest_shared_summary() {
    # $1=sandbox $2=target; prints "<components-json>|<component>|<was_existing>"
    # for the first record for $2, or NORECORD/NOMANIFEST. Legacy records
    # without "components" print "null" for the components field.
    python3 -c '
import json, os, sys
mp, target = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    print("NOMANIFEST")
    raise SystemExit
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        print("%s|%s|%s" % (json.dumps(r.get("components")), r.get("component"), r.get("was_existing")))
        raise SystemExit
print("NORECORD")
' "$1/manifest/install-manifest.json" "$2"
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

# Like run_sandboxed, but the allowed prefixes additionally name the
# sandbox's per-user hatch homes ($sandbox/home/<user>/) explicitly, so
# user-scope writer/rollback checks accept targets there (case 50).
run_hatch_sandboxed() {
    local sandbox="$1"
    shift
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="$sandbox/home/alice/ $sandbox/home/bob/ $sandbox/home/carol/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/" \
        CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES="$sandbox/root/usr/libexec/installed-tests/ $sandbox/root/usr/share/installed-tests/" \
        LOG_FILE="$sandbox/log.txt" \
        bash -c "$1" _ "$REPO_ROOT" "$sandbox" "${@:2}"
}

run_hatch_sandboxed_capture() {
    local sandbox="$1" outfile="$2" snippet="$3"
    local rc=0
    set +e
    run_hatch_sandboxed "$sandbox" "$snippet" "${@:4}" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

# Like run_sandboxed, but CROS_ENABLEMENT_ALLOWED_PREFIXES is UNSET, so
# only lib/backup.sh's built-in production defaults apply (case 47).
run_sandboxed_no_allowed_prefixes() {
    local sandbox="$1"
    shift
    env -u CROS_ENABLEMENT_ALLOWED_PREFIXES \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash -c "$1" _ "$REPO_ROOT" "$sandbox" "${@:2}"
}

run_sandboxed_no_allowed_prefixes_capture() {
    local sandbox="$1" outfile="$2" snippet="$3"
    local rc=0
    set +e
    run_sandboxed_no_allowed_prefixes "$sandbox" "$snippet" "${@:4}" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

alice_home_has_non_test_content() {
    # Returns 0 when /home/alice holds any entry that is neither this
    # suite's cros-test48* artifacts nor the standard skeleton dotfiles
    # a useradd-created test home starts with (.bashrc/.bash_logout/
    # .profile) — i.e. a real user's home the suite must not touch.
    # Fail closed: a failed find (rc!=0) also returns 0 ("has content"),
    # so case 44 proceeds only on rc==0 with no non-test entries.
    [ -d /home/alice ] || return 1
    local entries="" find_rc=0
    entries="$(sudo find /home/alice -mindepth 1 -maxdepth 1 -printf '%f\n' 2> /dev/null)" || find_rc=$?
    if [ "$find_rc" -ne 0 ]; then
        return 0
    fi
    printf '%s\n' "$entries" \
        | grep -vxE 'cros-test48.*|\.bashrc|\.bash_logout|\.profile' | grep -q .
}

# ---------------------------------------------------------------------------
# 1. install -> uninstall of a pre-existing file restores the original bytes
# ---------------------------------------------------------------------------
test_restore_existing() {
    local sandbox="/tmp/rollback-test-restore"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    local content
    content="$(cat "$sandbox/etc/demo.conf")"
    assert_eq "ORIGINAL" "$content" "existing file restored to original after rollback"
}

# ---------------------------------------------------------------------------
# 2. newly-created file is removed on rollback
# ---------------------------------------------------------------------------
test_remove_new_file() {
    local sandbox="/tmp/rollback-test-newfile"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/new.conf" "demo"
    '

    echo "NEW" > "$sandbox/etc/new.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    if [ ! -e "$sandbox/etc/new.conf" ]; then
        ok
    else
        fail "newly-created file should be removed on rollback"
    fi
}

# ---------------------------------------------------------------------------
# 3. double install keeps the FIRST backup; rollback restores the original
# ---------------------------------------------------------------------------
test_double_install() {
    local sandbox="/tmp/rollback-test-double"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    for i in 1 2; do
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        '
        echo "CUSTOM-$i" > "$sandbox/etc/demo.conf"
    done

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "double install restores the original file"
    local backup_count
    backup_count="$(find "$sandbox/backups" -name demo.conf 2> /dev/null | wc -l)"
    assert_eq "1" "$backup_count" "double install keeps a single backup"
}

# ---------------------------------------------------------------------------
# 4. out-of-scope / dangerous targets are skipped and stay in the manifest
# ---------------------------------------------------------------------------
test_scope_protection() {
    local sandbox="/tmp/rollback-test-scope"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/var/log"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "/var/log/foo.log" "demo"
        backup_file_manifest_aware "/usr/share/test-demo.txt" "demo"
    '

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    local remaining
    remaining="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$remaining" "out-of-scope targets remain in the manifest"
}

# ---------------------------------------------------------------------------
# 5. symlinks are restored as symlinks
# ---------------------------------------------------------------------------
test_symlink_restore() {
    local sandbox="/tmp/rollback-test-symlink"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "TARGET-BODY" > "$sandbox/etc/real-file"
    ln -s real-file "$sandbox/etc/liblink"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/liblink" "demo"
    '

    rm "$sandbox/etc/liblink"
    echo "OTHER" > "$sandbox/etc/liblink"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    if [ -L "$sandbox/etc/liblink" ] && [ "$(readlink "$sandbox/etc/liblink")" = "real-file" ]; then
        ok
    else
        fail "symlink target should be restored as a symlink"
    fi
}

# ---------------------------------------------------------------------------
# 6. meson install plan backs up every destination, installed-tests filtered
# ---------------------------------------------------------------------------
test_meson_plan() {
    local sandbox="/tmp/rollback-test-plan"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" \
        "$sandbox/root/usr/lib" "$sandbox/root/usr/share"
    touch "$sandbox/root/usr/lib/libfprint-2.so.2.0.0" \
        "$sandbox/root/usr/share/FPrint-2.0.gir"
    ln -s libfprint-2.so.2.0.0 "$sandbox/root/usr/lib/libfprint-2.so.2"
    ln -s libfprint-2.so.2.0.0 "$sandbox/root/usr/lib/libfprint-2.so"

    cat > "$sandbox/build/meson-info/intro-installed.json" << EOF
{
  "/tmp/root/src1.c": "$sandbox/root/usr/lib/libfprint-2.so.2.0.0",
  "/tmp/root/src2.c": "$sandbox/root/usr/lib/libfprint-2.so.2",
  "/tmp/root/src3.c": "$sandbox/root/usr/lib/libfprint-2.so",
  "/tmp/root/src4.c": "$sandbox/root/usr/lib/pkgconfig/libfprint-2.pc",
  "/tmp/root/src5.c": "$sandbox/root/usr/share/gir-1.0/FPrint-2.0.gir",
  "/tmp/root/src6.c": "$sandbox/root/usr/libexec/installed-tests/libfprint/foo.test",
  "/tmp/root/src7.c": "$sandbox/root/usr/share/installed-tests/libfprint/bar.test"
}
EOF

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    '

    local records
    records="$(python3 -c 'import json,sys; print(json.dumps([r["target"] for r in json.load(open(sys.argv[1]))["records"]]))' "$sandbox/manifest/install-manifest.json")"
    assert_contains "$sandbox/root/usr/lib/libfprint-2.so.2.0.0" "$records" "plan records the .so.2.0.0"
    assert_contains "$sandbox/root/usr/lib/libfprint-2.so.2" "$records" "plan records the soname symlink"
    assert_contains "$sandbox/root/usr/lib/libfprint-2.so" "$records" "plan records the .so symlink"
    assert_contains "$sandbox/root/usr/lib/pkgconfig/libfprint-2.pc" "$records" "plan records the .pc file"
    assert_contains "$sandbox/root/usr/share/gir-1.0/FPrint-2.0.gir" "$records" "plan records the .gir file"
    if printf '%s' "$records" | grep -q "installed-tests"; then
        fail "installed-tests destinations must be filtered out"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 7. service records are removed from the manifest after rollback
# ---------------------------------------------------------------------------
test_service_manifest() {
    local sandbox="/tmp/rollback-test-service"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/etc"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({
    "name": "demo.service", "component": "demo",
    "was_enabled": False, "was_active": False
})
json.dump(d, open(mp, "w"), indent=2)
EOF

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    local services
    services="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$services" "service record removed from manifest after rollback"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "file record removed after rollback"
}

# ---------------------------------------------------------------------------
# 8. group membership: record is written with was_member and user
# ---------------------------------------------------------------------------
test_group_manifest() {
    local sandbox="/tmp/rollback-test-group"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    '

    local groups
    groups="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"group": "plugdev"' "$groups" "group record written to manifest"
    assert_contains '"user": "testuser"' "$groups" "group record carries the user"
}

# ---------------------------------------------------------------------------
# 9. legacy manifest (1.0) rollback does not crash
# ---------------------------------------------------------------------------
test_legacy_manifest() {
    local sandbox="/tmp/rollback-test-legacy"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/etc"
    echo '{"version":"1.0","records":[{"target":"/tmp/rollback-test-legacy/etc/legacy.conf","component":"demo","was_existing":true}]}' \
        > "$sandbox/manifest/install-manifest.json"
    echo "LEGACY" > "$sandbox/etc/legacy.conf"
    mkdir -p "$sandbox/backups/20260101_000000000000000/tmp/rollback-test-legacy/etc"
    echo "ORIGINAL" > "$sandbox/backups/20260101_000000000000000/tmp/rollback-test-legacy/etc/legacy.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/legacy.conf")" "legacy manifest restores from backup"
}

# ---------------------------------------------------------------------------
# 10. reinstall: first group record wins (installer-created membership must
#     be removed on uninstall even after a reinstall overwrote the state)
# ---------------------------------------------------------------------------
test_group_reinstall_first_wins() {
    local sandbox="/tmp/rollback-test-group-reinstall"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    '
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        # reinstall: user is now a member (state WE created) — must NOT
        # overwrite the original was_member=false record
        manifest_add_group "plugdev" "testuser" "demo" "1"
    '

    local was_member
    was_member="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("groups", [])[0]["was_member"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "False" "$was_member" "first group record wins over reinstall"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "only one group record after reinstall"
}

# ---------------------------------------------------------------------------
# 11. reinstall: first service record wins (rollback must not re-enable a
#     unit that was disabled before the original install)
# ---------------------------------------------------------------------------
test_service_reinstall_first_wins() {
    local sandbox="/tmp/rollback-test-svc-reinstall"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"

    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  is-enabled|is-active) [ -e "${STUB_UNIT_STATE_FILE:-}" ] && exit 0 || exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    '
    # install enables+starts the unit; a reinstall must not re-record that
    touch "$sandbox/unit-enabled"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_UNIT_STATE_FILE="$2/unit-enabled"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    '

    local state
    state="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", [])[0]; print(s["was_enabled"], s["was_active"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "False False" "$state" "first service record wins over reinstall"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "only one service record after reinstall"
}

# ---------------------------------------------------------------------------
# 12. gpasswd failure keeps the manifest record (so a later uninstall can
#     retry the removal)
# ---------------------------------------------------------------------------
test_group_remove_keeps_record_on_failure() {
    local sandbox="/tmp/rollback-test-grp-fail"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_group "cros-testgrp" "nobody" "demo"
        # nobody is not a member of the (nonexistent) group -> gpasswd fails
        remove_group_membership "cros-testgrp" "nobody" "demo"
    '

    local groups
    groups="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"group": "cros-testgrp"' "$groups" "group record kept when gpasswd fails"
}

# ---------------------------------------------------------------------------
# 13. failed cp must fail the backup (and a set -e caller) before anything
#     is recorded, leaving the target untouched
# ---------------------------------------------------------------------------
test_backup_cp_failure() {
    local sandbox="/tmp/rollback-test-cpfail"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "cp" ]; then
    echo "stub sudo: simulated cp failure" >&2
    exit 1
fi
exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        set -e
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        echo "SHOULD-NOT-REACH"
    ')"
    if [ "$rc" -ne 0 ]; then
        ok
    else
        fail "failed cp must make the backup fail (rc=$rc)"
    fi
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "target untouched after failed backup"
    if grep -q "SHOULD-NOT-REACH" "$sandbox/out.txt"; then
        fail "set -e caller must abort after a failed backup"
    else
        ok
    fi
    assert_contains "Failed to back up" "$(cat "$sandbox/out.txt")" "failed cp is reported loudly"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        local records
        records="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")"
        assert_eq "0" "$records" "failed backup must not record a manifest entry"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 14. originally-existing target deleted after install is restored from
#     its backup on rollback (regular file, symlink, parent dir gone)
# ---------------------------------------------------------------------------
test_missing_original_restores() {
    # regular file
    local sandbox="/tmp/rollback-test-missing-file"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    rm "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "missing original file restored from backup"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "restored missing file drops its record"

    # symlink (original becomes dangling once its target is removed)
    sandbox="/tmp/rollback-test-missing-link"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "TARGET-BODY" > "$sandbox/etc/real-file"
    ln -s real-file "$sandbox/etc/liblink"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/liblink" "demo"
    '

    rm "$sandbox/etc/liblink" "$sandbox/etc/real-file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    if [ -L "$sandbox/etc/liblink" ] && [ "$(readlink "$sandbox/etc/liblink")" = "real-file" ]; then
        ok
    else
        fail "missing dangling symlink should be recreated as a symlink"
    fi

    # parent directory gone entirely
    sandbox="/tmp/rollback-test-missing-parent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/sub" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/sub/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/sub/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/sub/demo.conf"
    rm -rf "${sandbox:?}/etc"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/sub/demo.conf")" "missing original restored with parent recreated"
}

# ---------------------------------------------------------------------------
# 15. missing originally-existing target with no usable backup: keep the
#     record and fail the rollback
# ---------------------------------------------------------------------------
test_missing_original_no_backup() {
    local sandbox="/tmp/rollback-test-missing-nobackup"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    rm "$sandbox/etc/demo.conf"
    rm -rf "$sandbox/backups"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then
        ok
    else
        fail "missing original without backup must fail rollback (rc=$rc)"
    fi
    assert_contains "no backup was found" "$(cat "$sandbox/out.txt")" "missing original without backup is reported"
    if [ ! -e "$sandbox/etc/demo.conf" ]; then
        ok
    else
        fail "target must stay missing when there is no backup to restore"
    fi
    local records
    records="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$records" "unrecoverable record is kept for retry"
}

# ---------------------------------------------------------------------------
# 16. corrupt manifest: every writer/reader aborts nonzero and preserves
#     the file byte-for-byte; no poisoning re-backup is recorded
# ---------------------------------------------------------------------------
test_corrupt_manifest_writers() {
    local sandbox="/tmp/rollback-test-corrupt"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "CUSTOMIZED" > "$sandbox/etc/demo.conf"
    printf '{invalid json\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  is-enabled|is-active) exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_entry must abort on a corrupt manifest (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest preserved byte-for-byte after manifest_add_entry"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_service must abort on a corrupt manifest (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest preserved byte-for-byte after manifest_add_service"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_group must abort on a corrupt manifest (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest preserved byte-for-byte after manifest_add_group"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        remove_group_membership "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "remove_group_membership must abort on a corrupt manifest (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest preserved byte-for-byte after remove_group_membership"

    # backup_file_manifest_aware must abort BEFORE backing up, so the
    # customized file is not re-recorded as a pre-install "original".
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "backup_file_manifest_aware must abort on a corrupt manifest (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest preserved byte-for-byte after backup_file_manifest_aware"
    local backup_count
    backup_count="$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)"
    assert_eq "0" "$backup_count" "no poisoning re-backup is created for a corrupt manifest"
}

# ---------------------------------------------------------------------------
# 17. manifest_has_target distinguishes corrupt (rc=2) from absent (rc=1)
# ---------------------------------------------------------------------------
test_manifest_has_target_corrupt_vs_absent() {
    local sandbox="/tmp/rollback-test-hastarget"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    local has_rc_file="$sandbox/has.rc"
    run_has_target() {
        rm -f "$has_rc_file" "$sandbox/has.err"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rc=0
            manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || rc=$?
            echo "$rc" > "$2/has.rc"
        '
    }

    # no manifest file at all: absent
    run_has_target
    assert_eq "1" "$(cat "$has_rc_file")" "missing manifest is absent (rc=1)"

    # valid manifest without the target: absent
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    run_has_target
    assert_eq "1" "$(cat "$has_rc_file")" "untracked target is absent (rc=1)"

    # valid manifest with the target: tracked
    printf '{"version":"2.0","records":[{"target":"%s/etc/demo.conf","component":"demo","was_existing":true}]}' "$sandbox" \
        > "$sandbox/manifest/install-manifest.json"
    run_has_target
    assert_eq "0" "$(cat "$has_rc_file")" "tracked target is found (rc=0)"

    # corrupt manifest: distinct abort code, loudly reported
    printf '{invalid json\n' > "$sandbox/manifest/install-manifest.json"
    run_has_target
    assert_eq "2" "$(cat "$has_rc_file")" "corrupt manifest is distinct from absent (rc=2)"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/has.err")" "corrupt manifest is reported on stderr"
}

# ---------------------------------------------------------------------------
# 18. per-record isolation: one failing record (socket "backup") keeps its
#     record and fails the run, but its sibling is still restored
# ---------------------------------------------------------------------------
test_rollback_per_record_isolation() {
    local sandbox="/tmp/rollback-test-isolate"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL-A" > "$sandbox/etc/a.conf"
    echo "ORIGINAL-B" > "$sandbox/etc/b.conf"

    # back up the bad record first so it is processed first on rollback
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/b.conf" "demo"
        backup_file_manifest_aware "$2/etc/a.conf" "demo"
    '

    echo "CUSTOM-A" > "$sandbox/etc/a.conf"
    echo "CUSTOM-B" > "$sandbox/etc/b.conf"

    python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$sandbox/bad.sock"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/bad.sock" << 'EOF'
import json, sys
mp, sock = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"].endswith("/b.conf"):
        r["backup_path"] = sock
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback with a failing record must return nonzero (rc=$rc)"; fi
    assert_contains "Rollback failed" "$(cat "$sandbox/out.txt")" "failing record is reported loudly"
    assert_eq "ORIGINAL-A" "$(cat "$sandbox/etc/a.conf")" "sibling record still restored despite the failure"
    assert_eq "CUSTOM-B" "$(cat "$sandbox/etc/b.conf")" "bogus backup must not destroy the current target"

    local targets
    targets="$(python3 -c 'import json,sys; print(json.dumps([r["target"] for r in json.load(open(sys.argv[1])).get("records", [])]))' "$sandbox/manifest/install-manifest.json")"
    assert_contains "/b.conf" "$targets" "failed record is retained in the manifest"
    if printf '%s' "$targets" | grep -q "/a.conf"; then
        fail "successful sibling record must be dropped from the manifest"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 19. rollback of a component with no matching records warns (rc=0)
# ---------------------------------------------------------------------------
test_rollback_zero_match_warns() {
    local sandbox="/tmp/rollback-test-zeromatch"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "other"
    '

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "zero-match rollback warns but succeeds"
    assert_contains "no manifest records matched component" "$(cat "$sandbox/out.txt")" "zero-match rollback warns on stderr"
    assert_contains "nothing to rollback" "$(cat "$sandbox/out.txt")" "zero-match rollback says there is nothing to do"
    local records
    records="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$records" "other-component record is kept on a zero-match rollback"
}

# ---------------------------------------------------------------------------
# 20. meson install plan: introspect failure / invalid JSON must return
#     nonzero instead of silently recording nothing with rc=0
# ---------------------------------------------------------------------------
test_meson_plan_failure() {
    local sandbox="/tmp/rollback-test-planfail"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"

    printf '#!/usr/bin/env bash\necho "stub meson: introspect failed" >&2\nexit 1\n' > "$sandbox/stub/meson"
    chmod +x "$sandbox/stub/meson"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "failed meson introspect must return nonzero (rc=$rc)"; fi
    assert_contains "meson introspect failed" "$(cat "$sandbox/out.txt")" "introspect failure is reported loudly"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        local records
        records="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")"
        assert_eq "0" "$records" "failed introspect records nothing"
    else
        ok
    fi

    sandbox="/tmp/rollback-test-planbad"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{bad json\n' > "$sandbox/build/meson-info/intro-installed.json"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "invalid install plan JSON must return nonzero (rc=$rc)"; fi
    assert_contains "not valid JSON" "$(cat "$sandbox/out.txt")" "invalid install plan is reported loudly"

    # zero-destination plan {} records nothing and must fail
    sandbox="/tmp/rollback-test-planempty"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{}\n' > "$sandbox/build/meson-info/intro-installed.json"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "zero-destination install plan must return nonzero (rc=$rc)"; fi
    assert_contains "no destinations" "$(cat "$sandbox/out.txt")" "zero-destination install plan is reported loudly"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        fail "zero-destination install plan must not create a manifest"
    else
        ok
    fi

    # meson binary missing (PATH with only the tools backup.sh needs)
    sandbox="/tmp/rollback-test-plannobin"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/nobin"
    local cmd
    for cmd in mkdir dirname python3 date; do
        ln -s "$(command -v "$cmd")" "$sandbox/nobin/$cmd"
    done

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/nobin"
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "missing meson binary must return nonzero (rc=$rc)"; fi
    assert_contains "meson unavailable" "$(cat "$sandbox/out.txt")" "missing meson is reported loudly"
}

# ---------------------------------------------------------------------------
# 21. dry-run policy: corrupt manifest warns loudly but never aborts a
#     preview and never mutates (install aware, manifest_add_entry,
#     rollback)
# ---------------------------------------------------------------------------
test_dry_run_corrupt_policy() {
    local sandbox="/tmp/rollback-test-drycorrupt"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/demo.conf"
    printf '{invalid json\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    assert_eq "0" "$rc" "dry-run install preview must not abort on a corrupt manifest"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "dry-run install preview warns about the corrupt manifest"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run aware leaves the corrupt manifest untouched"
    local backup_count
    backup_count="$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)"
    assert_eq "0" "$backup_count" "dry-run aware creates no backup"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "dry-run manifest_add_entry stays a no-op success"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run manifest_add_entry leaves the manifest untouched"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run rollback must not abort on a corrupt manifest"
    assert_contains "Dry-run rollback" "$(cat "$sandbox/out.txt")" "dry-run rollback warns about the corrupt manifest"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run rollback leaves the corrupt manifest untouched"
}

# ---------------------------------------------------------------------------
# 22. dry-run rollback of a missing originally-existing target: rc=0, no
#     resurrection, no mutation
# ---------------------------------------------------------------------------
test_dry_run_rollback_missing_target() {
    local sandbox="/tmp/rollback-test-drymissing"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    rm "$sandbox/etc/demo.conf"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run rollback of a missing target succeeds as a preview"
    if [ ! -e "$sandbox/etc/demo.conf" ]; then
        ok
    else
        fail "dry-run rollback must not resurrect the missing target"
    fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run rollback does not mutate the manifest"
}

# ---------------------------------------------------------------------------
# 23. recorded (refreshed) backup deleted from disk: rollback must fail
#     and keep the record instead of globbing back to the older V1 backup
# ---------------------------------------------------------------------------
test_recorded_backup_deleted() {
    local sandbox="/tmp/rollback-test-stalebackup"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "V1" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "V2" > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo" 1
    '

    local v2backup
    v2backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    rm "$v2backup"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback with a deleted recorded backup must fail (rc=$rc)"; fi
    assert_contains "no backup was found" "$(cat "$sandbox/out.txt")" "deleted recorded backup is reported, not globbed around"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "target unchanged (V1 backup must not be restored)"
    local records
    records="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$records" "record kept when the recorded backup is gone"
}

# ---------------------------------------------------------------------------
# 24. directory targets restore atomically with inner symlinks preserved
#     (broken inner links included); a copy failure leaves the current
#     target directory intact and leaves no temp siblings behind
# ---------------------------------------------------------------------------
test_dir_restore_atomic() {
    local sandbox="/tmp/rollback-test-dirrestore"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/appdir/sub" "$sandbox/backups" "$sandbox/manifest"
    echo "INNER-ORIG" > "$sandbox/etc/appdir/inner.txt"
    echo "SUB-ORIG" > "$sandbox/etc/appdir/sub/deep.txt"
    ln -s inner.txt "$sandbox/etc/appdir/inner-link"
    ln -s missing-target "$sandbox/etc/appdir/broken-link"
    ln -s sub "$sandbox/etc/appdir/sub-link"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/appdir" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/appdir/inner.txt"
    echo "CHANGED" > "$sandbox/etc/appdir/sub/deep.txt"
    rm "$sandbox/etc/appdir/inner-link" "$sandbox/etc/appdir/broken-link" "$sandbox/etc/appdir/sub-link"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    assert_eq "INNER-ORIG" "$(cat "$sandbox/etc/appdir/inner.txt")" "directory restore brings back inner file"
    assert_eq "SUB-ORIG" "$(cat "$sandbox/etc/appdir/sub/deep.txt")" "directory restore brings back nested file"
    if [ -L "$sandbox/etc/appdir/inner-link" ] && [ "$(readlink "$sandbox/etc/appdir/inner-link")" = "inner.txt" ]; then ok; else fail "inner symlink restored as a symlink"; fi
    if [ -L "$sandbox/etc/appdir/broken-link" ] && [ "$(readlink "$sandbox/etc/appdir/broken-link")" = "missing-target" ]; then ok; else fail "broken inner symlink restored as a symlink"; fi
    if [ -L "$sandbox/etc/appdir/sub-link" ] && [ "$(readlink "$sandbox/etc/appdir/sub-link")" = "sub" ]; then ok; else fail "inner dir symlink restored as a symlink"; fi
    assert_eq "0" "$(find "$sandbox/etc" -name '.rollback-*' 2> /dev/null | wc -l)" "no temp siblings left after a successful dir restore"

    # copy failure: a fifo inside the backup dir must fail this record
    # (pre-walk rejects special files) with the target left intact
    sandbox="/tmp/rollback-test-dirsocket"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/appdir" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIG" > "$sandbox/etc/appdir/inner.txt"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/appdir" "demo"
    '

    local backupdir
    backupdir="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    sudo mkfifo "$backupdir/bad.fifo"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.txt"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "restore of a dir backup with a fifo entry must fail (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/appdir/inner.txt")" "failed atomic dir restore leaves the target intact"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "failed dir restore keeps its record"
    assert_eq "0" "$(find "$sandbox/etc" -name '.rollback-*' 2> /dev/null | wc -l)" "no temp siblings left after a failed dir restore"
}

# ---------------------------------------------------------------------------
# 25. malformed record/service types are isolated per-record (siblings
#     still restored, bad records kept, rc=1, no traceback abort); a
#     structurally corrupt "groups" aborts rollback before any mutation
# ---------------------------------------------------------------------------
test_malformed_types_isolation() {
    local sandbox="/tmp/rollback-test-malformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/a.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/a.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/a.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"].append({"target": 123, "component": "demo", "was_existing": True})
d.setdefault("services", []).append({"name": 123, "component": "demo", "was_enabled": True, "was_active": False})
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed records must fail the rollback run (rc=$rc)"; fi
    assert_contains "malformed" "$(cat "$sandbox/out.txt")" "malformed records are reported"
    if grep -q "Traceback" "$sandbox/out.txt"; then
        fail "malformed records must not abort the run with a traceback"
    else
        ok
    fi
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/a.conf")" "good sibling still restored despite malformed records"

    local records
    records="$(python3 -c 'import json,sys; print(json.dumps([r.get("target") for r in json.load(open(sys.argv[1])).get("records", [])]))' "$sandbox/manifest/install-manifest.json")"
    assert_contains "123" "$records" "malformed file record is kept"
    local services
    services="$(python3 -c 'import json,sys; print(json.dumps([s.get("name") for s in json.load(open(sys.argv[1])).get("services", [])]))' "$sandbox/manifest/install-manifest.json")"
    assert_contains "123" "$services" "malformed service record is kept"

    # groups-as-dict: structurally corrupt manifest aborts before mutation
    sandbox="/tmp/rollback-test-groupsdict"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/a.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/a.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/a.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["groups"] = {"bad": 1}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback must abort on a structurally corrupt groups value (rc=$rc)"; fi
    assert_contains "Error reading manifest" "$(cat "$sandbox/out.txt")" "groups-as-dict is reported as a corrupt manifest"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "groups-as-dict manifest preserved byte-for-byte"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/a.conf")" "no file mutation when the manifest is structurally corrupt"
}

# ---------------------------------------------------------------------------
# 26. service restore failure for a unit that still exists: logged, the
#     service record is kept, the run fails, files are still processed
# ---------------------------------------------------------------------------
test_service_restore_failure() {
    local sandbox="/tmp/rollback-test-svcfail"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  enable) echo "stub systemctl: enable denied" >&2; exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"
    # rollback runs its python under sudo, which resets PATH to
    # secure_path; stub sudo (exec preserving PATH, as in the cp-failure
    # test) so the stub systemctl above is the one subprocess finds.
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/demo.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": False})
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "failed systemctl enable for an existing unit must fail the run (rc=$rc)"; fi
    assert_contains "[FAILED] systemctl enable demo.service failed" "$(cat "$sandbox/out.txt")" "service failure is logged loudly"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "file records still processed after a service failure"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "failed service record is kept for retry"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "successful file record is dropped despite the service failure"
}

# ---------------------------------------------------------------------------
# 27. present target with no backup at all: rollback fails and keeps the
#     record (target left intact)
# ---------------------------------------------------------------------------
test_present_target_no_backup() {
    local sandbox="/tmp/rollback-test-presentnobackup"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    rm -rf "$sandbox/backups"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "present target without a backup must fail rollback (rc=$rc)"; fi
    assert_contains "no backup was found" "$(cat "$sandbox/out.txt")" "present target without backup is reported"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "present target left intact when no backup exists"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record kept when no backup exists"
}

# ---------------------------------------------------------------------------
# 28. dry-run rollback mirrors real structural manifest validation:
#     {"records":{}} warns in dry-run (rc=0, no mutation) just as a real
#     rollback would fail on it
# ---------------------------------------------------------------------------
test_dry_run_rollback_structural_corrupt() {
    local sandbox="/tmp/rollback-test-dryrecords"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    printf '{"records":{}}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run rollback preview succeeds despite structural corruption"
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry-run rollback warns on structurally corrupt records"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run rollback leaves the structurally corrupt manifest untouched"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "dry-run rollback does not touch the target"
}

# ---------------------------------------------------------------------------
# 29. shared target (reference-counted owners): both install orders x both
#     uninstall orders on a pre-existing file — the file persists with its
#     content until the LAST owner rolls back, then the original baseline
#     is restored
# ---------------------------------------------------------------------------
# Shared-ownership scenario helper (#46): install $2 then $3 as co-owners of
# the same target (mode $1: "existing" = pre-existing file restored at the
# end, "new" = created file removed at the end), then roll back $4 then $5.
# Asserts the file content and the manifest owners list at every stage.
run_shared_scenario() {
    local mode="$1" first="$2" second="$3" un_first="$4" un_second="$5"
    local slug="${mode}-${first}-${second}-${un_first}-${un_second}"
    local sandbox="/tmp/rollback-test-shared-${slug}"
    local target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    local was_existing="False"
    if [ "$mode" = "existing" ]; then
        echo "ORIGINAL" > "$target"
        was_existing="True"
    fi

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "$3"
    ' "$first"
    printf 'CUSTOM-%s\n' "$first" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "$3"
    ' "$second"
    printf 'CUSTOM-%s\n' "$second" > "$target"

    # Both installed: single record, both owners (in install order), first
    # owner in the legacy "component" field, was_existing from the FIRST
    # install preserved even though the file existed by the second install
    # in "new" mode, and a single baseline backup ("existing") or none
    # ("new", there was nothing to back up).
    assert_eq "[\"$first\", \"$second\"]|$first|$was_existing" "$(manifest_shared_summary "$sandbox" "$target")" "shared ($slug): owners after both installs"
    local backup_count=0
    if [ "$mode" = "existing" ]; then
        backup_count=1
    fi
    assert_eq "$backup_count" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "shared ($slug): baseline backup count after both installs"
    assert_eq "CUSTOM-$second" "$(cat "$target")" "shared ($slug): content after both installs"

    local remaining="$second"
    if [ "$un_first" = "$second" ]; then
        remaining="$first"
    fi
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "$3"
    ' "$un_first")"
    assert_eq "0" "$rc" "shared ($slug): first uninstall succeeds"
    assert_contains "still owned by $remaining" "$(cat "$sandbox/out.txt")" "shared ($slug): first uninstall logs the remaining owner"
    assert_eq "CUSTOM-$second" "$(cat "$target")" "shared ($slug): file persists after first uninstall"
    assert_eq "[\"$remaining\"]|$remaining|$was_existing" "$(manifest_shared_summary "$sandbox" "$target")" "shared ($slug): owners after first uninstall"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "$3"
    ' "$un_second")"
    assert_eq "0" "$rc" "shared ($slug): last-owner uninstall succeeds"
    if [ "$mode" = "existing" ]; then
        assert_eq "ORIGINAL" "$(cat "$target")" "shared ($slug): last owner restores the original"
    else
        if [ ! -e "$target" ]; then ok; else fail "shared ($slug): last owner removes the created file"; fi
    fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "shared ($slug): record dropped after last owner"
}

test_shared_existing_both_orders() {
    run_shared_scenario "existing" "audio" "power" "audio" "power"
    run_shared_scenario "existing" "audio" "power" "power" "audio"
    run_shared_scenario "existing" "power" "audio" "power" "audio"
    run_shared_scenario "existing" "power" "audio" "audio" "power"
}

# ---------------------------------------------------------------------------
# 30. shared newly-created file: persists until the last owner rolls back,
#     then is removed (both install orders, opposite uninstall orders)
# ---------------------------------------------------------------------------
test_shared_new_file_last_owner_removes() {
    run_shared_scenario "new" "audio" "power" "power" "audio"
    run_shared_scenario "new" "power" "audio" "audio" "power"
}

# ---------------------------------------------------------------------------
# 31. same-component reinstall: single baseline backup, owners unchanged
#     (solo, and as one of two co-owners)
# ---------------------------------------------------------------------------
test_shared_same_component_reinstall() {
    local sandbox="/tmp/rollback-test-shared-reinstall"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    local i
    for i in 1 2 3; do
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/shared.conf" "audio"
        '
        printf 'CUSTOM-%s\n' "$i" > "$sandbox/etc/shared.conf"
    done

    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "solo reinstall: owners unchanged, no duplicate owner"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "solo reinstall: single baseline backup"
    assert_eq "CUSTOM-3" "$(cat "$sandbox/etc/shared.conf")" "solo reinstall: latest deployed content in place"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/shared.conf")" "solo reinstall: rollback restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "solo reinstall: record dropped"

    # Co-owned: reinstalling one owner must not duplicate or drop owners.
    sandbox="/tmp/rollback-test-shared-reinstall-co"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-P" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A2" > "$sandbox/etc/shared.conf"

    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "co-owner reinstall: owners unchanged"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "co-owner reinstall: single baseline backup"
    assert_eq "CUSTOM-A2" "$(cat "$sandbox/etc/shared.conf")" "co-owner reinstall: latest deployed content in place"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM-A2" "$(cat "$sandbox/etc/shared.conf")" "co-owner reinstall: file persists after non-owner-first rollback"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "co-owner reinstall: remaining owner recorded"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/shared.conf")" "co-owner reinstall: last owner restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "co-owner reinstall: record dropped"
}

# ---------------------------------------------------------------------------
# 32. legacy manifest records (only "component", no "components"): rollback
#     by that component works, rollback by another component is a no-op
#     keeping the file, and a legacy record gains co-owners on install
# ---------------------------------------------------------------------------
test_shared_legacy_manifest() {
    # Pre-existing file: non-owner rollback no-ops, owner restores.
    local sandbox="/tmp/rollback-test-shared-legacy"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/legacy.conf"
    echo "CUSTOM" > "$sandbox/etc/legacy.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","was_existing":true,"backup_path":"%s"}],"services":[],"groups":[]}' \
        "$sandbox/etc/legacy.conf" "$sandbox/backups/manual/legacy.conf" > "$sandbox/manifest/install-manifest.json"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "legacy existing: non-owner rollback succeeds as a no-op"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/legacy.conf")" "legacy existing: non-owner rollback keeps the file"
    assert_eq "null|audio|True" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/legacy.conf")" "legacy existing: non-owner rollback keeps the record"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/legacy.conf")" "legacy existing: owner rollback restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "legacy existing: record dropped"

    # Newly-created file: non-owner rollback no-ops, owner removes.
    sandbox="/tmp/rollback-test-shared-legacy-new"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/legacy-new.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"power","was_existing":false,"backup_path":""}],"services":[],"groups":[]}' \
        "$sandbox/etc/legacy-new.conf" > "$sandbox/manifest/install-manifest.json"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "legacy new: non-owner rollback succeeds as a no-op"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/legacy-new.conf")" "legacy new: non-owner rollback keeps the file"
    assert_eq "null|power|False" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/legacy-new.conf")" "legacy new: non-owner rollback keeps the record"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    if [ ! -e "$sandbox/etc/legacy-new.conf" ]; then ok; else fail "legacy new: owner rollback removes the created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "legacy new: record dropped"

    # A second component installing over a legacy record becomes a
    # co-owner (components materializes, legacy component/first owner and
    # the baseline are preserved, no re-backup).
    sandbox="/tmp/rollback-test-shared-legacy-co"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/legacy-co.conf"
    echo "CUSTOM-A" > "$sandbox/etc/legacy-co.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","was_existing":true,"backup_path":"%s"}],"services":[],"groups":[]}' \
        "$sandbox/etc/legacy-co.conf" "$sandbox/backups/manual/legacy-co.conf" > "$sandbox/manifest/install-manifest.json"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/legacy-co.conf" "power"
    '
    echo "CUSTOM-P" > "$sandbox/etc/legacy-co.conf"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/legacy-co.conf")" "legacy co-owner: owners materialized, first owner kept"
    assert_eq "1" "$(find "$sandbox/backups" -name legacy-co.conf 2> /dev/null | wc -l)" "legacy co-owner: no re-backup"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "CUSTOM-P" "$(cat "$sandbox/etc/legacy-co.conf")" "legacy co-owner: file persists after first owner rollback"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/legacy-co.conf")" "legacy co-owner: remaining owner recorded"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/legacy-co.conf")" "legacy co-owner: last owner restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "legacy co-owner: record dropped"
}

# ---------------------------------------------------------------------------
# 33. force refresh: baseline backup updated to the current (package
#     upgraded) file, co-owners preserved; last-owner rollback restores
#     the refreshed baseline, not the first-install original
# ---------------------------------------------------------------------------
test_shared_force_refresh_preserves_owners() {
    local sandbox="/tmp/rollback-test-shared-force"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    # Package upgrade reverts the file to a new package-provided V2; the
    # audio installer refreshes its baseline backup (force) before
    # redeploying. Owners must survive the refresh.
    echo "V2" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio" 1
    '
    echo "CUSTOM-FINAL" > "$sandbox/etc/shared.conf"

    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "force refresh: co-owners preserved"
    local v2backup
    v2backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "V2" "$(cat "$v2backup")" "force refresh: baseline backup now holds V2"
    assert_eq "2" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "force refresh: V1 and V2 backups both on disk"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM-FINAL" "$(cat "$sandbox/etc/shared.conf")" "force refresh: file persists after first owner rollback"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "force refresh: remaining owner recorded"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "V2" "$(cat "$sandbox/etc/shared.conf")" "force refresh: last owner restores the refreshed V2 baseline"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "force refresh: record dropped"

    # Force refresh by a component that is not yet an owner appends it
    # while preserving the existing owner (no silent transfer).
    sandbox="/tmp/rollback-test-shared-force-new"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "V2" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power" 1
    '
    echo "CUSTOM-FINAL" > "$sandbox/etc/shared.conf"

    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "force refresh by non-owner: existing owner preserved, caller appended"
    v2backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "V2" "$(cat "$v2backup")" "force refresh by non-owner: baseline backup now holds V2"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "CUSTOM-FINAL" "$(cat "$sandbox/etc/shared.conf")" "force refresh by non-owner: file persists after original owner rollback"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "force refresh by non-owner: remaining owner recorded"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "V2" "$(cat "$sandbox/etc/shared.conf")" "force refresh by non-owner: last owner restores the refreshed V2 baseline"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "force refresh by non-owner: record dropped"
}

# ---------------------------------------------------------------------------
# 34. dry-run with a co-owner: rollback preview and co-owner registration
#     preview mutate nothing (manifest byte-for-byte, file, backups)
# ---------------------------------------------------------------------------
test_shared_dry_run_coowner() {
    local sandbox="/tmp/rollback-test-shared-dryrun"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-P" > "$sandbox/etc/shared.conf"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "dry-run shared rollback succeeds as a preview"
    assert_eq "CUSTOM-P" "$(cat "$sandbox/etc/shared.conf")" "dry-run shared rollback leaves the file untouched"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run shared rollback leaves the manifest untouched"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "dry-run shared rollback keeps both owners recorded"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "$3"
    ' "graphics")"
    assert_eq "0" "$rc" "dry-run co-owner registration succeeds as a preview"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run co-owner registration leaves the manifest untouched"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "dry-run co-owner registration creates no backup"
}

# ---------------------------------------------------------------------------
# 35. malformed "components" on rollback: isolated per-record failure —
#     the bad record is kept and fails the run, siblings still restored
# ---------------------------------------------------------------------------
test_shared_malformed_components_isolation() {
    local sandbox="/tmp/rollback-test-shared-malformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL-A" > "$sandbox/etc/a.conf"
    echo "ORIGINAL-B" > "$sandbox/etc/b.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/b.conf" "demo"
        backup_file_manifest_aware "$2/etc/a.conf" "demo"
    '
    echo "CUSTOM-A" > "$sandbox/etc/a.conf"
    echo "CUSTOM-B" > "$sandbox/etc/b.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"].endswith("/b.conf"):
        r["components"] = [123]
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed components must fail the rollback run (rc=$rc)"; fi
    assert_contains "components is not a list" "$(cat "$sandbox/out.txt")" "malformed components are reported"
    if grep -q "Traceback" "$sandbox/out.txt"; then
        fail "malformed components must not abort the run with a traceback"
    else
        ok
    fi
    assert_eq "ORIGINAL-A" "$(cat "$sandbox/etc/a.conf")" "good sibling still restored despite malformed components"
    assert_eq "CUSTOM-B" "$(cat "$sandbox/etc/b.conf")" "malformed record target left intact"
    assert_eq "[123]|demo|True" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/b.conf")" "malformed record kept unchanged"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "only the malformed record remains"
}

# ---------------------------------------------------------------------------
# 36. malformed "components" in writers/readers: manifest_has_target
#     reports corrupt (rc=2) and backup/manifest_add_entry abort before
#     backing up or touching the manifest
# ---------------------------------------------------------------------------
test_shared_malformed_components_writers() {
    local sandbox="/tmp/rollback-test-shared-malformed-writer"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/demo.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","components":"power","was_existing":true,"backup_path":""}],"services":[],"groups":[]}' \
        "$sandbox/etc/demo.conf" > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local has_rc_file="$sandbox/has.rc"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rc=0
        manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || rc=$?
        echo "$rc" > "$2/has.rc"
    '
    assert_eq "2" "$(cat "$has_rc_file")" "malformed components is corrupt for manifest_has_target (rc=2)"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/has.err")" "malformed components is reported on stderr"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "power"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "aware install must abort on malformed components (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "aware abort preserves the manifest byte-for-byte"
    assert_eq "0" "$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)" "aware abort creates no backup"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "power" "1" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_entry must abort on malformed components (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest_add_entry abort preserves the manifest byte-for-byte"
}

# ---------------------------------------------------------------------------
# 37. graphics skip-path dependency registration (fix-graphics.sh else
#     branch sequence): power deployed the modprobe file first, graphics
#     finds correct content and registers as dependency co-owner only
#     because the file is already tracked; a power-only uninstall then
#     keeps the file. An untracked correct file stays unclaimed.
# ---------------------------------------------------------------------------
test_shared_graphics_skip_registration() {
    local sandbox="/tmp/rollback-test-shared-graphics-skip"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    # Power deploys first (file absent at backup time).
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-POWER" > "$sandbox/etc/shared.conf"

    # Graphics skip-path sequence, mirroring fix-graphics.sh: content is
    # already correct, so no deploy — register dependency ownership only
    # if the target is already tracked (manifest_has_target rc=0).
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        has_rc=0
        manifest_has_target "$2/etc/shared.conf" || has_rc=$?
        if [ "$has_rc" -eq 0 ]; then
            backup_file_manifest_aware "$2/etc/shared.conf" "graphics"
        fi
    '

    assert_eq '["power", "graphics"]|power|False' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "graphics skip: dependency co-owner registered on tracked file"
    assert_eq "0" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "graphics skip: registration creates no backup"
    assert_eq "CUSTOM-POWER" "$(cat "$sandbox/etc/shared.conf")" "graphics skip: registration does not redeploy the file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM-POWER" "$(cat "$sandbox/etc/shared.conf")" "graphics skip: power-only uninstall keeps the file graphics depends on"
    assert_eq '["graphics"]|graphics|False' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "graphics skip: graphics remains sole owner"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "graphics"
    '
    if [ ! -e "$sandbox/etc/shared.conf" ]; then ok; else fail "graphics skip: graphics rollback removes the power-created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "graphics skip: record dropped"

    # Untracked file with correct content: the same sequence must not
    # claim it (no manifest record created, file untouched).
    sandbox="/tmp/rollback-test-shared-graphics-untracked"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        has_rc=0
        manifest_has_target "$2/etc/shared.conf" || has_rc=$?
        if [ "$has_rc" -eq 0 ]; then
            backup_file_manifest_aware "$2/etc/shared.conf" "graphics"
        fi
    '

    assert_eq "CUSTOM-USER" "$(cat "$sandbox/etc/shared.conf")" "graphics skip untracked: user file untouched"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "graphics skip untracked: no manifest record must be created"; fi
}

# ---------------------------------------------------------------------------
# 38. out-of-scope shared record: rollback by one owner leaves the record
#     wholly untouched (owners intact, manifest byte-identical, rc=0 like
#     sole-owner out-of-scope records in #40)
# ---------------------------------------------------------------------------
test_shared_out_of_scope_untouched() {
    local sandbox="/tmp/rollback-test-shared-scope"
    local target="/var/log/rollback-test-shared-scope.conf"
    rm -rf "$sandbox"
    rm -f "$target"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio", "power"], "was_existing": True, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "out-of-scope shared: rollback by one owner succeeds as a no-op"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "out-of-scope shared: skip is reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "out-of-scope shared: manifest byte-identical (owners not mutated)"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "out-of-scope shared: both owners intact"
    assert_eq "CUSTOM" "$(cat "$target")" "out-of-scope shared: file untouched"
    rm -f "$target"
}

# ---------------------------------------------------------------------------
# 39. dry-run rollback validator mirrors the real components check:
#     malformed "components" warns (preview rc=0) and mutates nothing
# ---------------------------------------------------------------------------
test_shared_dry_run_malformed_components() {
    local sandbox="/tmp/rollback-test-shared-drymalformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/shared.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"][0]["components"] = [123]
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run malformed components: preview succeeds"
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry-run malformed components: validator warns"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run malformed components: manifest untouched"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "dry-run malformed components: file untouched"
}

# ---------------------------------------------------------------------------
# 40. empty "components" list falls back to legacy [component]; rollback
#     "all" on a shared record restores/removes once and drops the record
# ---------------------------------------------------------------------------
test_shared_empty_components_and_rollback_all() {
    local sandbox="/tmp/rollback-test-shared-emptycomp"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/shared.conf"
    echo "CUSTOM" > "$sandbox/etc/shared.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","components":[],"was_existing":true,"backup_path":"%s"}],"services":[],"groups":[]}' \
        "$sandbox/etc/shared.conf" "$sandbox/backups/manual/shared.conf" > "$sandbox/manifest/install-manifest.json"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "empty components: non-owner rollback is a no-op"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "empty components: non-owner keeps the file"
    assert_eq '[]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "empty components: record kept as-is"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/shared.conf")" "empty components: legacy owner rollback restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "empty components: record dropped"

    # Rollback "all" on a shared pre-existing file.
    sandbox="/tmp/rollback-test-shared-all-existing"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-P" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/shared.conf")" "rollback all existing: original restored once"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "rollback all existing: record dropped"

    # Rollback "all" on a shared newly-created file.
    sandbox="/tmp/rollback-test-shared-all-new"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-P" > "$sandbox/etc/shared.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    '
    if [ ! -e "$sandbox/etc/shared.conf" ]; then ok; else fail "rollback all new: created file removed"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "rollback all new: record dropped"
}

# ---------------------------------------------------------------------------
# 41. duplicate owners in a hand-written record are deduplicated across
#     install (same-component reinstall, then a new component appends)
# ---------------------------------------------------------------------------
test_shared_duplicate_owners_dedup() {
    local sandbox="/tmp/rollback-test-shared-dupowners"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/shared.conf"
    echo "CUSTOM" > "$sandbox/etc/shared.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/shared.conf" "$sandbox/backups/manual/shared.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio", "audio", "power", "audio"], "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "duplicate owners: deduplicated on same-component reinstall"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "duplicate owners: still one record"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "graphics"
    '
    assert_eq '["audio", "power", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "duplicate owners: new component appends after dedupe"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/shared.conf")" "duplicate owners: rollback all restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "duplicate owners: record dropped"
}

# ---------------------------------------------------------------------------
# 42. duplicate-target records collapse first-wins on install: owners are
#     unioned, but the FIRST record baseline (backup_path) is kept and is
#     what the last owner restores
# ---------------------------------------------------------------------------
test_shared_duplicate_target_first_wins() {
    local sandbox="/tmp/rollback-test-shared-duptarget"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$sandbox/etc/shared.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/shared.conf" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": first},
    {"target": target, "component": "power", "components": ["power"], "was_existing": True, "backup_path": second},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "graphics"
    '

    assert_eq "1" "$(manifest_record_count "$sandbox")" "duplicate target: collapsed to one record on install"
    assert_eq '["audio", "power", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "duplicate target: owners unioned in record order"
    local backup_path
    backup_path="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "$sandbox/backups/first/shared.conf" "$backup_path" "duplicate target: first baseline backup_path kept"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "graphics"
    '
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "duplicate target: file persists after graphics rollback"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "duplicate target: file persists after power rollback"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "FIRST" "$(cat "$sandbox/etc/shared.conf")" "duplicate target: last owner restores the first baseline, not the second"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "duplicate target: record dropped"
}

# ---------------------------------------------------------------------------
# 43. components=[""] (empty-string owner) is malformed on rollback:
#     isolated failure, record and file kept
# ---------------------------------------------------------------------------
test_shared_empty_string_owner_malformed() {
    local sandbox="/tmp/rollback-test-shared-emptyowner"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/shared.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"][0]["components"] = [""]
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "empty-string owner must fail the rollback run (rc=$rc)"; fi
    assert_contains "components is not a list" "$(cat "$sandbox/out.txt")" "empty-string owner is reported as malformed components"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "empty-string owner: file left intact"
    assert_eq '[""]|demo|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "empty-string owner: record kept unchanged"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "empty-string owner: record retained for retry"
}

# ---------------------------------------------------------------------------
# 44. user-scoped records (#48): a record with user=alice rolls back a
#     target under /home/alice/ (recorded by the aware writer with the
#     user field); a user=bob record for the same home, and a no-user
#     (system) record for /home/alice/, stay out of scope and kept;
#     a user=root record rolls back under /root/
# ---------------------------------------------------------------------------
test_user_scoped_records() {
    # Hermeticity guard: a pre-existing /home/alice with non-test
    # content is a real home on this host — refuse to run case 44
    # against it rather than risk clobbering personal files.
    if alice_home_has_non_test_content; then
        fail "refusing to run case 44: /home/alice has non-test content"
        return 0
    fi
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice

    # alice record via the writer: user field recorded, rollback restores.
    local sandbox="/tmp/rollback-test-user-alice"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    local target="/home/alice/cros-test48.conf"
    sudo rm -f "$target"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"

    local rec_user rec_backup
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "user-scoped: aware writer records the user field"
    rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "ORIGINAL" "$(cat "$rec_backup")" "user-scoped: recorded backup holds the original bytes"

    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "user-scoped: alice record under /home/alice/ is restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "user-scoped: alice record dropped after rollback"
    # Ownership fallback: the target/backup above are root-owned
    # (created via sudo tee + cp -a as root), so a root rollback must
    # chown the restore to the record owner (uid AND gid). Assertable
    # only with a real alice account; a root run without one is a
    # broken fixture (CI creates alice) and fails hard instead of
    # passing silently. The non-root path keeps the ok placeholder.
    if [ "$(id -u)" = "0" ]; then
        if id alice > /dev/null 2>&1; then
            assert_eq "$(id -u alice)" "$(stat -c %u "$target")" "user-scoped: root-owned backup restored with the record owner uid"
            assert_eq "$(id -g alice)" "$(stat -c %g "$target")" "user-scoped: root-owned backup restored with the record owner gid"
        else
            fail "user-scoped: root run requires a real alice account for the ownership assert (id alice failed)"
        fi
    else
        ok
    fi
    sudo rm -f "$target"

    # user=bob record targeting alice home: out of scope, wholly kept.
    sandbox="/tmp/rollback-test-user-bob"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest"
    target="/home/alice/cros-test48-bob.conf"
    sudo rm -f "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/bob.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/bob.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "bob", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "user=bob mismatch: rollback succeeds as an out-of-scope no-op"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "user=bob mismatch: skip is reported"
    assert_eq "CUSTOM" "$(cat "$target")" "user=bob mismatch: alice-home file untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "user=bob mismatch: record kept"
    sudo rm -f "$target"

    # No-user (system) record targeting /home/alice/: out of scope as before.
    sandbox="/tmp/rollback-test-user-none"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest"
    target="/home/alice/cros-test48-none.conf"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/none.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/none.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "no-user /home record: rollback succeeds as an out-of-scope no-op"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "no-user /home record: skip is reported"
    assert_eq "CUSTOM" "$(cat "$target")" "no-user /home record: file untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "no-user /home record: record kept"
    sudo rm -f "$target"

    # user=root record under /root/: in scope, restored.
    sandbox="/tmp/rollback-test-user-root"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest"
    target="/root/cros-test48-root.conf"
    sudo rm -f "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/root.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/root.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "root", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "user=root: record under /root/ is restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "user=root: record dropped after rollback"
    sudo rm -f "$target"

    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 45. malformed user (#48): writers refuse an invalid user argument
#     before backing up or touching the manifest; a hand-written
#     non-string user record fails per-record on rollback (sibling
#     restored, bad record kept) and warns in the dry-run validator
# ---------------------------------------------------------------------------
test_user_malformed() {
    local sandbox="/tmp/rollback-test-user-malformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    echo "BAD-ORIGINAL" > "$sandbox/etc/bad.conf"

    # Good sibling is a plain system record under the sandbox prefix.
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/bad.conf" "demo" 0 "../evil"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "aware must refuse a malformed user argument (rc=$rc)"; fi
    assert_contains "Invalid user" "$(cat "$sandbox/out.txt")" "malformed user argument is reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "malformed user: manifest untouched by aware"
    assert_eq "0" "$(find "$sandbox/backups" -name bad.conf 2> /dev/null | wc -l)" "malformed user: no backup created for the refused record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/bad.conf" "demo" "1" "" "" "9bad"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_entry must refuse a malformed user argument (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "malformed user: manifest untouched by manifest_add_entry"

    # Hand-written non-string user: per-record isolation on rollback.
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "CUSTOMBAD" > "$sandbox/etc/bad.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/bad.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": target, "component": "demo", "components": ["demo"], "user": 123, "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed user record must fail the rollback run (rc=$rc)"; fi
    assert_contains "user is not a valid username" "$(cat "$sandbox/out.txt")" "malformed user record is reported"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "malformed user: good sibling still restored"
    assert_eq "CUSTOMBAD" "$(cat "$sandbox/etc/bad.conf")" "malformed user: bad record target left intact"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "only the malformed-user record remains"

    # Dry-run validator mirrors the user check: warns, rc=0, no mutation.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run malformed user: preview succeeds"
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry-run malformed user: validator warns"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run malformed user: manifest untouched"
}

# ---------------------------------------------------------------------------
# 46. force refresh of a user-scoped record WITHOUT a user argument
#     preserves the existing "user" scope (only a non-empty user
#     re-scopes): the refreshed baseline restores under /home/<user>/
# ---------------------------------------------------------------------------
test_user_force_refresh_preserves_user() {
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice

    local sandbox="/tmp/rollback-test-user-force"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    local target="/home/alice/cros-test48-force.conf"
    sudo rm -f "$target"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"

    # Current file becomes the new baseline via a package-style
    # revert; refresh WITHOUT a user argument must keep user=alice.
    printf 'V2\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 1
    ' "$target"

    local rec_user rec_backup
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "force refresh without user: existing user scope preserved"
    rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "V2" "$(cat "$rec_backup")" "force refresh without user: baseline updated to V2"

    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "V2" "$(cat "$target")" "force refresh without user: rollback restores V2 under /home/alice/"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "force refresh without user: record dropped after rollback"
    sudo rm -f "$target"

    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 47. production default prefix: /var/lib/alsa/ is in lib/backup.sh's
#     built-in allowed prefixes, so an audio record for asound.state
#     rolls back with CROS_ENABLEMENT_ALLOWED_PREFIXES UNSET (only the
#     backup/manifest dirs are sandboxed). Removing the default prefix
#     from backup.sh must turn this case red.
# ---------------------------------------------------------------------------
test_production_default_alsa_prefix() {
    local target="/var/lib/alsa/asound.state"
    local marker="cros-test47-marker"
    # Guard: a real alsactl state file (normal on a dev host) has no
    # test marker — skip rather than touch it. The root CI container
    # has no such file, so the fixture is created there.
    if [ -e "$target" ] && ! grep -qxF "$marker" "$target" 2> /dev/null; then
        echo "SKIP: case 47: $target exists without the $marker test marker; leaving the real file untouched"
        ok
        return 0
    fi
    if [ ! -d /var/lib/alsa ]; then
        TEST_CREATED_ALSA_DIR=1
    fi
    if ! sudo mkdir -p /var/lib/alsa 2> /dev/null; then
        echo "SKIP: case 47: /var/lib/alsa is not writable even via sudo"
        ok
        return 0
    fi

    # Phase 1: pre-existing asound.state is restored from its backup.
    local sandbox
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/backups/manual"
    # Trap cleanup gate: set before the suite tees anything (the
    # marker file here, CUSTOM-47 and ALSACTL-CREATED below), so an
    # abort in any window is still cleaned up — and only then.
    TEST_ASOUND_SUITE_WRITTEN=1
    printf '%s\nORIGINAL-47\n' "$marker" | sudo tee "$target" > /dev/null
    printf '%s\nORIGINAL-47\n' "$marker" > "$sandbox/backups/manual/asound.state"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/asound.state" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    printf 'CUSTOM-47\n' | sudo tee "$target" > /dev/null

    local rc
    rc="$(run_sandboxed_no_allowed_prefixes_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "default prefix: rollback of /var/lib/alsa/asound.state succeeds with no allowed-prefixes override"
    assert_contains "RESTORING PREVIOUS BACKUP" "$(cat "$sandbox/out.txt")" "default prefix: asound.state actually restored (not skipped out of scope)"
    assert_eq "$(printf '%s\nORIGINAL-47' "$marker")" "$(cat "$target")" "default prefix: asound.state restored to the original bytes"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "default prefix: record dropped after rollback"

    # Phase 2: was_existing=false variant — the alsactl-created file
    # is removed on rollback.
    sudo rm -f "$target"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": False, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    printf 'ALSACTL-CREATED\n' | sudo tee "$target" > /dev/null

    rc="$(run_sandboxed_no_allowed_prefixes_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "default prefix: was_existing=false rollback succeeds with no allowed-prefixes override"
    if [ ! -e "$target" ]; then
        ok
    else
        fail "default prefix: alsactl-created asound.state removed on rollback"
    fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "default prefix: was_existing=false record dropped after rollback"
}

# ---------------------------------------------------------------------------
# 48. pw_dir home vs fallback home: carol's pw_dir is /var/home/carol
#     (not /home/carol), so only the pw_dir branch can scope her
#     record; a record for the account-less ghost999 resolves via the
#     KeyError fallback to /home/ghost999/
# ---------------------------------------------------------------------------
test_user_pw_dir_and_ghost_fallback() {
    # carol subcase: distinguishable only when pw_dir != /home/<user>.
    local target="/var/home/carol/x.conf"
    local carol_proceed=0
    # Recorded before any suite useradd/mkdir: cleanup below (and the
    # trap) may rm -rf the dir only when the suite created it; a
    # pre-existing dir loses only the suite's own x.conf (+ rmdir).
    if [ -e /var/home/carol ]; then
        TEST_CAROL_DIR_PREEXISTED=1
    fi
    if [ -e "$target" ]; then
        echo "SKIP: case 48 carol: $target already exists"
        ok
    elif [ "$(id -u)" != "0" ]; then
        echo "SKIP: case 48 carol: not running as root (useradd unavailable to the suite)"
        ok
    elif id carol > /dev/null 2>&1; then
        if [ "$(getent passwd carol | cut -d: -f6)" = "/var/home/carol" ]; then
            carol_proceed=1
        else
            echo "SKIP: case 48 carol: pre-existing carol home is not /var/home/carol"
            ok
        fi
    elif ! command -v useradd > /dev/null 2>&1; then
        echo "SKIP: case 48 carol: useradd unavailable"
        ok
    elif useradd -M -d /var/home/carol carol 2> /dev/null; then
        TEST_CREATED_CAROL=1
        carol_proceed=1
    else
        echo "SKIP: case 48 carol: useradd failed"
        ok
    fi

    if [ "$carol_proceed" = "1" ]; then
        local sandbox
        make_test_sandbox
        sandbox="$LAST_TEST_SANDBOX"
        if [ "$TEST_CAROL_DIR_PREEXISTED" != "1" ]; then
            TEST_CREATED_CAROL_DIR=1
        fi
        sudo mkdir -p /var/home/carol
        TEST_CREATED_CAROL_FILE=1
        printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$3" "audio" 0 "carol"
        ' "$target"

        local rec_user
        rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
        assert_eq "carol" "$rec_user" "pw_dir home: aware writer records user=carol for the /var/home/carol target"

        printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        '
        assert_eq "ORIGINAL" "$(cat "$target")" "pw_dir home: rollback restores under pw_dir /var/home/carol (the /home/carol fallback would not match)"
        assert_eq "0" "$(manifest_record_count "$sandbox")" "pw_dir home: record dropped after rollback"
        assert_eq "$(id -u carol)" "$(stat -c %u "$target")" "pw_dir home: restored file owned by the carol uid"
        assert_eq "$(id -g carol)" "$(stat -c %g "$target")" "pw_dir home: restored file owned by the carol gid"

        sudo rm -f "$target"
        if [ "$TEST_CREATED_CAROL" = "1" ]; then
            sudo userdel carol 2> /dev/null || true
            TEST_CREATED_CAROL=0
        fi
        if [ "$TEST_CREATED_CAROL_DIR" = "1" ]; then
            sudo rm -rf /var/home/carol 2> /dev/null || true
        elif [ "$TEST_CAROL_DIR_PREEXISTED" = "1" ]; then
            sudo rmdir /var/home/carol 2> /dev/null || true
        fi
    fi

    # ghost999 subcase: no account, so scope resolution takes the
    # KeyError fallback prefix /home/ghost999/.
    target="/home/ghost999/g.conf"
    if [ "$(id -u)" != "0" ]; then
        echo "SKIP: case 48 ghost999: not running as root"
        ok
    elif id ghost999 > /dev/null 2>&1; then
        echo "SKIP: case 48 ghost999: account unexpectedly exists (fallback untestable)"
        ok
    elif [ -e "$target" ]; then
        echo "SKIP: case 48 ghost999: $target already exists"
        ok
    else
        local gsandbox
        make_test_sandbox
        gsandbox="$LAST_TEST_SANDBOX"
        mkdir -p "$gsandbox/backups/manual"
        if [ ! -d /home/ghost999 ]; then
            TEST_CREATED_GHOST_DIR=1
        fi
        sudo mkdir -p /home/ghost999
        printf 'ORIGINAL\n' > "$gsandbox/backups/manual/g.conf"
        TEST_CREATED_GHOST_FILE=1
        printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
        sudo python3 - "$gsandbox/manifest/install-manifest.json" "$target" "$gsandbox/backups/manual/g.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "ghost999", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

        local rc
        rc="$(run_sandboxed_capture "$gsandbox" "$gsandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        ')"
        assert_eq "0" "$rc" "ghost user fallback: rollback of the user=ghost999 record succeeds via the /home/<user> fallback"
        assert_eq "ORIGINAL" "$(cat "$target")" "ghost user fallback: /home/ghost999 target restored"
        assert_eq "0" "$(manifest_record_count "$gsandbox")" "ghost user fallback: record dropped after rollback"

        sudo rm -f "$target"
        if [ "$TEST_CREATED_GHOST_DIR" = "1" ]; then
            sudo rmdir /home/ghost999 2> /dev/null || true
        fi
    fi
}

# ---------------------------------------------------------------------------
# 49. malformed-user extensions: manifest_has_target rc=2 readers, a
#     hand-written rollback isolation table (string-invalid users),
#     user="" normalisation to system, and the valid edge user a-1
# ---------------------------------------------------------------------------
test_malformed_user_extensions() {
    local sandbox
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"

    local rc
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "9bad", "was_existing": True, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "malformed user reader: manifest_has_target is rc=2 on a user=9bad-only manifest"
    assert_contains '"user" is not a valid username' "$(cat "$sandbox/out.txt")" "malformed user reader: user=9bad reported as corrupt"

    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": 123, "was_existing": True, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "malformed user reader: manifest_has_target is rc=2 on a user=123-only manifest"
    assert_contains '"user" is not a valid username' "$(cat "$sandbox/out.txt")" "malformed user reader: user=123 reported as corrupt"

    # Isolation table: string-invalid users fail per-record (target
    # intact, record kept, overall rc=1); the good sibling listed
    # after them is still restored.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-9BAD\n' > "$sandbox/etc/bad9.conf"
    printf 'CUSTOM-EVIL\n' > "$sandbox/etc/evil.conf"
    printf 'CUSTOM-CAP\n' > "$sandbox/etc/cap.conf"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/good.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/good.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]

def rec(name, user, backup):
    r = {"target": os.path.join(root, "etc", name), "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup}
    if user is not None:
        r["user"] = user
    return r

records = [
    rec("bad9.conf", "9bad", ""),
    rec("evil.conf", "../evil", ""),
    rec("cap.conf", "Alice", ""),
    rec("good.conf", None, os.path.join(root, "backups", "manual", "good.conf")),
]
d = {"version": "2.0", "records": records, "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "malformed user table: overall rollback rc=1 (per-record failures)"
    assert_contains "user is not a valid username" "$(cat "$sandbox/out.txt")" "malformed user table: malformed users reported"
    assert_eq "CUSTOM-9BAD" "$(cat "$sandbox/etc/bad9.conf")" "malformed user table: user=9bad target intact"
    assert_eq "CUSTOM-EVIL" "$(cat "$sandbox/etc/evil.conf")" "malformed user table: user=../evil target intact"
    assert_eq "CUSTOM-CAP" "$(cat "$sandbox/etc/cap.conf")" "malformed user table: user=Alice target intact"
    assert_eq "ORIGINAL-GOOD" "$(cat "$sandbox/etc/good.conf")" "malformed user table: good sibling still restored"
    local remaining_users
    remaining_users="$(python3 -c 'import json,sys; print(json.dumps([r.get("user") for r in json.load(open(sys.argv[1]))["records"]]))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"9bad"' "$remaining_users" "malformed user table: user=9bad record kept"
    assert_contains '"../evil"' "$remaining_users" "malformed user table: user=../evil record kept"
    assert_contains '"Alice"' "$remaining_users" "malformed user table: user=Alice record kept"
    assert_eq "3" "$(manifest_record_count "$sandbox")" "malformed user table: only the three malformed records remain (good record dropped)"

    # user="" normalisation: reads as a system record, so under the
    # sandbox system prefix it restores and drops with rc=0.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'ORIGINAL-EMPTY\n' > "$sandbox/backups/manual/empty.conf"
    printf 'CUSTOM-EMPTY\n' > "$sandbox/etc/empty.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/empty.conf" "$sandbox/backups/manual/empty.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "empty user normalisation: user=\"\" record rolls back as system (rc=0)"
    assert_eq "ORIGINAL-EMPTY" "$(cat "$sandbox/etc/empty.conf")" "empty user normalisation: system-scoped target restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "empty user normalisation: record dropped after rollback"

    # Valid edge user a-1 (letter, then dash+digit): records and
    # rolls back via the /home/<user> fallback home.
    local atarget="/home/a-1/e.conf"
    if [ "$(id -u)" != "0" ]; then
        echo "SKIP: case 49 a-1: not running as root"
        ok
    elif [ -e "$atarget" ]; then
        echo "SKIP: case 49 a-1: $atarget already exists"
        ok
    else
        make_test_sandbox
        sandbox="$LAST_TEST_SANDBOX"
        if [ ! -d /home/a-1 ]; then
            TEST_CREATED_A1_DIR=1
        fi
        sudo mkdir -p /home/a-1
        TEST_CREATED_A1_FILE=1
        printf 'ORIGINAL\n' | sudo tee "$atarget" > /dev/null

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$3" "audio" 0 "a-1"
        ' "$atarget"

        local rec_user
        rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
        assert_eq "a-1" "$rec_user" "valid edge user: writer records user=a-1"

        printf 'CUSTOM\n' | sudo tee "$atarget" > /dev/null
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        '
        assert_eq "ORIGINAL" "$(cat "$atarget")" "valid edge user: user=a-1 record restored under /home/a-1"
        assert_eq "0" "$(manifest_record_count "$sandbox")" "valid edge user: record dropped after rollback"

        sudo rm -f "$atarget"
        if [ "$TEST_CREATED_A1_DIR" = "1" ]; then
            sudo rmdir /home/a-1 2> /dev/null || true
        fi
    fi

    # Dry-run validator scoping: per-record user/components checks
    # apply only to records attributable to the target component
    # (legacy component match OR components contains it, shared
    # included); another component's malformed user record — and any
    # groups[].user value, which real file rollback never consults —
    # must not warn in the preview.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/demo.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/demo.conf"
    printf 'CUSTOM-OTHER\n' > "$sandbox/etc/other.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": os.path.join(root, "backups", "manual", "demo.conf")},
    {"target": os.path.join(root, "etc", "other.conf"), "component": "power", "components": ["power"], "user": "9bad", "was_existing": True, "backup_path": ""},
]
groups = [{"group": "plugdev", "user": "9bad", "component": "power", "was_member": False}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": groups}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: preview rc=0 with another component's malformed user record"
    if grep -qF "corrupt or unreadable" "$sandbox/out.txt"; then fail "dry validator scoping: other-component malformed user (and groups[].user) does not warn"; else ok; fi
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: demo target unchanged by the preview"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: manifest untouched by the preview"

    # The preview was accurate: a real demo rollback restores.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: real demo rollback succeeds after the clean preview"
    assert_eq "ORIGINAL-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: good demo record restored"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other.conf")" "dry validator scoping: other-component target untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "dry validator scoping: only the other-component record remains"

    # Same-component malformed user record: warns as before.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/demo.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/demo.conf"
    printf 'CUSTOM-BAD\n' > "$sandbox/etc/bad.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": os.path.join(root, "backups", "manual", "demo.conf")},
    {"target": os.path.join(root, "etc", "bad.conf"), "component": "demo", "components": ["demo"], "user": "9bad", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: same-component malformed preview still rc=0"
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry validator scoping: same-component malformed user warns"
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: same-component preview leaves the good target unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: same-component preview leaves the manifest unchanged"

    # Shared record attributable via components (legacy component is
    # the other owner): malformed user still warns for demo.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/demo.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/demo.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": os.path.join(root, "backups", "manual", "demo.conf")},
    {"target": os.path.join(root, "etc", "shared.conf"), "component": "power", "components": ["power", "demo"], "user": "9bad", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: shared malformed preview still rc=0"
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry validator scoping: shared record attributable via components warns for demo"
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: shared preview leaves the good target unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: shared preview leaves the manifest unchanged"
}

# ---------------------------------------------------------------------------
# 50. user re-scope transitions, shared-by-user records, and user
#     dry-run rollback: system->user upgrade, forced re-scope (accept
#     and reject), components=[audio,power] with user=alice, and a
#     DRY_RUN=1 preview that mutates nothing
# ---------------------------------------------------------------------------
test_user_rescope_shared_and_dry() {
    local sandbox
    local rc
    local rec_user

    #   (a) system -> user upgrade via the co-owner writer path.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/alice"
    local target="$sandbox/home/alice/upgrade.conf"
    printf 'ORIGINAL\n' > "$target"

    run_hatch_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/home/alice/upgrade.conf" "audio"
    '
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "None" "$rec_user" "system-to-user upgrade: first writer records a system (no-user) record"

    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/home/alice/upgrade.conf" "audio" 0 "alice"
    ')"
    assert_eq "0" "$rc" "system-to-user upgrade: co-owner writer with user=alice succeeds"
    assert_contains "upgraded to user-scoped" "$(cat "$sandbox/out.txt")" "system-to-user upgrade: upgrade warning reported"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "system-to-user upgrade: record upgraded to user=alice"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "system-to-user upgrade: baseline fields preserved on upgrade"

    printf 'CUSTOM\n' > "$target"
    run_hatch_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "system-to-user upgrade: upgraded record rolls back under the hatch home"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "system-to-user upgrade: record dropped after rollback"

    #   (b) forced re-scope via manifest_add_entry refresh.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/bob" "$sandbox/backups/manual"
    target="$sandbox/home/bob/rescope.conf"
    printf 'ORIGINAL\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/rescope.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/rescope.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/home/bob/rescope.conf" "audio" "" "" "1" "bob"
    ')"
    assert_eq "0" "$rc" "force re-scope: force refresh with user=bob on a bob-home target succeeds"
    assert_contains "overwrites existing user scope" "$(cat "$sandbox/out.txt")" "force re-scope: scope overwrite warning reported"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "bob" "$rec_user" "force re-scope: record user re-scoped to bob"

    #   (b) rejection: forcing user=bob onto an alice-home target.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/alice" "$sandbox/backups/manual"
    target="$sandbox/home/alice/rescope.conf"
    printf 'ORIGINAL\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/rescope.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/rescope.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/home/alice/rescope.conf" "audio" "" "" "1" "bob"
    ')"
    assert_eq "1" "$rc" "force re-scope rejection: force user=bob on an alice-home target fails (rc=1)"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "force re-scope rejection: manifest unchanged after the refused force refresh"

    #   (c) shared-by-user: components=[audio, power], user=alice.
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice
    target="/home/alice/shared48.conf"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "power" 0 "alice"
    ' "$target"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "shared user record: writer registers audio+power owners"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "shared user record: record carries user=alice"

    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "shared user: releasing audio succeeds"
    assert_eq "CUSTOM" "$(cat "$target")" "shared user: file kept (mutated content remains) while power still owns it"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "shared user: record remains with components=[power]"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "shared user: remaining record keeps user=alice"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "shared user: last-owner rollback restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "shared user: record dropped after the last owner rolls back"
    if [ "$(id -u)" = "0" ] && id alice > /dev/null 2>&1; then
        assert_eq "$(id -u alice)" "$(stat -c %u "$target")" "shared user: restored file owned by the alice uid"
        assert_eq "$(id -g alice)" "$(stat -c %g "$target")" "shared user: restored file owned by the alice gid"
    else
        ok
    fi
    sudo rm -f "$target"

    #   (d) dry-run rollback of a user=alice record mutates nothing.
    target="/home/alice/cros-test48-dry.conf"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    local rec_backup
    rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    cp "$rec_backup" "$sandbox/backup.before"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "user dry-run: dry rollback of the user=alice record succeeds as a preview"
    assert_eq "CUSTOM" "$(cat "$target")" "user dry-run: target unchanged by the dry rollback"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "user dry-run: record kept after the dry rollback"
    assert_file_unchanged "$rec_backup" "$sandbox/backup.before" "user dry-run: backup untouched by the dry rollback"

    sudo rm -f "$target"
    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------
test_restore_existing
test_remove_new_file
test_double_install
test_scope_protection
test_symlink_restore
test_meson_plan
test_service_manifest
test_group_manifest
test_legacy_manifest
test_group_reinstall_first_wins
test_service_reinstall_first_wins
test_group_remove_keeps_record_on_failure
test_backup_cp_failure
test_missing_original_restores
test_missing_original_no_backup
test_corrupt_manifest_writers
test_manifest_has_target_corrupt_vs_absent
test_rollback_per_record_isolation
test_rollback_zero_match_warns
test_meson_plan_failure
test_dry_run_corrupt_policy
test_dry_run_rollback_missing_target
test_recorded_backup_deleted
test_dir_restore_atomic
test_malformed_types_isolation
test_service_restore_failure
test_present_target_no_backup
test_dry_run_rollback_structural_corrupt
test_shared_existing_both_orders
test_shared_new_file_last_owner_removes
test_shared_same_component_reinstall
test_shared_legacy_manifest
test_shared_force_refresh_preserves_owners
test_shared_dry_run_coowner
test_shared_malformed_components_isolation
test_shared_malformed_components_writers
test_shared_graphics_skip_registration
test_shared_out_of_scope_untouched
test_shared_dry_run_malformed_components
test_shared_empty_components_and_rollback_all
test_shared_duplicate_owners_dedup
test_shared_duplicate_target_first_wins
test_shared_empty_string_owner_malformed
test_user_scoped_records
test_user_malformed
test_user_force_refresh_preserves_user
test_production_default_alsa_prefix
test_user_pw_dir_and_ghost_fallback
test_malformed_user_extensions
test_user_rescope_shared_and_dry

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
