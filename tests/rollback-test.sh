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

# EXIT-trap hermeticity (cases 99-105): remove ONLY this suite's own
# artifacts on the way out — the fixed sandboxes cases 99-101 create
# under /tmp/rollback-test-user-*, this suite's files under a test
# alice home and /root, the ghost/a-1 fixture files, and the mktemp
# sandboxes cases 102-105 track in TEST_SANDBOXES. The ghost/a-1/carol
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
# user-scope writer/rollback checks accept targets there (case 105).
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
# only lib/backup.sh's built-in production defaults apply (case 102).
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
    # so case 99 proceeds only on rc==0 with no non-test entries.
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
    assert_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "dry-run corrupt manifest: fatal wording is distinct (fails before modifying)"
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
    assert_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "dry-run structural corruption: fatal wording is distinct (fails before modifying)"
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
    # First-installed releases first (completes the 4/4 permutation matrix).
    run_shared_scenario "new" "audio" "power" "audio" "power"
    run_shared_scenario "new" "power" "audio" "power" "audio"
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
    assert_contains "would be KEPT for other owners (power)" "$(cat "$sandbox/out.txt")" "dry-run shared rollback previews the file kept for the other owner"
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
# 39. dry-run rollback preview classifies malformed "components":
#     attributed here (legacy component == target_comp), so it warns as
#     a per-record failure kept for retry with a partial rollback
#     (preview rc=0) and mutates nothing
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
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry-run malformed components: attributed per-record failure is previewed"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox/out.txt")" "dry-run malformed components: partial rollback (services first) is previewed"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "dry-run malformed components: not the fatal-before-modifying wording"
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
# 44. scoped "components" validation in writers/readers: a malformed
#     unrelated record does not block manifest_has_target /
#     manifest_add_entry / backup_file_manifest_aware for an innocent
#     target, and round-trips value-preserved; a matching-target record
#     still gets the new co-owner appended (same-target malformed is
#     #36 and still aborts)
# ---------------------------------------------------------------------------
test_scoped_components_validation() {
    local sandbox="/tmp/rollback-test-scoped-components"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"
    echo "ORIGINAL" > "$sandbox/etc/fresh.conf"

    local shared_targets
    shared_targets="$(run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    assert_eq "/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf|/etc/modprobe.d/99-hp-chell-power.conf" "$shared_targets" "shared target constants default to the production paths"
    shared_targets="$(run_sandboxed "$sandbox" '
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/wp-override.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/mp-override.conf"
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    assert_eq "$sandbox/wp-override.conf|$sandbox/mp-override.conf" "$shared_targets" "shared target constants honor the test-seam env overrides"
    shared_targets="$(run_sandboxed "$sandbox" '
        export CHELL_SHARED_WP_SUSPEND_TARGET="$2/canonical-wp.conf" CHELL_SHARED_MODPROBE_TARGET="$2/canonical-mp.conf"
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/cros-wp.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/cros-mp.conf"
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    assert_eq "$sandbox/canonical-wp.conf|$sandbox/canonical-mp.conf" "$shared_targets" "shared target constants: preset canonical var beats CROS_ENABLEMENT_* override"
    cat > "$sandbox/child-source.sh" << 'EOF'
#!/usr/bin/env bash
export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/child-cros-wp.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/child-cros-mp.conf"
source "$1/lib/backup.sh"
printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
EOF
    shared_targets="$(run_sandboxed "$sandbox" '
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/parent-wp.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/parent-mp.conf"
        source "$1/lib/backup.sh"
        bash "$2/child-source.sh" "$1" "$2"
    ')"
    assert_eq "$sandbox/parent-wp.conf|$sandbox/parent-mp.conf" "$shared_targets" "shared target constants: child re-source inherits parent-exported canonical value despite differing CROS_ENABLEMENT_*"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf" "$sandbox/etc/shared.conf" << 'EOF'
import json, sys
mp, unrelated, shared = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [
    {"target": unrelated, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""},
    {"target": shared, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": ""},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    unrelated_record_json() {
        python3 -c '
import json, sys
mp, target = sys.argv[1], sys.argv[2]
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        print(json.dumps(r, sort_keys=True))
        break
' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf"
    }
    local expected_unrelated
    expected_unrelated="{\"backup_path\": \"\", \"component\": \"audio\", \"components\": \"power\", \"target\": \"$sandbox/etc/unrelated.conf\", \"was_existing\": true}"
    assert_eq "$expected_unrelated" "$(unrelated_record_json)" "scoped setup: unrelated malformed record as written"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "scoped setup: two records as written"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/innocent.conf"
    ')"
    assert_eq "1" "$rc" "scoped: innocent untracked target is absent (rc=1), not corrupt, despite unrelated malformed components"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/shared.conf"
    ')"
    assert_eq "0" "$rc" "scoped: tracked innocent target is found (rc=0) despite unrelated malformed components"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/added.conf" "demo" "0" ""
    ')"
    assert_eq "0" "$rc" "scoped: manifest_add_entry for innocent untracked target succeeds despite unrelated malformed components"
    assert_eq '["demo"]|demo|False' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/added.conf")" "scoped: innocent untracked target recorded"
    assert_eq "3" "$(manifest_record_count "$sandbox")" "scoped: record count after innocent manifest_add_entry"
    assert_eq "$expected_unrelated" "$(unrelated_record_json)" "scoped: unrelated malformed record preserved after manifest_add_entry"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    ')"
    assert_eq "0" "$rc" "scoped: aware install for innocent tracked target succeeds despite unrelated malformed components"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "scoped: matching-target record gets co-owner appended"
    assert_eq "3" "$(manifest_record_count "$sandbox")" "scoped: record count unchanged after aware co-owner install"
    assert_eq "$expected_unrelated" "$(unrelated_record_json)" "scoped: unrelated malformed record preserved after aware co-owner install"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/fresh.conf" "demo"
    ')"
    assert_eq "0" "$rc" "scoped: aware install for innocent untracked target succeeds despite unrelated malformed components"
    assert_eq '["demo"]|demo|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/fresh.conf")" "scoped: innocent untracked target recorded by aware install"
    assert_eq "4" "$(manifest_record_count "$sandbox")" "scoped: record count after aware untracked install"
    assert_eq "$expected_unrelated" "$(unrelated_record_json)" "scoped: unrelated malformed record preserved after aware untracked install"

    # record without "target" but with malformed components: innocent
    # queries/writes still succeed (components are only validated for a
    # matching target, and this record matches none), and the dict is
    # preserved verbatim (asserted via raw records JSON, since the
    # target-keyed helpers cannot address it)
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"].append({"component": "audio", "components": "power", "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "5" "$(manifest_record_count "$sandbox")" "scoped no-target record: record count after append"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/innocent2.conf"
    ')"
    assert_eq "1" "$rc" "scoped no-target record: innocent untracked target is absent (rc=1), not corrupt"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/innocent2.conf" "demo" "0" ""
    ')"
    assert_eq "0" "$rc" "scoped no-target record: innocent manifest_add_entry succeeds"
    assert_eq "6" "$(manifest_record_count "$sandbox")" "scoped no-target record: record count after innocent add"
    local no_target_json
    no_target_json="$(python3 -c '
import json, sys
for r in json.load(open(sys.argv[1])).get("records", []):
    if isinstance(r, dict) and "target" not in r:
        print(json.dumps(r, sort_keys=True))
        break
' "$sandbox/manifest/install-manifest.json")"
    assert_eq '{"backup_path": "", "component": "audio", "components": "power", "was_existing": true}' "$no_target_json" "scoped no-target record: dict preserved verbatim after innocent add"

    # scope boundary: malformed services/groups elements do not affect
    # scoped records validation; both are preserved semantically
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["services"] = ["bogus"]
d["groups"] = [123]
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/shared.conf"
    ')"
    assert_eq "0" "$rc" "scoped bogus services/groups: tracked target still found (rc=0)"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/innocent3.conf"
    ')"
    assert_eq "1" "$rc" "scoped bogus services/groups: innocent untracked target is absent (rc=1), not corrupt"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/innocent3.conf" "demo" "0" ""
    ')"
    assert_eq "0" "$rc" "scoped bogus services/groups: innocent manifest_add_entry succeeds"
    assert_eq "7" "$(manifest_record_count "$sandbox")" "scoped bogus services/groups: record count after innocent add"
    local scope_json
    scope_json="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d.get("services"))+"|"+json.dumps(d.get("groups")))' "$sandbox/manifest/install-manifest.json")"
    assert_eq '["bogus"]|[123]' "$scope_json" "scoped bogus services/groups: both preserved semantically after innocent add"

    # element-malformed unrelated record (components=[123]): preserved,
    # innocent work still succeeds
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated2.conf" << 'EOF'
import json, sys
mp, unrelated2 = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": unrelated2, "component": "audio", "components": [123], "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "8" "$(manifest_record_count "$sandbox")" "scoped unrelated components=[123]: record count after append"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/innocent4.conf"
    ')"
    assert_eq "1" "$rc" "scoped unrelated components=[123]: innocent untracked target is absent (rc=1), not corrupt"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/innocent4.conf" "demo" "0" ""
    ')"
    assert_eq "0" "$rc" "scoped unrelated components=[123]: innocent manifest_add_entry succeeds"
    assert_eq '[123]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/unrelated2.conf")" "scoped unrelated components=[123]: unrelated record preserved after innocent add"
    assert_eq "9" "$(manifest_record_count "$sandbox")" "scoped unrelated components=[123]: record count after innocent add"

    # duplicate same-target records, one good and one malformed
    # (components="power"), in both orders: the malformed matching-target
    # record makes the manifest corrupt for that target no matter where
    # it sits (a good first record must not short-circuit validation),
    # while an innocent target in the same manifest still succeeds
    local order
    for order in good-first malformed-first; do
        sandbox="/tmp/rollback-test-scoped-dup-$order"
        rm -rf "$sandbox"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOMIZED" > "$sandbox/etc/shared.conf"
        sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/shared.conf" "$order" << 'EOF'
import json, sys
mp, shared, order = sys.argv[1], sys.argv[2], sys.argv[3]
good = {"target": shared, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": ""}
bad = {"target": shared, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""}
records = [good, bad] if order == "good-first" else [bad, good]
d = {"version": "2.0", "records": records, "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
        cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "duplicate same-target ($order): record count as written"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_has_target "$2/etc/shared.conf"
        ')"
        assert_eq "2" "$rc" "duplicate same-target ($order): manifest_has_target is corrupt (rc=2)"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/shared.conf" "power" "0" ""
        ')"
        assert_eq "1" "$rc" "duplicate same-target ($order): manifest_add_entry aborts (rc=1)"
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "duplicate same-target ($order): manifest byte-identical after manifest_add_entry"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            register_dependency_if_tracked "$2/etc/shared.conf" "power"
        ')"
        assert_eq "2" "$rc" "duplicate same-target ($order): helper returns rc=2"
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "duplicate same-target ($order): manifest byte-identical after helper"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "duplicate same-target ($order): record count unchanged after helper"
        assert_eq "0" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "duplicate same-target ($order): helper creates no backup"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/innocent.conf" "demo" "0" ""
        ')"
        assert_eq "0" "$rc" "duplicate same-target ($order): innocent manifest_add_entry succeeds in same manifest"
        assert_eq "3" "$(manifest_record_count "$sandbox")" "duplicate same-target ($order): record count after innocent add"
    done
}

# ---------------------------------------------------------------------------
# 45. non-object record anywhere in "records": corrupt for readers and
#     writers (manifest_has_target rc=2; manifest_add_entry / aware abort
#     byte-preserving with no backup)
# ---------------------------------------------------------------------------
test_nondict_record_corrupt_writers() {
    local sandbox="/tmp/rollback-test-nondict-record"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/demo.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [
    "bogus",
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": ""},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "non-dict record: manifest_has_target is corrupt (rc=2) even for a tracked target"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "non-dict record is reported on stderr"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/other.conf"
    ')"
    assert_eq "2" "$rc" "non-dict record: manifest_has_target is corrupt (rc=2) for an untracked target too"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/other.conf" "demo" "0" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "non-dict record: manifest_add_entry must abort (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "non-dict record: manifest preserved byte-for-byte after manifest_add_entry"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "power"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "non-dict record: aware install must abort (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "non-dict record: manifest preserved byte-for-byte after aware install"
    assert_eq "0" "$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)" "non-dict record: aware abort creates no backup"
}

# ---------------------------------------------------------------------------
# 46. register_dependency_if_tracked: tracked -> rc=0 with the component
#     registered as co-owner; untracked -> rc=1 and no record created;
#     matching-target malformed components -> rc=2 and manifest
#     unchanged; unrelated malformed components -> rc=0 (registration
#     succeeds); non-dict record -> rc=2; tracked but write fails ->
#     rc=3; dry-run tracked -> rc=0 preview with the manifest
#     byte-identical (dry-run untracked -> 1, corrupt-for-target -> 2);
#     direct manifest_add_entry $7=1: untracked -> rc=3 byte-identical,
#     tracked -> rc=0 merged, absent manifest -> rc=3 with no file left;
#     helper record-vanishes-in-window -> rc=1, no new record/backup
# ---------------------------------------------------------------------------
test_register_dependency_if_tracked() {
    local sandbox="/tmp/rollback-test-helper-tracked"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM" > "$sandbox/etc/shared.conf"
    local baseline_backup_path
    baseline_backup_path="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "helper tracked setup: one record as installed"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "helper tracked: registration succeeds (rc=0)"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper tracked: component registered as co-owner"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "helper tracked: record count unchanged"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "helper tracked: file content unchanged after registration"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper tracked: registration creates no new backup"
    local tracked_backup_path
    tracked_backup_path="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "$baseline_backup_path" "$tracked_backup_path" "helper tracked: baseline backup_path preserved"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "audio"
    ')"
    assert_eq "0" "$rc" "helper tracked: already-owner registration also succeeds (rc=0)"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper tracked: already-owner registration adds no duplicate"

    # empty component/target: usage error rc=4, record unchanged (an
    # empty-owner false success registering nothing must be impossible)
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" ""
    ')"
    assert_eq "4" "$rc" "helper empty component: returns rc=4"
    assert_contains "Usage: register_dependency_if_tracked" "$(cat "$sandbox/out.txt")" "helper empty component: usage error is logged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper empty component: manifest unchanged"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "" "graphics"
    ')"
    assert_eq "4" "$rc" "helper empty target: returns rc=4"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper empty target: manifest unchanged"

    # tracked, but the registration write fails (stub sudo fails the
    # python3 in manifest_add_entry): rc=3
    mkdir -p "$sandbox/stub"
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "python3" ]; then
    echo "Error: corrupt install manifest: simulated manifest write failure" >&2
    exit 1
fi
exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "power"
    ')"
    assert_eq "3" "$rc" "helper tracked write failure: registration returns rc=3"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper tracked write failure: owners unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper tracked write failure: manifest byte-identical"
    assert_eq "$baseline_backup_path" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null)" "helper tracked write failure: baseline backup still the only backup"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper tracked write failure: backup count unchanged"
    assert_contains "simulated manifest write failure" "$(cat "$sandbox/out.txt")" "helper tracked write failure: writer error message is logged"
    assert_eq "1" "$(grep -c 'simulated manifest write failure' "$sandbox/out.txt")" "helper tracked write failure: writer error logged exactly once"
    assert_eq "0" "$(grep -c 'Failed to register component' "$sandbox/out.txt" || true)" "helper tracked write failure: helper adds no duplicate Failed log line"

    # direct manifest_add_entry with $7=1 (require-existing) on the
    # tracked sandbox above (owners ["audio", "graphics"]): an untracked
    # target must exit rc=3 exactly, leave the manifest byte-identical
    # and create no record; a tracked target merges as co-owner (rc=0)
    echo "CUSTOM-USER" > "$sandbox/etc/user.conf"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/user.conf" "graphics" "0" "" "0" "" "1"
    ')"
    assert_eq "3" "$rc" "direct require-existing untracked: returns rc=3"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "direct require-existing untracked: manifest byte-identical"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "direct require-existing untracked: record count unchanged"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/user.conf")" "direct require-existing untracked: no new record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "power" "0" "" "0" "" "1"
    ')"
    assert_eq "0" "$rc" "direct require-existing tracked: returns rc=0"
    assert_eq '["audio", "graphics", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "direct require-existing tracked: co-owner merged"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "direct require-existing tracked: record count unchanged"

    # direct $7=1 with no manifest at all: rc=3 and NO file left behind
    # (the skeleton tee is skipped; python exits before any write)
    sandbox="/tmp/rollback-test-require-absent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$sandbox/etc/shared.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "graphics" "0" "" "0" "" "1"
    ')"
    assert_eq "3" "$rc" "direct require-existing absent manifest: returns rc=3"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "direct require-existing absent manifest: no manifest file must be created"; fi

    # helper vanish-in-window: stub sudo removes the target's record
    # from the manifest on the python3 invocation, then execs the real
    # python3 — the writer sees no record and exits rc=3, so the helper
    # returns rc=1 with no new record and no backup
    sandbox="/tmp/rollback-test-helper-vanish"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM" > "$sandbox/etc/shared.conf"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "helper vanish setup: one record as installed"

    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "python3" ]; then
    python3 -c '
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"] = [r for r in d.get("records", []) if not (isinstance(r, dict) and r.get("target") == target)]
json.dump(d, open(mp, "w"), indent=2)
' "${4:-}" "${5:-}"
fi
exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "1" "$rc" "helper vanish in window: returns rc=1"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper vanish in window: no new record"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "helper vanish in window: record count stays 0 after stub removal"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper vanish in window: no new backup created"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "helper vanish in window: file content unchanged"
    assert_contains "require-existing" "$(cat "$sandbox/out.txt")" "helper vanish in window: writer require-existing error is logged"

    # untracked: intentional no-op, no record (and no manifest) created
    sandbox="/tmp/rollback-test-helper-untracked"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$sandbox/etc/shared.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "1" "$rc" "helper untracked: returns rc=1"
    assert_eq "CUSTOM-USER" "$(cat "$sandbox/etc/shared.conf")" "helper untracked: user file untouched"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "helper untracked: no manifest record must be created"; fi

    # set -e caller idiom: capturing rc=1 must not abort the script,
    # and the captured value distinguishes the intentional no-op
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        set -e
        rc=0
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics" || rc=$?
        echo "survived-$rc"
    ')"
    assert_eq "0" "$rc" "helper untracked set -e capture: script continues (exit 0)"
    assert_contains "survived-1" "$(cat "$sandbox/out.txt")" "helper untracked set -e capture: captured rc=1 survived"

    # matching-target malformed components: rc=2, manifest unchanged
    sandbox="/tmp/rollback-test-helper-malformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/shared.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","components":"power","was_existing":true,"backup_path":""}],"services":[],"groups":[]}' \
        "$sandbox/etc/shared.conf" > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "power"
    ')"
    assert_eq "2" "$rc" "helper matching-target malformed: returns rc=2"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper matching-target malformed: manifest unchanged"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "helper matching-target malformed: record count unchanged"
    assert_eq "0" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper matching-target malformed: no backup created"

    # matching-target element-malformed components=[""]: rc=2,
    # manifest byte-identical (same class as the string form above)
    sandbox="/tmp/rollback-test-helper-emptyowner"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/shared.conf"
    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","components":[""],"was_existing":true,"backup_path":""}],"services":[],"groups":[]}' \
        "$sandbox/etc/shared.conf" > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "power"
    ')"
    assert_eq "2" "$rc" "helper matching-target components=[\"\"]: returns rc=2"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper matching-target components=[\"\"]: manifest byte-identical"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "helper matching-target components=[\"\"]: record count unchanged"
    assert_eq "0" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper matching-target components=[\"\"]: no backup created"

    # unrelated malformed components: registration still succeeds (rc=0)
    sandbox="/tmp/rollback-test-helper-unrelated"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf" << 'EOF'
import json, sys
mp, unrelated = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": unrelated, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    echo "CUSTOM" > "$sandbox/etc/shared.conf"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "helper unrelated malformed setup: record count after append"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "helper unrelated malformed: registration succeeds (rc=0)"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper unrelated malformed: component registered as co-owner"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "helper unrelated malformed: record count unchanged"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/shared.conf")" "helper unrelated malformed: file content unchanged after registration"
    assert_eq '"power"|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/unrelated.conf")" "helper unrelated malformed: unrelated record preserved"

    # tracked but the file itself is missing: registration is a pure
    # manifest merge, so rc=0, the file stays absent, and the baseline
    # backup is preserved (no new backup, no implicit claim/restore)
    sandbox="/tmp/rollback-test-helper-missing"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    local missing_backup_path
    missing_backup_path="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper tracked-but-missing setup: one baseline backup"
    rm "$sandbox/etc/shared.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "helper tracked-but-missing: registration succeeds (rc=0)"
    if [ ! -e "$sandbox/etc/shared.conf" ]; then ok; else fail "helper tracked-but-missing: file must stay absent"; fi
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper tracked-but-missing: owners appended, baseline was_existing preserved"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper tracked-but-missing: backup count unchanged"
    assert_eq "$missing_backup_path" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")" "helper tracked-but-missing: baseline backup_path preserved"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "helper tracked-but-missing: record count unchanged"

    # non-dict record: rc=2, manifest unchanged
    sandbox="/tmp/rollback-test-helper-nondict"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/shared.conf"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/shared.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": ""},
    123,
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "2" "$rc" "helper non-dict record: returns rc=2"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper non-dict record: manifest unchanged"

    # dry-run: tracked -> rc=0 preview (manifest byte-identical, owner
    # not actually added); untracked -> rc=1; corrupt for the target
    # (matching-target malformed components) -> rc=2
    sandbox="/tmp/rollback-test-helper-dryrun"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM" > "$sandbox/etc/shared.conf"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "helper dry-run tracked: preview succeeds (rc=0)"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper dry-run tracked: manifest byte-identical"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "helper dry-run tracked: owner not actually added"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper dry-run tracked: backup count unchanged (0 new)"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/other.conf" "graphics"
    ')"
    assert_eq "1" "$rc" "helper dry-run untracked: returns rc=1"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper dry-run untracked: manifest byte-identical"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper dry-run untracked: backup count unchanged (0 new)"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"][0]["components"] = "graphics"
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "2" "$rc" "helper dry-run corrupt-for-target: returns rc=2"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "helper dry-run corrupt-for-target: manifest byte-identical"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "helper dry-run corrupt-for-target: backup count unchanged (0 new)"
}

# ---------------------------------------------------------------------------
# 47+. Real installer branches (Phase 2): run the REAL
# scripts/fix-graphics.sh (and source install-audio.sh for WirePlumber)
# against sandbox targets via the CROS_ENABLEMENT_* seams, with PATH stubs
# for sudo (exec passthrough), systemctl, update-grub and friends. Sandbox
# paths match the /tmp/rollback-test-* allowed-prefix glob.
# ---------------------------------------------------------------------------

assert_not_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpected: '$1')"
    else
        ok
    fi
}

write_generic_sudo_stub() {
    # $1=sandbox — sudo passthrough that really executes the command
    # (option parsing mirrors tests/audio-ucm-pcm-index-test.sh).
    cat > "$1/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    case "$1" in
        -n | -E | -H) shift ;;
        -u | --user) shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "$1"; shift ;;
        *) break ;;
    esac
done
exec "$@"
EOF
    chmod +x "$1/stub/sudo"
}

write_failing_python_sudo_stub() {
    # $1=sandbox — sudo python3 (the manifest writer) fails; everything
    # else passes through. Simulates a transient registration write
    # failure without touching the read path (plain python3).
    cat > "$1/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    case "$1" in
        -n | -E | -H) shift ;;
        -u | --user) shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "$1"; shift ;;
        *) break ;;
    esac
done
if [ "${1:-}" = "python3" ]; then
    echo "stub sudo: simulated manifest write failure" >&2
    exit 1
fi
exec "$@"
EOF
    chmod +x "$1/stub/sudo"
}

setup_graphics_harness() {
    # $1=sandbox — dirs, a nomodeset GRUB file, an empty cmdline, and PATH
    # stubs for every privileged/display helper the real configure flow
    # can reach (sudo passthrough, systemctl/update-grub/initramfs and
    # the DPMS-cycle helpers).
    local sandbox="$1"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/modprobe.d" "$sandbox/etc/default" \
        "$sandbox/etc/systemd/system" "$sandbox/etc/wireplumber/wireplumber.conf.d" \
        "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet nomodeset"\n' > "$sandbox/etc/default/grub"
    : > "$sandbox/cmdline"
    local stub
    for stub in update-grub grub-mkconfig update-initramfs chvt gdbus sleep; do
        printf '#!/usr/bin/env bash\nexit 0\n' > "$sandbox/stub/$stub"
        chmod +x "$sandbox/stub/$stub"
    done
    # Query-aware systemctl stub: the unit "exists" (cat succeeds, so
    # manifest_add_service records it) but is neither enabled nor active;
    # mutations (enable/disable/start/stop/daemon-reload) succeed.
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    cat) exit 0 ;;
    is-enabled | is-active | is-failed | status) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "$sandbox/stub/systemctl"
    printf '#!/usr/bin/env bash\necho 1\n' > "$sandbox/stub/fgconsole"
    chmod +x "$sandbox/stub/fgconsole"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/pgrep"
    chmod +x "$sandbox/stub/pgrep"
    write_generic_sudo_stub "$sandbox"
}

run_real_graphics_capture() {
    # $1=sandbox $2=outfile, remaining args go to fix-graphics.sh; echoes
    # its exit code. The CHELL vars are unset so the CROS_ENABLEMENT_*
    # seams drive the shared targets (canonical vars win by design).
    local sandbox="$1" outfile="$2"
    shift 2
    local rc=0
    set +e
    env -u CHELL_SHARED_MODPROBE_TARGET -u CHELL_SHARED_WP_SUSPEND_TARGET -u DRY_RUN \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="/tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/" \
        CROS_ENABLEMENT_MODPROBE_TARGET="$sandbox/etc/modprobe.d/99-hp-chell-power.conf" \
        CROS_ENABLEMENT_WP_SUSPEND_TARGET="$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf" \
        CROS_ENABLEMENT_GRUB_FILE="$sandbox/etc/default/grub" \
        CROS_ENABLEMENT_CMDLINE_FILE="$sandbox/cmdline" \
        CROS_ENABLEMENT_CDCLK_SERVICE_FILE="$sandbox/etc/systemd/system/chell-cdclk-fix.service" \
        CROS_ENABLEMENT_CDCLK_SCRIPT_FILE="$sandbox/usr-local-bin/chell-cdclk-fix.sh" \
        LOG_FILE="$sandbox/log.txt" \
        PATH="$sandbox/stub:$PATH" \
        bash "$REPO_ROOT/scripts/fix-graphics.sh" "$@" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

seed_power_modprobe() {
    # $1=sandbox — power sole-owner seed for the shared modprobe target:
    # an aware record taken while the file was absent (was_existing=false),
    # then the real power modprobe.d content deployed, as
    # install-power.sh would leave it.
    local sandbox="$1"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/modprobe.d/99-hp-chell-power.conf" "power"
    '
    cp "$REPO_ROOT/power/modprobe.d/99-hp-chell-power.conf" "$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
}

# ---------------------------------------------------------------------------
# 47. real graphics skip branch with an unrelated malformed record:
#     power sole owner + unrelated malformed "components" must not block
#     graphics dependency registration; a power-only rollback then keeps
#     the file
# ---------------------------------------------------------------------------
test_graphics_real_skip_unrelated_malformed() {
    local sandbox="/tmp/rollback-test-gfx47-skip-unrelated"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    seed_power_modprobe "$sandbox"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics skip setup: power sole owner"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf" << 'EOF'
import json, sys
mp, unrelated = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": unrelated, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "real graphics skip, unrelated malformed: rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "real graphics skip, unrelated malformed: success line present"
    assert_eq '["power", "graphics"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics skip, unrelated malformed: owners [power, graphics]"
    assert_eq '"power"|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/unrelated.conf")" "real graphics skip, unrelated malformed: unrelated record preserved unchanged"
    assert_file_unchanged "$target" "$REPO_ROOT/power/modprobe.d/99-hp-chell-power.conf" "real graphics skip: content is power's deployed file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_file_unchanged "$target" "$REPO_ROOT/power/modprobe.d/99-hp-chell-power.conf" "real graphics skip: power rollback keeps the file graphics depends on"
    assert_eq '["graphics"]|graphics|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics skip: graphics sole owner after power rollback"
}

# ---------------------------------------------------------------------------
# 48. real graphics skip branch corrupt-for-target (matching malformed
#     "components", and a non-object record): registration is fatal
#     BEFORE the GRUB edit (modprobe block runs first) — rc!=0, no
#     success line, GRUB and manifest byte-identical, owners unchanged
# ---------------------------------------------------------------------------
test_graphics_real_corrupt_for_target_preflight() {
    local sandbox="" target="" rc="" mode=""
    for mode in malformed nondict; do
        sandbox="/tmp/rollback-test-gfx48-corrupt-$mode"
        setup_graphics_harness "$sandbox"
        target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
        seed_power_modprobe "$sandbox"

        if [ "$mode" = "malformed" ]; then
            sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"][0]["components"] = "power"
json.dump(d, open(mp, "w"), indent=2)
EOF
        else
            sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"].append(123)
json.dump(d, open(mp, "w"), indent=2)
EOF
        fi
        cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
        cp "$sandbox/etc/default/grub" "$sandbox/grub.before"

        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
        if [ "$rc" -ne 0 ]; then ok; else fail "real graphics corrupt-for-target ($mode): rc must be nonzero (rc=$rc)"; fi
        assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "real graphics corrupt-for-target ($mode): no success line"
        assert_contains "Could not register graphics dependency ownership" "$(cat "$sandbox/out.txt")" "real graphics corrupt-for-target ($mode): fatal registration error is logged"
        assert_file_unchanged "$sandbox/etc/default/grub" "$sandbox/grub.before" "real graphics corrupt-for-target ($mode): GRUB sandbox file byte-identical (preflight)"
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "real graphics corrupt-for-target ($mode): manifest byte-identical"
        if [ "$mode" = "malformed" ]; then
            assert_eq '"power"|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics corrupt-for-target ($mode): owners unchanged"
        else
            assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics corrupt-for-target ($mode): owners unchanged"
        fi
    done
}

# ---------------------------------------------------------------------------
# 49. real graphics skip branch, untracked correct-content file: rc=0,
#     no record created for the shared target, file stays user-owned
# ---------------------------------------------------------------------------
test_graphics_real_untracked_correct_unclaimed() {
    local sandbox="/tmp/rollback-test-gfx49-untracked"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    cp "$REPO_ROOT/power/modprobe.d/99-hp-chell-power.conf" "$target"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "real graphics untracked correct file: rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "real graphics untracked correct file: success line present"
    assert_contains "leaving it unclaimed" "$(cat "$sandbox/out.txt")" "real graphics untracked correct file: unclaimed log line"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "real graphics untracked correct file: no record created for the shared target"
    assert_file_unchanged "$target" "$REPO_ROOT/power/modprobe.d/99-hp-chell-power.conf" "real graphics untracked correct file: user file untouched"
}

# ---------------------------------------------------------------------------
# 50. real graphics deploy branch: shared target absent — deployed
#     content equals power's modprobe.d file, sole-owner graphics record
# ---------------------------------------------------------------------------
test_graphics_real_deploy_branch() {
    local sandbox="/tmp/rollback-test-gfx50-deploy"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "real graphics deploy branch: rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "real graphics deploy branch: success line present"
    assert_contains "Removed nomodeset from GRUB" "$(cat "$sandbox/out.txt")" "real graphics deploy branch: GRUB edit logged"
    assert_eq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' "$(cat "$sandbox/etc/default/grub")" "real graphics deploy branch: GRUB stripped of nomodeset"
    assert_eq "False" "$(python3 -c 'import json,sys; print(next((s.get("was_enabled") for s in json.load(open(sys.argv[1])).get("services", []) if s.get("name") == "chell-cdclk-fix.service"), "NOSERVICE"))' "$sandbox/manifest/install-manifest.json")" "real graphics deploy branch: service recorded was_enabled=false (query-aware systemctl stub)"
    assert_file_unchanged "$target" "$REPO_ROOT/power/modprobe.d/99-hp-chell-power.conf" "real graphics deploy branch: deployed content equals power's modprobe file"
    assert_eq '["graphics"]|graphics|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics deploy branch: sole-owner graphics record created"
}

# ---------------------------------------------------------------------------
# 51. real graphics transient registration write failure: stub sudo
#     fails the manifest writer (python3) for the registration call —
#     rc!=0, no success, GRUB/manifest untouched; stub removed, rerun
#     succeeds and appends graphics as co-owner (retry proof)
# ---------------------------------------------------------------------------
test_graphics_real_transient_write_failure_retry() {
    local sandbox="/tmp/rollback-test-gfx51-transient"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    seed_power_modprobe "$sandbox"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/default/grub" "$sandbox/grub.before"

    write_failing_python_sudo_stub "$sandbox"
    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    if [ "$rc" -ne 0 ]; then ok; else fail "real graphics transient write failure: rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "real graphics transient write failure: no success line"
    assert_contains "simulated manifest write failure" "$(cat "$sandbox/out.txt")" "real graphics transient write failure: writer error is logged"
    assert_file_unchanged "$sandbox/etc/default/grub" "$sandbox/grub.before" "real graphics transient write failure: GRUB byte-identical (preflight)"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "real graphics transient write failure: manifest byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics transient write failure: owners unchanged"

    write_generic_sudo_stub "$sandbox"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "real graphics transient write failure retry: rc=0 after stub removal"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "real graphics retry: success line present"
    assert_contains "Removed nomodeset from GRUB" "$(cat "$sandbox/out.txt")" "real graphics retry: GRUB edit logged"
    assert_eq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' "$(cat "$sandbox/etc/default/grub")" "real graphics retry: GRUB stripped of nomodeset"
    assert_eq '["power", "graphics"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics retry: graphics appended as co-owner"
}

# ---------------------------------------------------------------------------
# 52. real graphics uninstall failure: tracked service/script records
#     with missing backups — rc!=0, no success line, neither file is
#     deleted by the fallback, records retained for retry
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_failure_keeps_files() {
    local sandbox="/tmp/rollback-test-gfx52-uninstall-fail"
    setup_graphics_harness "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    mkdir -p "$(dirname "$script_file")"
    printf 'PREEXISTING SERVICE\n' > "$service_file"
    printf 'PREEXISTING SCRIPT\n' > "$script_file"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$service_file" "$script_file" "$sandbox" << 'EOF'
import json, sys
mp, service, script, sandbox = sys.argv[1:5]
d = {"version": "2.0", "records": [
    {"target": service, "component": "graphics", "components": ["graphics"], "was_existing": True, "backup_path": sandbox + "/backups/missing-service-backup"},
    {"target": script, "component": "graphics", "components": ["graphics"], "was_existing": True, "backup_path": sandbox + "/backups/missing-script-backup"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "real graphics uninstall with missing backups: rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "real graphics uninstall failure: no success line"
    assert_contains "Graphics rollback failed" "$(cat "$sandbox/out.txt")" "real graphics uninstall failure: rollback error is logged"
    assert_eq "PREEXISTING SERVICE" "$(cat "$service_file")" "real graphics uninstall failure: pre-existing service file NOT deleted"
    assert_eq "PREEXISTING SCRIPT" "$(cat "$script_file")" "real graphics uninstall failure: pre-existing script file NOT deleted"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$service_file")" "real graphics uninstall failure: service record retained"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$script_file")" "real graphics uninstall failure: script record retained"
}

# ---------------------------------------------------------------------------
# 53. real graphics uninstall success: tracked service (was_existing)
#     restored from backup, tracked script (new) removed, rc=0; and the
#     untracked fallback still removes files no manifest records
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_success() {
    local sandbox="/tmp/rollback-test-gfx53-uninstall-ok"
    setup_graphics_harness "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    printf 'ORIGINAL SERVICE\n' > "$service_file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/systemd/system/chell-cdclk-fix.service" "graphics"
        backup_file_manifest_aware "$2/usr-local-bin/chell-cdclk-fix.sh" "graphics"
    '
    mkdir -p "$(dirname "$script_file")"
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "real graphics uninstall success: rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "real graphics uninstall success: success line present"
    assert_eq "ORIGINAL SERVICE" "$(cat "$service_file")" "real graphics uninstall success: was_existing service restored from backup (not fallback-deleted)"
    if [ ! -e "$script_file" ]; then ok; else fail "real graphics uninstall success: newly-created script removed"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$service_file")" "real graphics uninstall success: service record dropped"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$script_file")" "real graphics uninstall success: script record dropped"

    # Untracked fallback: no manifest at all, files are removed by the
    # fallback cleanup (the only files it may remove).
    sandbox="/tmp/rollback-test-gfx53-uninstall-untracked"
    setup_graphics_harness "$sandbox"
    service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    mkdir -p "$(dirname "$script_file")"
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "real graphics uninstall untracked fallback: rc=0"
    if [ ! -e "$service_file" ]; then ok; else fail "real graphics uninstall untracked fallback: untracked service removed"; fi
    if [ ! -e "$script_file" ]; then ok; else fail "real graphics uninstall untracked fallback: untracked script removed"; fi
}

# ---------------------------------------------------------------------------
# 54. audio deploy_wireplumber (sourced, real function): a manifest-write
#     failure in the aware/back-up step makes it return nonzero; with the
#     stub removed it deploys both configs (the suspend config to the
#     CHELL_SHARED_WP_SUSPEND_TARGET sandbox path) and returns 0
# ---------------------------------------------------------------------------
test_audio_deploy_wireplumber_failure() {
    local sandbox="/tmp/rollback-test-gfx54-audio-wp"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/wireplumber/wireplumber.conf.d" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"

    local snippet='
        export PATH="$2/stub:$PATH"
        export CHELL_SHARED_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        source "$1/audio/install-audio.sh"
        get_real_user() { printf "root\n"; }
        get_real_user_uid() { id -u; }
        deploy_wireplumber
    '

    write_failing_python_sudo_stub "$sandbox"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    if [ "$rc" -ne 0 ]; then ok; else fail "audio deploy_wireplumber with failing manifest write: rc must be nonzero (rc=$rc)"; fi
    assert_contains "Failed to back up" "$(cat "$sandbox/out.txt")" "audio deploy_wireplumber failure: aware failure is reported"
    assert_eq "2" "$(grep -c 'Failed to back up' "$sandbox/out.txt")" "audio deploy_wireplumber failure mid-state: exactly 2 backup failures (AVS + suspend)"
    if [ ! -e "$sandbox/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf" ]; then ok; else fail "audio deploy_wireplumber failure mid-state: AVS dst must be absent"; fi
    if [ ! -e "$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf" ]; then ok; else fail "audio deploy_wireplumber failure mid-state: suspend dst must be absent"; fi
    # Skeleton-less writers (#48) leave no manifest file at all when
    # the write fails on an absent manifest, so NORECORD (empty
    # skeleton present) and NOMANIFEST (no file) both mean no record.
    local _summary_avs _summary_suspend
    _summary_avs="$(manifest_shared_summary "$sandbox" "$sandbox/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf")"
    _summary_suspend="$(manifest_shared_summary "$sandbox" "$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf")"
    if [ "$_summary_avs" = "NORECORD" ] || [ "$_summary_avs" = "NOMANIFEST" ]; then ok; else fail "audio deploy_wireplumber failure mid-state: AVS target has no record (got: $_summary_avs)"; fi
    if [ "$_summary_suspend" = "NORECORD" ] || [ "$_summary_suspend" = "NOMANIFEST" ]; then ok; else fail "audio deploy_wireplumber failure mid-state: suspend target has no record (got: $_summary_suspend)"; fi

    write_generic_sudo_stub "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    assert_eq "0" "$rc" "audio deploy_wireplumber success: rc=0 after stub removal"
    assert_file_unchanged "$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf" "$REPO_ROOT/power/wireplumber/50-disable-suspend.conf" "audio deploy_wireplumber success: suspend config deployed to the shared target"
    assert_file_unchanged "$sandbox/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf" "$REPO_ROOT/audio/wireplumber/50-avs-chell.conf" "audio deploy_wireplumber success: AVS config deployed beside it"
}

# ---------------------------------------------------------------------------
# 55. drift guard: runtime-derived (lib defaults, no hardcoded paths in
#     the guard) — each installer must deploy the shared targets via the
#     CHELL_SHARED_* constants, and no installer may carry a literal
#     shared-target path: a one-sided edit that changes a lib default
#     (or reintroduces a literal) makes the literal reappear here
# ---------------------------------------------------------------------------
test_shared_target_drift_guard() {
    local sandbox="/tmp/rollback-test-gfx55-drift"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    local shared_targets wp_default mp_default
    shared_targets="$(run_sandboxed "$sandbox" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        unset CROS_ENABLEMENT_WP_SUSPEND_TARGET CROS_ENABLEMENT_MODPROBE_TARGET
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    wp_default="${shared_targets%%|*}"
    mp_default="${shared_targets#*|}"
    if [ -n "$wp_default" ] && [ -n "$mp_default" ]; then ok; else fail "drift guard: shared defaults derived from lib/backup.sh (got: '$shared_targets')"; fi

    local f
    for f in "$REPO_ROOT/power/install-power.sh" "$REPO_ROOT/scripts/fix-graphics.sh"; do
        if grep -Fq 'CHELL_SHARED_MODPROBE_TARGET' "$f"; then ok; else fail "drift guard: $f must deploy the shared modprobe target via CHELL_SHARED_MODPROBE_TARGET"; fi
    done
    for f in "$REPO_ROOT/power/install-power.sh" "$REPO_ROOT/audio/install-audio.sh"; do
        if grep -Fq 'CHELL_SHARED_WP_SUSPEND_TARGET' "$f"; then ok; else fail "drift guard: $f must deploy the shared WirePlumber target via CHELL_SHARED_WP_SUSPEND_TARGET"; fi
    done
    if grep -Fq 'dirname "$CHELL_SHARED_WP_SUSPEND_TARGET"' "$REPO_ROOT/audio/install-audio.sh"; then ok; else fail "drift guard: audio WP_DST must derive from CHELL_SHARED_WP_SUSPEND_TARGET"; fi

    if grep -Fq "$mp_default" "$REPO_ROOT/power/install-power.sh" "$REPO_ROOT/scripts/fix-graphics.sh" "$REPO_ROOT/audio/install-audio.sh"; then
        fail "drift guard: shared modprobe target literal reintroduced in an installer"
    else
        ok
    fi
    if grep -Fq "$wp_default" "$REPO_ROOT/power/install-power.sh" "$REPO_ROOT/scripts/fix-graphics.sh" "$REPO_ROOT/audio/install-audio.sh"; then
        fail "drift guard: shared WirePlumber target literal reintroduced in an installer"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 56. real graphics uninstall retry after partial rollback failure: the
#     GRUB record's backup is missing on run 1 (its rollback fails) while
#     the service/script rollbacks succeed and their records are dropped
#     (rollback persists successes). On run 1 the pending-uninstall
#     marker retains the then-tracked targets, so run 2 must not
#     fallback-rm the restored service/script originals.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_retry_partial_failure() {
    local sandbox="/tmp/rollback-test-gfx56-uninstall-retry"
    setup_graphics_harness "$sandbox"
    local grub_file="$sandbox/etc/default/grub"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL GRUB\n' > "$grub_file"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/default/grub" "graphics"
        backup_file_manifest_aware "$2/etc/systemd/system/chell-cdclk-fix.service" "graphics"
        backup_file_manifest_aware "$2/usr-local-bin/chell-cdclk-fix.sh" "graphics"
    '
    local grub_backup_path
    grub_backup_path="$(python3 -c 'import json,sys; print(next(r["backup_path"] for r in json.load(open(sys.argv[1]))["records"] if r.get("target") == sys.argv[2]))' "$sandbox/manifest/install-manifest.json" "$grub_file")"
    rm "$grub_backup_path"
    printf 'CUSTOM GRUB\n' > "$grub_file"
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "uninstall retry run 1 (GRUB backup missing): rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "uninstall retry run 1: no success line"
    assert_eq "ORIGINAL SERVICE" "$(cat "$service_file")" "uninstall retry run 1: service restored to original"
    assert_eq "ORIGINAL SCRIPT" "$(cat "$script_file")" "uninstall retry run 1: script restored to original"
    assert_eq "CUSTOM GRUB" "$(cat "$grub_file")" "uninstall retry run 1: GRUB left intact by failed rollback"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$service_file")" "uninstall retry run 1: service record dropped by persisted rollback"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$script_file")" "uninstall retry run 1: script record dropped by persisted rollback"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$grub_file")" "uninstall retry run 1: GRUB record retained for retry"
    if [ -f "$marker" ]; then ok; else fail "uninstall retry run 1: pending-uninstall marker retained"; fi
    local marker_body
    marker_body="$(cat "$marker")"
    assert_contains "$service_file" "$marker_body" "uninstall retry run 1: marker records the service target"
    assert_contains "$script_file" "$marker_body" "uninstall retry run 1: marker records the script target"

    mkdir -p "$(dirname "$grub_backup_path")"
    printf 'ORIGINAL GRUB\n' > "$grub_backup_path"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "uninstall retry run 2: rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "uninstall retry run 2: success line present"
    assert_eq "ORIGINAL GRUB" "$(cat "$grub_file")" "uninstall retry run 2: GRUB restored from backup"
    assert_eq "ORIGINAL SERVICE" "$(cat "$service_file")" "uninstall retry run 2: restored service original still present (not fallback-removed)"
    assert_eq "ORIGINAL SCRIPT" "$(cat "$script_file")" "uninstall retry run 2: restored script original still present (not fallback-removed)"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$grub_file")" "uninstall retry run 2: GRUB record dropped"
    if [ ! -e "$marker" ]; then ok; else fail "uninstall retry run 2: pending-uninstall marker cleared on success"; fi
}

# ---------------------------------------------------------------------------
# 57. real graphics uninstall with a missing lib/backup.sh (logger only):
#     rc!=0, no success line, pre-existing service/script files intact
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_missing_lib() {
    local sandbox="/tmp/rollback-test-gfx57-missing-lib"
    setup_graphics_harness "$sandbox"
    local tree="$sandbox/tree"
    mkdir -p "$tree/scripts" "$tree/lib"
    cp "$REPO_ROOT/scripts/fix-graphics.sh" "$tree/scripts/fix-graphics.sh"
    cp "$REPO_ROOT/lib/logger.sh" "$tree/lib/logger.sh"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    mkdir -p "$(dirname "$script_file")"
    printf 'PREEXISTING SERVICE\n' > "$service_file"
    printf 'PREEXISTING SCRIPT\n' > "$script_file"

    local rc=0
    set +e
    env -u CHELL_SHARED_MODPROBE_TARGET -u CHELL_SHARED_WP_SUSPEND_TARGET -u DRY_RUN \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="/tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/" \
        CROS_ENABLEMENT_MODPROBE_TARGET="$sandbox/etc/modprobe.d/99-hp-chell-power.conf" \
        CROS_ENABLEMENT_WP_SUSPEND_TARGET="$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf" \
        CROS_ENABLEMENT_GRUB_FILE="$sandbox/etc/default/grub" \
        CROS_ENABLEMENT_CMDLINE_FILE="$sandbox/cmdline" \
        CROS_ENABLEMENT_CDCLK_SERVICE_FILE="$service_file" \
        CROS_ENABLEMENT_CDCLK_SCRIPT_FILE="$script_file" \
        LOG_FILE="$sandbox/log.txt" \
        PATH="$sandbox/stub:$PATH" \
        bash "$tree/scripts/fix-graphics.sh" --uninstall > "$sandbox/out.txt" 2>&1 || rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then ok; else fail "missing-lib uninstall: rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "missing-lib uninstall: no success line"
    assert_contains "lib/backup.sh failed to load or is incomplete" "$(cat "$sandbox/out.txt")" "missing-lib uninstall: missing-lib error is logged"
    assert_eq "PREEXISTING SERVICE" "$(cat "$service_file")" "missing-lib uninstall: service file intact"
    assert_eq "PREEXISTING SCRIPT" "$(cat "$script_file")" "missing-lib uninstall: script file intact"
}

# ---------------------------------------------------------------------------
# 58. real graphics --dry-run previews: (a) skip-branch corrupt-for-target
#     previews with a warning instead of aborting (rc=0, GRUB/manifest
#     byte-identical); (b) deploy-branch absent target previews without
#     deploying anything
# ---------------------------------------------------------------------------
test_graphics_real_dry_run_previews() {
    local sandbox="/tmp/rollback-test-gfx58-dryrun-corrupt"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    seed_power_modprobe "$sandbox"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"][0]["components"] = "power"
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/default/grub" "$sandbox/grub.before"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --dry-run)"
    assert_eq "0" "$rc" "dry-run corrupt-for-target: rc=0 (preview does not abort)"
    assert_contains "dry-run preview only; a real run would abort here" "$(cat "$sandbox/out.txt")" "dry-run corrupt-for-target: preview warning present"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "dry-run corrupt-for-target: success/preview line present"
    assert_file_unchanged "$sandbox/etc/default/grub" "$sandbox/grub.before" "dry-run corrupt-for-target: GRUB byte-identical"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run corrupt-for-target: manifest byte-identical"

    sandbox="/tmp/rollback-test-gfx58-dryrun-deploy"
    setup_graphics_harness "$sandbox"
    target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    cp "$sandbox/etc/default/grub" "$sandbox/grub.before"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --dry-run)"
    assert_eq "0" "$rc" "dry-run deploy branch: rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "dry-run deploy branch: success/preview line present"
    assert_contains "Would backup file: $target" "$(cat "$sandbox/out.txt")" "dry-run deploy branch: deploy preview present"
    if [ ! -e "$target" ]; then ok; else fail "dry-run deploy branch: shared target must not be deployed"; fi
    assert_file_unchanged "$sandbox/etc/default/grub" "$sandbox/grub.before" "dry-run deploy branch: GRUB byte-identical"
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "dry-run deploy branch: manifest must not be created"; fi
}

# ---------------------------------------------------------------------------
# 59. real graphics deploy branch with a failing manifest writer (stub
#     sudo python3): the aware failure aborts BEFORE the GRUB edit —
#     rc!=0, no success, GRUB byte-identical, target absent, no record
# ---------------------------------------------------------------------------
test_graphics_real_deploy_aware_failure_pre_grub() {
    local sandbox="/tmp/rollback-test-gfx59-deploy-aware-fail"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    write_failing_python_sudo_stub "$sandbox"
    cp "$sandbox/etc/default/grub" "$sandbox/grub.before"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    if [ "$rc" -ne 0 ]; then ok; else fail "deploy-branch aware failure: rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "deploy-branch aware failure: no success line"
    assert_contains "simulated manifest write failure" "$(cat "$sandbox/out.txt")" "deploy-branch aware failure: writer error (abort reason) is logged"
    assert_not_contains "Removed nomodeset from GRUB" "$(cat "$sandbox/out.txt")" "deploy-branch aware failure: GRUB edit not reached"
    assert_file_unchanged "$sandbox/etc/default/grub" "$sandbox/grub.before" "deploy-branch aware failure: GRUB byte-identical (pre-GRUB abort)"
    if [ ! -e "$target" ]; then ok; else fail "deploy-branch aware failure: shared target must stay absent"; fi
    # Skeleton-less writers (#48): NORECORD and NOMANIFEST both mean
    # no record was created by the failed aware call.
    local _summary_deploy
    _summary_deploy="$(manifest_shared_summary "$sandbox" "$target")"
    if [ "$_summary_deploy" = "NORECORD" ] || [ "$_summary_deploy" = "NOMANIFEST" ]; then ok; else fail "deploy-branch aware failure: no record for the shared target (got: $_summary_deploy)"; fi
}

# ---------------------------------------------------------------------------
# 60. real graphics with a corrupt GRUB record (malformed "components"):
#     the modprobe skip branch registers graphics first (owners become
#     [power, graphics] — a pinned side effect), then the GRUB aware
#     backup aborts before the sed (rc!=0, GRUB byte-identical). After
#     fixing the GRUB record, a rerun succeeds and strips GRUB with
#     owners unchanged.
# ---------------------------------------------------------------------------
test_graphics_real_grub_corrupt_post_modprobe_retry() {
    local sandbox="/tmp/rollback-test-gfx60-grub-corrupt"
    setup_graphics_harness "$sandbox"
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    local grub_file="$sandbox/etc/default/grub"
    seed_power_modprobe "$sandbox"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$grub_file" << 'EOF'
import json, sys
mp, grub = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": grub, "component": "graphics", "components": "graphics", "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$grub_file" "$sandbox/grub.before"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    if [ "$rc" -ne 0 ]; then ok; else fail "GRUB-corrupt run: rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "GRUB-corrupt run: no success line"
    assert_eq '["power", "graphics"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "GRUB-corrupt run: pinned side effect, owners now [power, graphics]"
    assert_file_unchanged "$grub_file" "$sandbox/grub.before" "GRUB-corrupt run: GRUB byte-identical (abort before sed)"
    assert_eq '"graphics"|graphics|True' "$(manifest_shared_summary "$sandbox" "$grub_file")" "GRUB-corrupt run: GRUB record still malformed (components is the string \"graphics\")"
    if [ ! -e "$sandbox/etc/systemd/system/chell-cdclk-fix.service" ]; then ok; else fail "GRUB-corrupt run: service file must stay absent (abort before the install step)"; fi

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$grub_file" << 'EOF'
import json, sys
mp, grub = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
for r in d["records"]:
    if isinstance(r, dict) and r.get("target") == grub:
        r["components"] = ["graphics"]
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "GRUB-corrupt retry: rc=0 after record fix"
    assert_contains "Removed nomodeset from GRUB" "$(cat "$sandbox/out.txt")" "GRUB-corrupt retry: GRUB edit logged"
    assert_eq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' "$(cat "$grub_file")" "GRUB-corrupt retry: GRUB stripped of nomodeset"
    assert_eq '["power", "graphics"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "GRUB-corrupt retry: owners unchanged"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$grub_file")" "GRUB-corrupt retry: GRUB record summary after fix"
}

# ---------------------------------------------------------------------------
# 61. real graphics uninstall with the pending-uninstall marker path
#     pre-created as a directory: the marker write fails while tracked
#     service/script targets are at stake, so the uninstall must abort
#     BEFORE rollback — rc!=0, no success line, records and CUSTOM
#     files untouched (rollback never ran)
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_marker_write_failure_aborts() {
    local sandbox="/tmp/rollback-test-gfx61-marker-dir"
    setup_graphics_harness "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/systemd/system/chell-cdclk-fix.service" "graphics"
        backup_file_manifest_aware "$2/usr-local-bin/chell-cdclk-fix.sh" "graphics"
    '
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"
    mkdir -p "$marker"

    local before_count
    before_count="$(manifest_record_count "$sandbox")"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "marker-is-a-directory uninstall: rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "marker-is-a-directory uninstall: no success line"
    assert_contains "pending-uninstall marker" "$(cat "$sandbox/out.txt")" "marker-is-a-directory uninstall: error mentions the pending marker"
    assert_eq "CUSTOM SERVICE" "$(cat "$service_file")" "marker-is-a-directory uninstall: service file untouched (rollback never ran)"
    assert_eq "CUSTOM SCRIPT" "$(cat "$script_file")" "marker-is-a-directory uninstall: script file untouched (rollback never ran)"
    assert_eq "$before_count" "$(manifest_record_count "$sandbox")" "marker-is-a-directory uninstall: record count unchanged (rollback never ran)"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$service_file")" "marker-is-a-directory uninstall: service record retained unchanged"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$script_file")" "marker-is-a-directory uninstall: script record retained unchanged"
}

# ---------------------------------------------------------------------------
# 62+. Legacy shared-target records (pre-shared-ownership manifests): the
#     recorded owner is the sole "component" with no "components" key, even
#     when both pair components deployed the shared file. Rolling back the
#     recorded owner must materialize the counterpart as co-owner when
#     counterpart evidence exists elsewhere in the manifest, keeping the
#     file until the counterpart also rolls back. Sandbox shared targets
#     use the CROS_ENABLEMENT_*_TARGET seams (set inside each snippet
#     before sourcing lib, manifest targets == seam paths).
# ---------------------------------------------------------------------------
legacy_shared_target_path() {
    # $1=sandbox $2=kind (wp|modprobe); prints the sandbox shared target
    if [ "$2" = "modprobe" ]; then
        printf '%s/etc/modprobe.d/99-hp-chell-power.conf' "$1"
    else
        printf '%s/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf' "$1"
    fi
}

legacy_shared_backup_path() {
    # $1=sandbox $2=kind (wp|modprobe); prints the manual baseline backup
    if [ "$2" = "modprobe" ]; then
        printf '%s/backups/manual/99-hp-chell-power.conf' "$1"
    else
        printf '%s/backups/manual/50-disable-suspend.conf' "$1"
    fi
}

seed_legacy_shared_case() {
    # $1=sandbox $2=kind (wp|modprobe) $3=legacy_owner $4=was_existing
    # (true|false) $5=evidence_component ("" = no evidence) $6=evidence_target
    # [$7=evidence_mode: record|service|group, default record]. For record
    # mode $6 is the exclusive file target; for service mode it is the
    # unit name; for group mode it is the group name (user fixed to
    # testuser, matching manifest_add_group's record shape). Writes the
    # current shared file, a manual ORIGINAL backup when was_existing is
    # true, and a hand-written manifest exactly as the pre-shared-ownership
    # writer produced it (target/component/was_existing/installed_at/
    # backup_path, no "components" key). Prints the shared target path.
    local sandbox="$1" kind="$2" owner="$3" was_existing="$4"
    local evidence_comp="${5:-}" evidence_target="${6:-}" evidence_mode="${7:-record}"
    local target backup_path backup_record
    target="$(legacy_shared_target_path "$sandbox" "$kind")"
    backup_path="$(legacy_shared_backup_path "$sandbox" "$kind")"
    rm -rf "$sandbox"
    mkdir -p "$(dirname "$target")" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'CUSTOM-SHARED\n' > "$target"
    backup_record=""
    if [ "$was_existing" = "true" ]; then
        printf 'ORIGINAL\n' > "$backup_path"
        backup_record="$backup_path"
    fi
    if [ "$evidence_mode" = "record" ] && [ -n "$evidence_comp" ] && [ -n "$evidence_target" ]; then
        mkdir -p "$(dirname "$evidence_target")"
        printf 'CUSTOM-EVIDENCE\n' > "$evidence_target"
    fi
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$owner" "$was_existing" "$backup_record" "$evidence_comp" "$evidence_target" "$evidence_mode" << 'EOF'
import json, sys
mp, target, owner, was_existing, backup_path, evidence_comp, evidence_target, evidence_mode = sys.argv[1:9]
installed_at = "2024-01-01 00:00:00"
records = [{
    "target": target, "component": owner,
    "was_existing": was_existing == "true",
    "installed_at": installed_at, "backup_path": backup_path
}]
services = []
groups = []
if evidence_comp:
    if evidence_mode == "service":
        services.append({
            "name": evidence_target or "demo-evidence.service",
            "component": evidence_comp, "was_enabled": True, "was_active": False
        })
    elif evidence_mode == "group":
        groups.append({
            "group": evidence_target or "plugdev", "user": "testuser",
            "component": evidence_comp, "was_member": False
        })
    elif evidence_target:
        records.append({
            "target": evidence_target, "component": evidence_comp,
            "was_existing": False, "installed_at": installed_at, "backup_path": ""
        })
data = {"version": "2.0", "records": records, "services": services, "groups": groups}
json.dump(data, open(mp, "w"), indent=2)
EOF
    printf '%s' "$target"
}

manifest_record_field() {
    # $1=sandbox $2=target $3=field; prints the field value, "<absent>"
    # when the record has no such field, or NORECORD/NOMANIFEST
    python3 -c '
import json, os, sys
mp, target, field = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(mp):
    print("NOMANIFEST")
    raise SystemExit
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        print(r[field] if field in r else "<absent>")
        raise SystemExit
print("NORECORD")
' "$1/manifest/install-manifest.json" "$2" "$3"
}

run_legacy_shared_rollback() {
    # $1=sandbox $2=component $3=outfile [$4=dry-run flag 1/0]; echoes rc.
    # Sets the CROS_ENABLEMENT_* shared-target seams to the sandbox paths
    # before sourcing lib, so the exported CHELL_SHARED_* constants equal
    # the seeded manifest targets.
    run_sandboxed_capture "$1" "$3" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        if [ "${4:-0}" = "1" ]; then
            export DRY_RUN=1
        fi
        source "$1/lib/backup.sh"
        rollback_component "$3"
    ' "$2" "${4:-0}"
}

# ---------------------------------------------------------------------------
# 62. WP dual, audio-first legacy owner, was_existing=false: power evidence
#     (exclusive power record) materializes power as co-owner on audio
#     rollback; power rollback then removes the created file
# ---------------------------------------------------------------------------
test_legacy_shared_wp_dual_audio_first_new() {
    local sandbox="/tmp/rollback-test-legacy62-wp-audio-first-new"
    local target evidence_target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#62: seeded legacy WP record has no components key"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#62: audio rollback succeeds with power evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#62: materialization is logged"
    assert_contains "$target" "$(cat "$sandbox/out.txt")" "#62: log names the shared WP target"
    assert_contains "counterpart power" "$(cat "$sandbox/out.txt")" "#62: log names materialized counterpart power"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#62: log names the evidence basis"
    assert_contains "Re-run the power installer to confirm ownership" "$(cat "$sandbox/out.txt")" "#62: log states the remedy"
    assert_contains "full uninstall needs no reconciliation" "$(cat "$sandbox/out.txt")" "#62: log notes full uninstall needs no reconciliation"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#62: file kept byte-identical after audio rollback"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#62: record persisted with components=[power]"
    assert_eq "" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#62: baseline backup_path preserved (empty)"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#62: baseline installed_at preserved"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#62: power exclusive record unchanged by audio rollback"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#62: power rollback succeeds as last owner"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#62: no materialization on the now-new-format record"
    if [ ! -e "$target" ]; then ok; else fail "#62: last owner power removes the created WP file"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#62: shared record dropped after power rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#62: all records dropped after power rollback"
}

# ---------------------------------------------------------------------------
# 63. WP dual, audio-first legacy owner, was_existing=true: same
#     materialization, power rollback restores the ORIGINAL backup content
# ---------------------------------------------------------------------------
test_legacy_shared_wp_dual_audio_first_existing() {
    local sandbox="/tmp/rollback-test-legacy63-wp-audio-first-existing"
    local target backup_path
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "true" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    backup_path="$(legacy_shared_backup_path "$sandbox" "wp")"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#63: audio rollback succeeds with power evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#63: materialization is logged"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#63: file kept byte-identical after audio rollback"
    assert_eq "CUSTOM-SHARED" "$(cat "$target")" "#63: CUSTOM kept, ORIGINAL not restored early"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#63: record persisted with components=[power], was_existing preserved"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#63: baseline backup_path preserved"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#63: baseline installed_at preserved"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#63: power rollback succeeds as last owner"
    assert_eq "ORIGINAL" "$(cat "$target")" "#63: last owner power restores the ORIGINAL backup content"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#63: shared record dropped after power rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#63: all records dropped after power rollback"
}

# ---------------------------------------------------------------------------
# 64. WP dual, power-first legacy owner, was_existing=true: mirror with
#     audio evidence (exclusive audio record)
# ---------------------------------------------------------------------------
test_legacy_shared_wp_dual_power_first_existing() {
    local sandbox="/tmp/rollback-test-legacy64-wp-power-first-existing"
    local target evidence_target backup_path
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "true" "audio" "$sandbox/etc/audio-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/audio-exclusive.conf"
    backup_path="$(legacy_shared_backup_path "$sandbox" "wp")"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#64: power rollback succeeds with audio evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#64: materialization is logged"
    assert_contains "counterpart audio" "$(cat "$sandbox/out.txt")" "#64: log names materialized counterpart audio"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#64: log names the audio evidence basis"
    assert_contains "Re-run the audio installer to confirm ownership" "$(cat "$sandbox/out.txt")" "#64: log states the remedy"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#64: file kept byte-identical after power rollback"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#64: record persisted with components=[audio]"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#64: baseline backup_path preserved"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#64: audio rollback succeeds as last owner"
    assert_eq "ORIGINAL" "$(cat "$target")" "#64: last owner audio restores the ORIGINAL backup content"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#64: shared record dropped after audio rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#64: all records dropped after audio rollback"
}

# ---------------------------------------------------------------------------
# 65. WP genuine single, audio-only (no power evidence anywhere): audio
#     rollback is unchanged destructive behaviour (created file removed)
# ---------------------------------------------------------------------------
test_legacy_shared_wp_single_audio_only() {
    local sandbox="/tmp/rollback-test-legacy65-wp-single-audio"
    local target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "" "" "record")"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#65: seeded genuine-single legacy record"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#65: genuine-single audio rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#65: no materialization without evidence"
    if [ ! -e "$target" ]; then ok; else fail "#65: genuine-single audio rollback removes the created file"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#65: record dropped after audio rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#65: no records remain"
}

# ---------------------------------------------------------------------------
# 66. WP genuine single, power-only (no audio evidence): power rollback
#     restores the ORIGINAL backup (mirror of #65)
# ---------------------------------------------------------------------------
test_legacy_shared_wp_single_power_only() {
    local sandbox="/tmp/rollback-test-legacy66-wp-single-power"
    local target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "true" "" "" "record")"
    assert_eq 'null|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#66: seeded genuine-single legacy record"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#66: genuine-single power rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#66: no materialization without evidence"
    assert_eq "ORIGINAL" "$(cat "$target")" "#66: genuine-single power rollback restores the ORIGINAL"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#66: record dropped after power rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#66: no records remain"
}

# ---------------------------------------------------------------------------
# 67. Modprobe dual, power-first legacy owner, was_existing=false: graphics
#     evidence (GRUB-like graphics record, different target) materializes
#     graphics; graphics rollback then removes the created file
# ---------------------------------------------------------------------------
test_legacy_shared_modprobe_dual_power_first_new() {
    local sandbox="/tmp/rollback-test-legacy67-modprobe-power-first-new"
    local target evidence_target
    target="$(seed_legacy_shared_case "$sandbox" "modprobe" "power" "false" "graphics" "$sandbox/etc/default/grub" "record")"
    evidence_target="$sandbox/etc/default/grub"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#67: power rollback succeeds with graphics evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#67: materialization is logged"
    assert_contains "$target" "$(cat "$sandbox/out.txt")" "#67: log names the shared modprobe target"
    assert_contains "counterpart graphics" "$(cat "$sandbox/out.txt")" "#67: log names materialized counterpart graphics"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#67: log names the GRUB-like evidence basis"
    assert_contains "Re-run the graphics installer to confirm ownership" "$(cat "$sandbox/out.txt")" "#67: log states the remedy"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#67: file kept byte-identical after power rollback"
    assert_eq '["graphics"]|graphics|False' "$(manifest_shared_summary "$sandbox" "$target")" "#67: record persisted with components=[graphics]"
    assert_eq 'null|graphics|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#67: graphics evidence record unchanged by power rollback"

    rc="$(run_legacy_shared_rollback "$sandbox" "graphics" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#67: graphics rollback succeeds as last owner"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#67: no materialization on the now-new-format record"
    if [ ! -e "$target" ]; then ok; else fail "#67: last owner graphics removes the created modprobe file"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#67: shared record dropped after graphics rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#67: all records dropped after graphics rollback"
}

# ---------------------------------------------------------------------------
# 68. Modprobe dual, graphics-first legacy owner, was_existing=true: power
#     evidence (WP record owned by power, different target) materializes
#     power; power rollback restores the ORIGINAL modprobe content
# ---------------------------------------------------------------------------
test_legacy_shared_modprobe_dual_graphics_first_existing() {
    local sandbox="/tmp/rollback-test-legacy68-modprobe-graphics-first-existing"
    local target evidence_target backup_path
    target="$(legacy_shared_target_path "$sandbox" "modprobe")"
    evidence_target="$(legacy_shared_target_path "$sandbox" "wp")"
    target="$(seed_legacy_shared_case "$sandbox" "modprobe" "graphics" "true" "power" "$evidence_target" "record")"
    backup_path="$(legacy_shared_backup_path "$sandbox" "modprobe")"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "graphics" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#68: graphics rollback succeeds with power evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#68: materialization is logged"
    assert_contains "counterpart power" "$(cat "$sandbox/out.txt")" "#68: log names materialized counterpart power"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#68: log names the WP evidence basis"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#68: file kept byte-identical after graphics rollback"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#68: record persisted with components=[power]"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#68: baseline backup_path preserved"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#68: WP power evidence record unchanged by graphics rollback"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#68: power rollback succeeds as last owner"
    assert_eq "ORIGINAL" "$(cat "$target")" "#68: last owner power restores the ORIGINAL modprobe content"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#68: shared record dropped after power rollback"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#68: WP evidence record dropped by its own power rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#68: all records dropped after power rollback"
}

# ---------------------------------------------------------------------------
# 69. Counterpart-first legacy: WP owner audio with a power-owned exclusive
#     evidence record. Power rollback first is a WP no-op (evidence may
#     vanish via its own rollback); the later audio rollback then correctly
#     treats the file as genuine-single and restores the ORIGINAL
# ---------------------------------------------------------------------------
test_legacy_shared_counterpart_first() {
    local sandbox="/tmp/rollback-test-legacy69-counterpart-first"
    local target evidence_target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "true" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#69: counterpart-first power rollback succeeds as WP no-op"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#69: no materialization on non-owner rollback"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#69: WP file untouched by counterpart rollback"
    assert_eq 'null|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#69: legacy WP record unchanged (still no components) after power rollback"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#69: power exclusive record dropped by its own rollback"
    if [ ! -e "$evidence_target" ]; then ok; else fail "#69: power exclusive file removed by its own rollback"; fi
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#69: only the legacy WP record remains"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#69: later audio rollback succeeds with evidence gone"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#69: no materialization once evidence has vanished"
    assert_eq "ORIGINAL" "$(cat "$target")" "#69: audio rollback restores the ORIGINAL (genuine-single once evidence is gone)"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#69: WP record dropped after audio rollback"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#69: no records remain"
}

# ---------------------------------------------------------------------------
# 70. "all" rollback on a WP dual legacy record: exempt from reconciliation,
#     restores once and drops the record regardless of evidence
# ---------------------------------------------------------------------------
test_legacy_shared_rollback_all() {
    local sandbox="/tmp/rollback-test-legacy70-rollback-all"
    local target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "true" "power" "$sandbox/etc/power-exclusive.conf" "record")"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "all" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#70: rollback all succeeds on WP dual legacy record"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#70: rollback all never materializes"
    assert_eq "ORIGINAL" "$(cat "$target")" "#70: rollback all restores the ORIGINAL once"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#70: shared record dropped by rollback all"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#70: all records dropped by rollback all"
}

# ---------------------------------------------------------------------------
# 71. Dry-run WP dual legacy: preview mutates nothing (manifest
#     byte-identical, file unchanged, record still legacy/no components)
# ---------------------------------------------------------------------------
test_legacy_shared_dry_run() {
    local sandbox="/tmp/rollback-test-legacy71-dry-run"
    local target evidence_target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt" "1")"
    assert_eq "0" "$rc" "#71: dry-run audio rollback preview succeeds"
    assert_contains "would be KEPT via materialized co-owner power" "$(cat "$sandbox/out.txt")" "#71: dry-run previews the legacy shared file kept via materialized co-owner"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#71: dry-run leaves manifest byte-identical"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#71: dry-run leaves file unchanged"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#71: dry-run record still legacy (no components materialized)"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#71: dry-run evidence record unchanged"
}

# ---------------------------------------------------------------------------
# 72. New-format control: WP record already carries components=["audio"]
#     (no legacy fallback) with power evidence present. Audio rollback
#     removes the file (never materializes on new-format records)
# ---------------------------------------------------------------------------
test_legacy_shared_new_format_control() {
    local sandbox="/tmp/rollback-test-legacy72-new-format"
    local target evidence_target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["components"] = ["audio"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#72: seeded new-format WP record"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#72: new-format control audio rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#72: no materialization on new-format record despite evidence"
    if [ ! -e "$target" ]; then ok; else fail "#72: new-format audio rollback removes the created file"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#72: shared record dropped after audio rollback"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#72: power evidence record itself untouched by audio rollback"
}

# ---------------------------------------------------------------------------
# 73. Evidence via services/groups (not just records): WP legacy owner
#     audio with a power service record, and WP legacy owner power with an
#     audio group record. Each materializes its counterpart on owner
#     rollback; the counterpart rollback then removes the created file.
# ---------------------------------------------------------------------------
test_legacy_shared_service_group_evidence() {
    local sandbox="/tmp/rollback-test-legacy73-service-evidence"
    local target
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "chell-power-evidence.service" "service")"
    cp "$target" "$sandbox/shared.before"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#73: audio rollback succeeds with power service evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#73: service-evidence materialization is logged"
    assert_contains "chell-power-evidence.service" "$(cat "$sandbox/out.txt")" "#73: log names the service evidence basis"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#73: file kept byte-identical on service evidence"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#73: record persisted with components=[power] on service evidence"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "#73: power service record still present after audio rollback"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#73: power rollback succeeds as last owner (service evidence case)"
    if [ ! -e "$target" ]; then ok; else fail "#73: last owner power removes the created file (service evidence)"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#73: shared record dropped after power rollback (service evidence)"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "#73: power service record dropped by counterpart (power) rollback"

    sandbox="/tmp/rollback-test-legacy73-group-evidence"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "false" "audio" "plugdev" "group")"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#73: power rollback succeeds with audio group evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#73: group-evidence materialization is logged"
    assert_contains "plugdev" "$(cat "$sandbox/out.txt")" "#73: log names the group evidence basis"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#73: file kept byte-identical on group evidence"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#73: record persisted with components=[audio] on group evidence"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "#73: audio group record still present after power rollback"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#73: audio rollback succeeds as last owner (group evidence case)"
    if [ ! -e "$target" ]; then ok; else fail "#73: last owner audio removes the created file (group evidence)"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#73: shared record dropped after audio rollback (group evidence)"
    # Group entries are never mutated by rollback_component, so the
    # audio group evidence record survives even the counterpart rollback.
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "#73: audio group record still present at end (groups never mutated by rollback)"
}

# ---------------------------------------------------------------------------
# 74. Falsy-but-malformed "components" on a legacy shared record is NOT
#     legacy: null/""/0/false/{} with counterpart evidence present keep
#     the isolated-failure contract (rc=1, file and record unchanged, no
#     materialization). components=[] is the one falsy shape that IS
#     legacy-readable (per rec_owners) and materializes with evidence.
# ---------------------------------------------------------------------------
test_legacy_shared_falsy_malformed_components() {
    local sandbox="/tmp/rollback-test-legacy74-falsy"
    local target rc shape_json shape_label expected_components

    for shape_json in 'null' '""' '0' 'false' '{}'; do
        case "$shape_json" in
            'null')
                shape_label="null"
                expected_components="null"
                ;;
            '""')
                shape_label="empty-string"
                expected_components='""'
                ;;
            '0')
                shape_label="zero"
                expected_components="0"
                ;;
            'false')
                shape_label="false"
                expected_components="false"
                ;;
            '{}')
                shape_label="empty-object"
                expected_components="{}"
                ;;
        esac
        sandbox="/tmp/rollback-test-legacy74-falsy-$shape_label"
        target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
        sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$shape_json" << 'EOF'
import json, sys
mp, target, shape_json = sys.argv[1:4]
shape_value = json.loads(shape_json)
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["components"] = shape_value
json.dump(d, open(mp, "w"), indent=2)
EOF
        cp "$target" "$sandbox/shared.before"
        assert_eq "$expected_components|audio|False" "$(manifest_shared_summary "$sandbox" "$target")" "#74: seeded falsy-malformed components=$shape_label"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "#74: seeded record count with components=$shape_label"

        rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
        assert_eq "1" "$rc" "#74: falsy-malformed components=$shape_label fails isolated on audio rollback"
        assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#74: no materialization for falsy-malformed components=$shape_label"
        assert_file_unchanged "$target" "$sandbox/shared.before" "#74: file unchanged for falsy-malformed components=$shape_label"
        assert_eq "$expected_components|audio|False" "$(manifest_shared_summary "$sandbox" "$target")" "#74: record unchanged for falsy-malformed components=$shape_label"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "#74: record count unchanged for falsy-malformed components=$shape_label"
    done

    # components=[] is legacy-readable and materializes with evidence.
    sandbox="/tmp/rollback-test-legacy74-empty-list"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["components"] = []
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    assert_eq '[]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#74: seeded components=[] WP record"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#74: components=[] audio rollback succeeds with power evidence materialized"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#74: components=[] materialization is logged"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#74: file kept byte-identical for components=[]"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#74: record persisted with components=[power] for components=[]"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#74: record count unchanged for components=[] materialization"
}

# ---------------------------------------------------------------------------
# 75. Truthy malformed shared "components" and evidence attribution:
#     (d) shared record components="power" with evidence fails isolated
#         (rc=1, unchanged, no materialization);
#     (e) counterpart evidence record with malformed components="power"
#         plus component="power" materializes via fallback attribution;
#     (f) counterpart evidence record with valid components=["power"]
#         materializes via the valid-list attribution branch;
#     (g) a service whose legacy component is the requesting component
#         is skipped as evidence even when its components list names
#         the counterpart (services are dropped by component alone).
# ---------------------------------------------------------------------------
test_legacy_shared_truthy_malformed_and_evidence_attribution() {
    local sandbox="/tmp/rollback-test-legacy75-truthy-malformed"
    local target evidence_target rc

    # (d) Truthy malformed components="power" on the shared record.
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["components"] = "power"
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    assert_eq '"power"|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#75(d): seeded truthy-malformed WP record"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#75(d): seeded record count"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "1" "$rc" "#75(d): truthy-malformed shared record fails isolated on audio rollback"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#75(d): no materialization for truthy-malformed shared record"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#75(d): file unchanged for truthy-malformed shared record"
    assert_eq '"power"|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#75(d): shared record unchanged for truthy-malformed components"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#75(d): record count unchanged for truthy-malformed shared record"

    # (e) Evidence record: malformed components="power", component="power"
    #     (entry_owners falls back to the legacy component field).
    sandbox="/tmp/rollback-test-legacy75-evidence-malformed"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$evidence_target" << 'EOF'
import json, sys
mp, evidence_target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == evidence_target:
        r["components"] = "power"
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    assert_eq '"power"|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#75(e): seeded malformed evidence record"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#75(e): audio rollback succeeds with malformed-evidence fallback attribution"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#75(e): malformed evidence materialization is logged"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#75(e): log names the malformed evidence record"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#75(e): file kept byte-identical on malformed evidence"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#75(e): record persisted with components=[power] on malformed evidence"
    assert_eq '"power"|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#75(e): malformed evidence record unchanged by audio rollback"

    # (f) Evidence record: valid components=["power"] (entry_owners
    #     valid-list branch).
    sandbox="/tmp/rollback-test-legacy75-evidence-valid"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$evidence_target" << 'EOF'
import json, sys
mp, evidence_target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == evidence_target:
        r["components"] = ["power"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#75(f): seeded valid-list evidence record"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#75(f): audio rollback succeeds with valid-list evidence attribution"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#75(f): valid-list evidence materialization is logged"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#75(f): log names the valid-list evidence record"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#75(f): file kept byte-identical on valid-list evidence"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#75(f): record persisted with components=[power] on valid-list evidence"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#75(f): valid-list evidence record unchanged by audio rollback"

    # (g) Service evidence skipped when its legacy component is the
    #     requesting component, even if components=["power"] names the
    #     counterpart: no materialization, created file removed.
    sandbox="/tmp/rollback-test-legacy75-service-skip"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "chell-power-skip-evidence.service" "service")"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
for s in d["services"]:
    s["component"] = "audio"
    s["components"] = ["power"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "#75(g): seeded requesting-component service record"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#75(g): audio rollback succeeds without service-skip materialization"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#75(g): requesting-component service is not counterpart evidence"
    if [ ! -e "$target" ]; then ok; else fail "#75(g): created WP file removed when service evidence is skipped"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#75(g): shared record dropped when service evidence is skipped"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "#75(g): requesting-component service dropped by its own service pass"
}

# ---------------------------------------------------------------------------
# 76. Out-of-scope legacy shared record with evidence: owner rollback is
#     a no-op (rc=0, no materialization persisted, file and manifest
#     semantically unchanged, record still legacy). The custom snippet
#     overrides CROS_ENABLEMENT_ALLOWED_PREFIXES to exclude the sandbox
#     target dir before sourcing (run_sandboxed sets a permitting value
#     in the environment, which the snippet replaces).
# ---------------------------------------------------------------------------
test_legacy_shared_out_of_scope() {
    local sandbox="/tmp/rollback-test-legacy76-out-of-scope"
    local target evidence_target rc
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    cp "$target" "$sandbox/shared.before"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#76: seeded legacy WP record"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#76: seeded record count"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#76: out-of-scope audio rollback succeeds as no-op"
    assert_contains "[SKIPPED OUT-OF-SCOPE TARGET]" "$(cat "$sandbox/out.txt")" "#76: shared record skipped as out-of-scope"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#76: no materialization for out-of-scope record"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#76: file unchanged for out-of-scope record"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#76: record still legacy (no components materialized) for out-of-scope"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#76: evidence record unchanged for out-of-scope"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#76: record count unchanged for out-of-scope"
}

# ---------------------------------------------------------------------------
# 77. Phase 4 dry-run preview classification on a mixed fixture, cloned
#     A/B: (i) valid own record, (ii) valid shared record rolled back by
#     its non-first owner, (iii) malformed-components record attributed
#     to the target, (iv) malformed-components record unattributed. The
#     preview on A distinguishes kept/partial/untouched and mutates
#     nothing; the real rollback on B matches it (rc=1, (i) restored and
#     dropped, (ii) released only, (iii)/(iv) kept). The B run also pins
#     the Processing line naming the requesting component.
# ---------------------------------------------------------------------------
seed_phase4_preview_mixed() {
    # $1=sandbox; writes the mixed records plus ORIGINAL backups and
    # CUSTOM current files.
    local sandbox="$1"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-BADATTR\n' > "$sandbox/backups/manual/bad-attributed.conf"
    printf 'CUSTOM-BADATTR\n' > "$sandbox/etc/bad-attributed.conf"
    printf 'ORIGINAL-BADUNATTR\n' > "$sandbox/backups/manual/bad-unattributed.conf"
    printf 'CUSTOM-BADUNATTR\n' > "$sandbox/etc/bad-unattributed.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
def record(name, component, components):
    return {
        "target": f"{sandbox}/etc/{name}",
        "component": component,
        "components": components,
        "was_existing": True,
        "backup_path": f"{sandbox}/backups/manual/{name}",
    }
records = [
    record("own.conf", "demo", ["demo"]),
    record("shared.conf", "other", ["other", "demo"]),
    record("bad-attributed.conf", "demo", [123]),
    record("bad-unattributed.conf", "othercomp", [123]),
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
}

test_phase4_preview_mixed_fixture() {
    local sandbox_a="/tmp/rollback-test-phase4-mixed-a"
    local sandbox_b="/tmp/rollback-test-phase4-mixed-b"
    seed_phase4_preview_mixed "$sandbox_a"
    seed_phase4_preview_mixed "$sandbox_b"
    cp "$sandbox_a/manifest/install-manifest.json" "$sandbox_a/manifest.before"
    cp "$sandbox_a/etc/own.conf" "$sandbox_a/own.before"
    cp "$sandbox_a/etc/shared.conf" "$sandbox_a/shared.before"
    cp "$sandbox_a/etc/bad-attributed.conf" "$sandbox_a/bad-attributed.before"
    cp "$sandbox_a/etc/bad-unattributed.conf" "$sandbox_a/bad-unattributed.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox_a" "$sandbox_a/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#77: dry-run mixed preview succeeds (rc=0)"
    assert_file_unchanged "$sandbox_a/manifest/install-manifest.json" "$sandbox_a/manifest.before" "#77: dry-run leaves the mixed manifest byte-identical"
    assert_file_unchanged "$sandbox_a/etc/own.conf" "$sandbox_a/own.before" "#77: dry-run leaves own file unchanged"
    assert_file_unchanged "$sandbox_a/etc/shared.conf" "$sandbox_a/shared.before" "#77: dry-run leaves shared file unchanged"
    assert_file_unchanged "$sandbox_a/etc/bad-attributed.conf" "$sandbox_a/bad-attributed.before" "#77: dry-run leaves attributed-malformed file unchanged"
    assert_file_unchanged "$sandbox_a/etc/bad-unattributed.conf" "$sandbox_a/bad-unattributed.before" "#77: dry-run leaves unattributed-malformed file unchanged"
    assert_contains "$sandbox_a/etc/shared.conf would be KEPT for other owners (other) after releasing demo" "$(cat "$sandbox_a/out.txt")" "#77: dry-run previews shared record kept for other owners"
    assert_contains "bad-attributed.conf" "$(cat "$sandbox_a/out.txt")" "#77: dry-run names the attributed malformed record"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox_a/out.txt")" "#77: dry-run previews attributed malformed record as a per-record failure"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox_a/out.txt")" "#77: dry-run previews services-first partial rollback for the attributed failure"
    assert_contains "partial rollback" "$(cat "$sandbox_a/out.txt")" "#77: dry-run previews a partial rollback, not a blanket failure"
    assert_contains "bad-unattributed.conf" "$(cat "$sandbox_a/out.txt")" "#77: dry-run names the unattributed malformed record"
    assert_contains "is not attributed to demo: a real rollback would keep it untouched and it would not fail the demo rollback" "$(cat "$sandbox_a/out.txt")" "#77: dry-run previews unattributed malformed record as untouched/no-fail"
    assert_not_contains "before modifying any files" "$(cat "$sandbox_a/out.txt")" "#77: mixed preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox_a/out.txt")" "#77: mixed preview does not use the fatal corrupt wording"

    rc="$(run_sandboxed_capture "$sandbox_b" "$sandbox_b/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#77: real mixed rollback fails on the attributed malformed record (rc=1)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox_b/etc/own.conf")" "#77: real rollback restores the valid own record"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/own.conf")" "#77: real rollback drops the valid own record"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox_b/etc/shared.conf")" "#77: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/shared.conf")" "#77: real rollback releases only demo from the shared record"
    assert_contains "Processing rollback for: $sandbox_b/etc/shared.conf (component: demo)" "$(cat "$sandbox_b/out.txt")" "#77: Processing line names the requesting (non-first) owner"
    assert_not_contains "Processing rollback for: $sandbox_b/etc/shared.conf (component: other)" "$(cat "$sandbox_b/out.txt")" "#77: Processing line does not name the legacy first owner for a non-first rollback"
    assert_eq "CUSTOM-BADATTR" "$(cat "$sandbox_b/etc/bad-attributed.conf")" "#77: real rollback leaves the attributed malformed file intact"
    assert_eq "[123]|demo|True" "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/bad-attributed.conf")" "#77: real rollback keeps the attributed malformed record unchanged"
    assert_eq "CUSTOM-BADUNATTR" "$(cat "$sandbox_b/etc/bad-unattributed.conf")" "#77: real rollback leaves the unattributed malformed file untouched"
    assert_eq "[123]|othercomp|True" "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/bad-unattributed.conf")" "#77: real rollback keeps the unattributed malformed record untouched"
    assert_eq "3" "$(manifest_record_count "$sandbox_b")" "#77: real rollback keeps shared+malformed records, drops only own"

    rc="$(run_sandboxed_capture "$sandbox_b" "$sandbox_b/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "1" "$rc" "#77: rollback all after demo still fails on the malformed records (rc=1)"
    assert_contains "Processing rollback for: $sandbox_b/etc/shared.conf (component: other)" "$(cat "$sandbox_b/out.txt")" "#77: Processing line for all keeps the per-record component"
}

# ---------------------------------------------------------------------------
# 78. Phase 4 unattributed-only malformed record: the preview warns
#     untouched/no-fail, and the real rollback succeeds (rc=0) with the
#     own record processed and the malformed record kept untouched
# ---------------------------------------------------------------------------
test_phase4_preview_unattributed_only() {
    local sandbox="/tmp/rollback-test-phase4-unattributed-only"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    printf 'ORIGINAL-OTHER\n' > "$sandbox/backups/manual/other-bad.conf"
    printf 'CUSTOM-OTHER\n' > "$sandbox/etc/other-bad.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/own.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/own.conf"},
    {"target": f"{sandbox}/etc/other-bad.conf", "component": "othercomp", "components": [123], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/other-bad.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/own.conf" "$sandbox/own.before"
    cp "$sandbox/etc/other-bad.conf" "$sandbox/other.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#78: dry-run unattributed-only preview succeeds (rc=0)"
    assert_contains "$sandbox/etc/other-bad.conf" "$(cat "$sandbox/out.txt")" "#78: dry-run names the unattributed malformed record"
    assert_contains "is not attributed to demo: a real rollback would keep it untouched and it would not fail the demo rollback" "$(cat "$sandbox/out.txt")" "#78: dry-run previews unattributed malformed record as untouched/no-fail"
    assert_not_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#78: dry-run does not preview a partial rollback for an unattributed record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#78: unattributed-only preview does not use the fatal wording"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#78: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/own.conf" "$sandbox/own.before" "#78: dry-run leaves own file unchanged"
    assert_file_unchanged "$sandbox/etc/other-bad.conf" "$sandbox/other.before" "#78: dry-run leaves unattributed file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#78: real rollback succeeds despite the unattributed malformed record (rc=0)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox/etc/own.conf")" "#78: real rollback restores the own record"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/own.conf")" "#78: real rollback drops the own record"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other-bad.conf")" "#78: real rollback leaves the unattributed file untouched"
    assert_eq "[123]|othercomp|True" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/other-bad.conf")" "#78: real rollback keeps the unattributed malformed record untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#78: only the unattributed malformed record remains"
}

# ---------------------------------------------------------------------------
# 79. Phase 4 non-object record preview: a non-dict record is a
#     per-record failure for every component (kept, partial rollback),
#     not the fatal-before-modifying class; the real rollback fails
#     (rc=1) while still restoring the valid sibling
# ---------------------------------------------------------------------------
test_phase4_preview_nondict_record() {
    local sandbox="/tmp/rollback-test-phase4-nondict"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/own.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/own.conf"},
    "bogus-record",
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/own.conf" "$sandbox/own.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#79: dry-run non-object preview succeeds (rc=0)"
    assert_contains "malformed record (not an object)" "$(cat "$sandbox/out.txt")" "#79: dry-run names the non-object record"
    assert_contains "would fail a real rollback for every component and be kept" "$(cat "$sandbox/out.txt")" "#79: dry-run previews non-object record as a failure for every component"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox/out.txt")" "#79: dry-run previews services-first partial rollback for the non-object record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#79: non-object preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#79: non-object preview does not use the fatal corrupt wording"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#79: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/own.conf" "$sandbox/own.before" "#79: dry-run leaves own file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#79: real rollback fails on the non-object record (rc=1)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox/etc/own.conf")" "#79: real rollback still restores the valid sibling"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/own.conf")" "#79: real rollback drops the valid sibling record"
    assert_eq '["bogus-record"]' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["records"]))' "$sandbox/manifest/install-manifest.json")" "#79: real rollback keeps only the non-object record"
}

# ---------------------------------------------------------------------------
# 80. Phase 4 non-string target/backup_path preview: attribution follows
#     the real records loop (owners from a valid "components" list, else
#     the legacy component fallback). An attributed non-string target
#     fails per-record; an unattributed non-string backup_path is kept
#     untouched and does not fail the rollback
# ---------------------------------------------------------------------------
test_phase4_preview_bad_target_backup_path() {
    local sandbox="/tmp/rollback-test-phase4-badtypes"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    printf 'CUSTOM-OTHER\n' > "$sandbox/etc/other.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/own.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/own.conf"},
    {"target": 123, "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": ""},
    {"target": f"{sandbox}/etc/other.conf", "component": "othercomp", "was_existing": True, "backup_path": 123},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/own.conf" "$sandbox/own.before"
    cp "$sandbox/etc/other.conf" "$sandbox/other.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#80: dry-run bad-type preview succeeds (rc=0)"
    assert_contains "(target is not a non-empty string) attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#80: dry-run previews attributed non-string target as a per-record failure"
    assert_contains "(backup_path is not a string) is not attributed to demo: a real rollback would keep it untouched and it would not fail the demo rollback" "$(cat "$sandbox/out.txt")" "#80: dry-run previews unattributed non-string backup_path as untouched/no-fail"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox/out.txt")" "#80: dry-run previews services-first partial rollback for the attributed type failure"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#80: bad-type preview does not use the fatal-before-modifying wording"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#80: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/own.conf" "$sandbox/own.before" "#80: dry-run leaves own file unchanged"
    assert_file_unchanged "$sandbox/etc/other.conf" "$sandbox/other.before" "#80: dry-run leaves other file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#80: real rollback fails on the attributed non-string target (rc=1)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox/etc/own.conf")" "#80: real rollback still restores the valid sibling"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/own.conf")" "#80: real rollback drops the valid sibling record"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other.conf")" "#80: real rollback leaves the unattributed bad-backup_path file untouched"
    assert_eq "123" "$(manifest_record_field "$sandbox" "$sandbox/etc/other.conf" "backup_path")" "#80: real rollback keeps the unattributed record (backup_path still 123)"
    assert_eq "True" "$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and r.get("target") == 123 for r in json.load(open(sys.argv[1]))["records"]))' "$sandbox/manifest/install-manifest.json")" "#80: real rollback keeps the attributed bad-target record"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#80: real rollback keeps both bad-type records"
}

# ---------------------------------------------------------------------------
# 81. Phase 4 preview per-record isolation: an attributed NUL-byte target
#     (seeded as a \u0000 JSON escape, restored to a NUL char by
#     json.load) crashes os.path.realpath in the preview. The preview
#     must isolate it (attributed unpreviewable note, partial rollback),
#     still preview the valid shared sibling, mutate nothing, and not
#     fall back to the fatal corrupt/before-modifying wording. The real
#     rollback isolates it too (rc=1, sibling released, record kept).
# ---------------------------------------------------------------------------
test_phase4_preview_nul_target() {
    local sandbox="/tmp/rollback-test-phase4-nul"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-BAD\n' > "$sandbox/backups/manual/bad.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/bad\x00.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/bad.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#81: dry-run NUL-target preview succeeds (rc=0)"
    assert_contains "unpreviewable record (ValueError)" "$(cat "$sandbox/out.txt")" "#81: dry-run isolates the NUL target as unpreviewable (ValueError)"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#81: dry-run previews the NUL record as an attributed per-record failure"
    assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#81: dry-run previews the NUL record as a partial rollback"
    assert_contains "$sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo" "$(cat "$sandbox/out.txt")" "#81: dry-run still previews the valid shared sibling after the NUL record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#81: NUL preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#81: NUL preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#81: NUL preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#81: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#81: dry-run leaves the shared file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#81: real rollback fails on the NUL record (rc=1)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "#81: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#81: real rollback releases only demo from the shared sibling"
    assert_eq "True" "$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and isinstance(r.get("target"), str) and "\x00" in r["target"] for r in json.load(open(sys.argv[1]))["records"]))' "$sandbox/manifest/install-manifest.json")" "#81: real rollback keeps the NUL-target record"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#81: real rollback keeps the NUL and shared records"
}

# ---------------------------------------------------------------------------
# 82. Phase 4 preview per-record isolation: an attributed lone-surrogate
#     target (\ud800 JSON escape) crashes the preview (realpath/print
#     UnicodeEncodeError under strict stdout). The preview must isolate
#     it and still preview the shared sibling, mutating nothing. The
#     real side is asserted only for the record-kept outcome, which
#     holds either way (per-record failure persisted, or a crash before
#     the manifest persist leaves the original record in place); its
#     rc/sibling-release summary is environment-dependent (stdout/stderr
#     encoding of the surrogate failure), so it is not pinned here.
# ---------------------------------------------------------------------------
test_phase4_preview_surrogate_target() {
    local sandbox="/tmp/rollback-test-phase4-surrogate"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-BAD\n' > "$sandbox/backups/manual/bad.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/bad\ud800.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/bad.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#82: dry-run surrogate-target preview succeeds (rc=0)"
    assert_contains "unpreviewable record (UnicodeEncodeError)" "$(cat "$sandbox/out.txt")" "#82: dry-run isolates the surrogate target as unpreviewable (UnicodeEncodeError)"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#82: dry-run previews the surrogate record as an attributed per-record failure"
    assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#82: dry-run previews the surrogate record as a partial rollback"
    assert_contains "$sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo" "$(cat "$sandbox/out.txt")" "#82: dry-run still previews the valid shared sibling after the surrogate record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#82: surrogate preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#82: surrogate preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#82: surrogate preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#82: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#82: dry-run leaves the shared file unchanged"

    # Real side: record-kept only (see header) -- no rc or sibling
    # release-summary pin, since persist-vs-crash-before-persist with a
    # surrogate in the failure path is environment-dependent.
    run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' > /dev/null
    assert_eq "True" "$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and isinstance(r.get("target"), str) and "\ud800" in r["target"] for r in json.load(open(sys.argv[1]))["records"]))' "$sandbox/manifest/install-manifest.json")" "#82: real rollback keeps the surrogate-target record (either outcome)"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#82: real rollback keeps both records (either outcome)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "#82: shared file content is untouched either way"
}

# ---------------------------------------------------------------------------
# 83. Phase 4 preview per-record isolation: a lone-surrogate co-owner in
#     an otherwise valid shared record crashes the shared-kept print
#     (join of the remaining owners). The preview must isolate that
#     record (attributed unpreviewable note), still preview its sibling,
#     and mutate nothing, without the fatal corrupt wording.
# ---------------------------------------------------------------------------
test_phase4_preview_surrogate_coowner() {
    local sandbox="/tmp/rollback-test-phase4-surrogate-coowner"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SURROGATE\n' > "$sandbox/backups/manual/surrogate-shared.conf"
    printf 'CUSTOM-SURROGATE\n' > "$sandbox/etc/surrogate-shared.conf"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/surrogate-shared.conf", "component": "demo", "components": ["demo", "\ud800x"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/surrogate-shared.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/surrogate-shared.conf" "$sandbox/surrogate.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#83: dry-run surrogate-co-owner preview succeeds (rc=0)"
    assert_contains "unpreviewable record (UnicodeEncodeError)" "$(cat "$sandbox/out.txt")" "#83: dry-run isolates the surrogate co-owner record as unpreviewable"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#83: dry-run previews the surrogate co-owner record as attributed"
    assert_contains "$sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo" "$(cat "$sandbox/out.txt")" "#83: dry-run still previews the valid shared sibling"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#83: surrogate-co-owner preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#83: surrogate-co-owner preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#83: surrogate-co-owner preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#83: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/surrogate-shared.conf" "$sandbox/surrogate.before" "#83: dry-run leaves the surrogate-shared file unchanged"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#83: dry-run leaves the shared file unchanged"
}

# ---------------------------------------------------------------------------
# 84. Absent-manifest dry-run pin: with no manifest file at all, a
#     dry-run rollback takes the nothing-to-rollback path (rc=0) and
#     creates nothing
# ---------------------------------------------------------------------------
test_phase4_preview_absent_manifest() {
    local sandbox="/tmp/rollback-test-phase4-absent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#84: dry-run rollback with no manifest succeeds (rc=0)"
    assert_contains "Nothing to rollback automatically" "$(cat "$sandbox/out.txt")" "#84: absent-manifest dry-run reports nothing to roll back"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#84: absent manifest is not reported as corrupt"
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then
        ok
    else
        fail "#84: absent-manifest dry-run creates no manifest"
    fi
}

# ---------------------------------------------------------------------------
# 85. Phase 4 non-object service preview: a malformed (non-dict) service
#     entry is previewed as a per-record service failure (counted, kept,
#     partial rollback) -- not fatal-before-modifying -- while a valid
#     shared sibling still previews; the real rollback fails (rc=1),
#     keeps the malformed service entry, and still releases the sibling
# ---------------------------------------------------------------------------
test_phase4_preview_nondict_service() {
    local sandbox="/tmp/rollback-test-phase4-nondict-service"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": ["bogus-service"], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#85: dry-run non-object service preview succeeds (rc=0)"
    assert_contains "malformed service entry (not an object) would fail a real rollback (service failure counted, malformed service record kept)" "$(cat "$sandbox/out.txt")" "#85: dry-run previews the non-object service as a counted, kept service failure"
    assert_contains "valid services and sibling records may still be processed and persisted (partial rollback)" "$(cat "$sandbox/out.txt")" "#85: dry-run previews the non-object service as partial, not fatal"
    assert_contains "$sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo" "$(cat "$sandbox/out.txt")" "#85: dry-run still previews the valid shared sibling"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#85: non-object service preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#85: non-object service preview does not use the fatal corrupt wording"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#85: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#85: dry-run leaves the shared file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#85: real rollback fails on the non-object service (rc=1)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "#85: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#85: real rollback still releases demo from the shared sibling"
    assert_eq '["bogus-service"]' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["services"]))' "$sandbox/manifest/install-manifest.json")" "#85: real rollback keeps the malformed service entry"
}

# ---------------------------------------------------------------------------
# 86. Phase 4 preview handler attribution mirrors the owners gate: a
#     valid multi-owner record whose legacy component is "audio" but
#     whose requester is the non-first owner "power" (NUL-byte target,
#     rollback "power") must preview as an attributed unpreviewable
#     per-record failure -- not "is not attributed to power" -- like
#     the real rollback (rc=1, record kept with owners intact), while
#     the valid shared sibling still previews and releases normally.
# ---------------------------------------------------------------------------
test_phase4_preview_nul_nonfirst_owner() {
    local sandbox="/tmp/rollback-test-phase4-nul-nonfirst-owner"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-BAD\n' > "$sandbox/backups/manual/bad.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/bad\x00.conf", "component": "audio", "components": ["audio", "power"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/bad.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "power"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#86: dry-run non-first-owner NUL preview succeeds (rc=0)"
    assert_contains "unpreviewable record (ValueError)" "$(cat "$sandbox/out.txt")" "#86: dry-run isolates the NUL target as unpreviewable (ValueError)"
    assert_contains "attributed to power: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#86: dry-run previews the NUL record as attributed to the non-first owner power"
    assert_not_contains "is not attributed to power" "$(cat "$sandbox/out.txt")" "#86: dry-run does not misclassify the non-first-owner record as unattributed"
    assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#86: dry-run previews the NUL record as a partial rollback"
    assert_contains "$sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing power" "$(cat "$sandbox/out.txt")" "#86: dry-run still previews the valid shared sibling after the NUL record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#86: non-first-owner NUL preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#86: non-first-owner NUL preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#86: non-first-owner NUL preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#86: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#86: dry-run leaves the shared file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "1" "$rc" "#86: real rollback fails on the NUL record (rc=1)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "#86: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#86: real rollback releases only power from the shared sibling"
    assert_eq '["audio", "power"]' "$(python3 -c 'import json,sys; print(json.dumps(next(r["components"] for r in json.load(open(sys.argv[1]))["records"] if isinstance(r, dict) and isinstance(r.get("target"), str) and "\x00" in r["target"])))' "$sandbox/manifest/install-manifest.json")" "#86: real rollback keeps the NUL record with owners intact"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#86: real rollback keeps the NUL and shared records"
}

# ---------------------------------------------------------------------------
# 87. Phase 4 preview owners gate (reverse direction): a valid record
#     whose legacy component is "power" but whose components list only
#     ["audio"] is not attributed to a "power" rollback -- the dry-run
#     prints no attributed note for it (gate-silent), and the real
#     rollback leaves it untouched while releasing the sibling.
# ---------------------------------------------------------------------------
test_phase4_preview_legacy_component_not_owner() {
    local sandbox="/tmp/rollback-test-phase4-legacy-not-owner"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-REVERSE\n' > "$sandbox/backups/manual/reverse.conf"
    printf 'CUSTOM-REVERSE\n' > "$sandbox/etc/reverse.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/reverse.conf", "component": "power", "components": ["audio"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/reverse.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "power"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$sandbox/etc/reverse.conf" "$sandbox/reverse.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#87: dry-run legacy-component-not-owner preview succeeds (rc=0)"
    assert_not_contains "$sandbox/etc/reverse.conf" "$(cat "$sandbox/out.txt")" "#87: dry-run prints no note for the record whose owners do not include power"
    assert_not_contains "attributed to power" "$(cat "$sandbox/out.txt")" "#87: dry-run prints no attributed note for the legacy-component-not-owner record"
    assert_contains "$sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing power" "$(cat "$sandbox/out.txt")" "#87: dry-run still previews the valid shared sibling"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#87: legacy-component-not-owner preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#87: legacy-component-not-owner preview does not use the fatal corrupt wording"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#87: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/reverse.conf" "$sandbox/reverse.before" "#87: dry-run leaves the reverse file unchanged"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#87: dry-run leaves the shared file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#87: real rollback succeeds (rc=0)"
    assert_eq '["audio"]|power|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/reverse.conf")" "#87: real rollback keeps the legacy-component-not-owner record untouched"
    assert_eq "CUSTOM-REVERSE" "$(cat "$sandbox/etc/reverse.conf")" "#87: real rollback leaves the reverse file untouched"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#87: real rollback releases power from the shared sibling"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#87: real rollback keeps both records"
}

manifest_tmp_leftover_count() {
    # $1=sandbox; prints the count of leftover manifest temp files
    find "$1/manifest" \( -name '.install-manifest-*' -o -name '*.tmp*' \) 2> /dev/null | wc -l | tr -d ' '
}

# ---------------------------------------------------------------------------
# 88. Phase 5 service/group writer global validation: a malformed
#     "components" anywhere, or a non-object record anywhere, aborts
#     manifest_add_service / manifest_add_group byte-preserving (these
#     writers have no single file target to scope to, unlike Phase 1);
#     a valid manifest still records service and group state
# ---------------------------------------------------------------------------
test_phase5_service_group_global_validation() {
    local sandbox="/tmp/rollback-test-phase5-svcgrp-validation"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  is-enabled|is-active) exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"

    # Malformed components anywhere in records.
    printf '{"version":"2.0","records":[{"target":"%s/etc/demo.conf","component":"audio","components":"power","was_existing":true,"backup_path":""}],"services":[],"groups":[]}' \
        "$sandbox" > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "global validation: manifest_add_service must abort on malformed components (rc=$rc)"; fi
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "global validation: malformed components reported by manifest_add_service"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "global validation: manifest byte-identical after manifest_add_service abort"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "global validation: manifest_add_group must abort on malformed components (rc=$rc)"; fi
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "global validation: malformed components reported by manifest_add_group"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "global validation: manifest byte-identical after manifest_add_group abort"

    # Non-object record anywhere in records.
    printf '{"version":"2.0","records":["bogus"],"services":[],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "global validation: manifest_add_service must abort on a non-object record (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "global validation: manifest byte-identical after manifest_add_service non-object abort"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "global validation: manifest_add_group must abort on a non-object record (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "global validation: manifest byte-identical after manifest_add_group non-object abort"

    # Valid manifest (with a well-formed record) still records both.
    printf '{"version":"2.0","records":[{"target":"%s/etc/demo.conf","component":"audio","components":["audio"],"was_existing":true,"backup_path":""}],"services":[],"groups":[]}' \
        "$sandbox" > "$sandbox/manifest/install-manifest.json"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "0" "$rc" "global validation: valid manifest still records the service"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "global validation: service record written on valid manifest"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "global validation: valid manifest still records the group"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "global validation: group record written on valid manifest"
}

# ---------------------------------------------------------------------------
# 89. Phase 5 duplicate-target grouping in rollback (well-formed only):
#     first baseline wins, owners union; malformed-involved sets stay
#     ungrouped with the existing per-record semantics
# ---------------------------------------------------------------------------
test_phase5_duplicate_target_grouping_rollback() {
    local sandbox="/tmp/rollback-test-phase5-dupgroup-existing"
    local target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": first, "installed_at": "2024-01-01 00:00:00"},
    {"target": target, "component": "power", "components": ["power"], "was_existing": True, "backup_path": second, "installed_at": "2024-02-02 00:00:00"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "2" "$(manifest_record_count "$sandbox")" "dup grouping existing: two records seeded"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "dup grouping existing: audio rollback succeeds"
    assert_eq "CUSTOM" "$(cat "$target")" "dup grouping existing: file kept unchanged after audio release"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "dup grouping existing: merged owners released to [power]"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "dup grouping existing: duplicates collapsed to one persisted record"
    assert_eq "$sandbox/backups/first/shared.conf" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "dup grouping existing: first baseline backup_path kept"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "dup grouping existing: first baseline installed_at kept"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "dup grouping existing: power rollback succeeds as last owner"
    assert_eq "FIRST" "$(cat "$target")" "dup grouping existing: last owner restores FIRST baseline, not SECOND"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "dup grouping existing: record dropped after last owner"

    # Newly-created duplicate target: first release keeps, second removes.
    sandbox="/tmp/rollback-test-phase5-dupgroup-new"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": False, "backup_path": ""},
    {"target": target, "component": "power", "components": ["power"], "was_existing": False, "backup_path": ""},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "dup grouping new: audio rollback succeeds"
    assert_eq "CUSTOM" "$(cat "$target")" "dup grouping new: file kept after first release"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "dup grouping new: merged owners released to [power]"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "dup grouping new: power rollback succeeds as last owner"
    if [ ! -e "$target" ]; then ok; else fail "dup grouping new: last owner removes the created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "dup grouping new: record dropped after last owner"

    # Legacy duplicates on a shared WP target: merged record has no
    # "components" key, so Phase 3 materialization still applies (the
    # second original duplicate is counterpart evidence in the snapshot).
    sandbox="/tmp/rollback-test-phase5-dupgroup-legacy-wp"
    target="$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/wireplumber/wireplumber.conf.d" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "was_existing": True, "backup_path": first, "installed_at": "2024-01-01 00:00:00"},
    {"target": target, "component": "power", "was_existing": True, "backup_path": second, "installed_at": "2024-02-02 00:00:00"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "dup grouping legacy WP: audio rollback succeeds with materialization"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "dup grouping legacy WP: materialization still applies on merged legacy record"
    assert_file_unchanged "$target" "$sandbox/shared.before" "dup grouping legacy WP: file kept byte-identical after audio release"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "dup grouping legacy WP: merged owners released to [power]"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "dup grouping legacy WP: duplicates collapsed to one persisted record"
    assert_eq "$sandbox/backups/first/shared.conf" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "dup grouping legacy WP: first baseline backup_path kept"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "dup grouping legacy WP: power rollback succeeds as last owner"
    assert_eq "FIRST" "$(cat "$target")" "dup grouping legacy WP: last owner restores FIRST baseline, not SECOND"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "dup grouping legacy WP: record dropped after last owner"

    # Malformed-involved duplicate set: left ungrouped. The attributed
    # (power) rollback fails isolated with both records kept and no
    # crash; a later audio rollback still processes the first record
    # independently (restores FIRST, drops only that record).
    sandbox="/tmp/rollback-test-phase5-dupgroup-malformed"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": first},
    {"target": target, "component": "power", "components": "power", "was_existing": True, "backup_path": second},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "1" "$rc" "dup grouping malformed: attributed power rollback fails (rc=1)"
    assert_not_contains "Traceback" "$(cat "$sandbox/out.txt")" "dup grouping malformed: no crash traceback"
    assert_eq "CUSTOM" "$(cat "$target")" "dup grouping malformed: file left intact"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "dup grouping malformed: both records kept ungrouped"
    assert_eq '"power"' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["records"][1]["components"]))' "$sandbox/manifest/install-manifest.json")" "dup grouping malformed: malformed record kept unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "dup grouping malformed: audio rollback processes the first record independently"
    assert_eq "FIRST" "$(cat "$target")" "dup grouping malformed: first record restores FIRST independently (ungrouped)"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "dup grouping malformed: only the malformed record remains"
    assert_eq '"power"|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "dup grouping malformed: malformed record kept after audio rollback"
}

# ---------------------------------------------------------------------------
# 90. Phase 5 unique manifest temp names: no leftover temp files in the
#     manifest directory after successful writes or abort writes across
#     manifest_add_entry, manifest_add_service, manifest_add_group and
#     the rollback persist
# ---------------------------------------------------------------------------
test_phase5_unique_tmp_no_leftovers() {
    local sandbox="/tmp/rollback-test-phase5-tmp"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  is-enabled|is-active) exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after manifest_add_entry success"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    '
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after manifest_add_service success"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    '
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after manifest_add_group success"

    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "unique tmp: rollback persist still restores the original"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after rollback persist success"

    # Abort writes: corrupt manifest must leave no temp behind either.
    printf '{invalid json\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unique tmp: manifest_add_entry abort expected (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "unique tmp: manifest byte-identical after manifest_add_entry abort"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after manifest_add_entry abort"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unique tmp: manifest_add_service abort expected (rc=$rc)"; fi
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after manifest_add_service abort"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unique tmp: manifest_add_group abort expected (rc=$rc)"; fi
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after manifest_add_group abort"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unique tmp: rollback abort expected on corrupt manifest (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "unique tmp: manifest byte-identical after rollback abort"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after rollback abort"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        remove_group_membership "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unique tmp: remove_group_membership abort expected on corrupt manifest (rc=$rc)"; fi
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique tmp: no leftover after remove_group_membership abort"
}

# ---------------------------------------------------------------------------
# 91. Phase 5 rollback "all" after a partial (non-last) release, and a
#     repeated rollback of the already-released component in between
#     (rc=0 no-match warning, file and owners unchanged)
# ---------------------------------------------------------------------------
test_phase5_rollback_all_after_partial_and_repeat() {
    local sandbox="/tmp/rollback-test-phase5-all-after-partial"
    local target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-P" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "CUSTOM-P" "$(cat "$target")" "all-after-partial existing: file kept after partial release"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "all-after-partial existing: owners after partial release"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "repeat after release existing: repeat rollback succeeds as no-op (rc=0)"
    assert_contains "no manifest records matched component audio" "$(cat "$sandbox/out.txt")" "repeat after release existing: no-match warning is reported"
    assert_eq "CUSTOM-P" "$(cat "$target")" "repeat after release existing: file unchanged by repeat rollback"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "repeat after release existing: owners unchanged by repeat rollback"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "all-after-partial existing: rollback all succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "all-after-partial existing: original restored once by rollback all"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "all-after-partial existing: record dropped by rollback all"

    # Newly-created variant: repeat is a no-op, rollback all removes once.
    sandbox="/tmp/rollback-test-phase5-all-after-partial-new"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-P" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM-P" "$(cat "$target")" "all-after-partial new: file kept after partial release"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "all-after-partial new: owners after partial release"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "repeat after release new: repeat rollback succeeds as no-op (rc=0)"
    assert_contains "no manifest records matched component power" "$(cat "$sandbox/out.txt")" "repeat after release new: no-match warning is reported"
    assert_eq "CUSTOM-P" "$(cat "$target")" "repeat after release new: file unchanged by repeat rollback"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "repeat after release new: owners unchanged by repeat rollback"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "all-after-partial new: rollback all succeeds"
    if [ ! -e "$target" ]; then ok; else fail "all-after-partial new: created file removed once by rollback all"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "all-after-partial new: record dropped by rollback all"
}

# ---------------------------------------------------------------------------
# 92. Phase 5 rollback "all" with a malformed sibling: valid records are
#     still completed and persisted, the malformed (attributed to all)
#     record fails rc=1 and is kept
# ---------------------------------------------------------------------------
test_phase5_rollback_all_malformed_sibling() {
    local sandbox="/tmp/rollback-test-phase5-all-malformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-A\n' > "$sandbox/backups/manual/a.conf"
    printf 'CUSTOM-A\n' > "$sandbox/etc/a.conf"
    printf 'ORIGINAL-B\n' > "$sandbox/backups/manual/b.conf"
    printf 'CUSTOM-B\n' > "$sandbox/etc/b.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/a.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/a.conf"},
    {"target": f"{sandbox}/etc/b.conf", "component": "demo", "components": [123], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/b.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "1" "$rc" "all-malformed: rollback all fails on the malformed sibling (rc=1)"
    assert_contains "components is not a list" "$(cat "$sandbox/out.txt")" "all-malformed: malformed components are reported"
    assert_not_contains "Traceback" "$(cat "$sandbox/out.txt")" "all-malformed: no crash traceback"
    assert_eq "ORIGINAL-A" "$(cat "$sandbox/etc/a.conf")" "all-malformed: valid sibling still restored by rollback all"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/a.conf")" "all-malformed: valid sibling record persisted as dropped"
    assert_eq "CUSTOM-B" "$(cat "$sandbox/etc/b.conf")" "all-malformed: malformed file left intact"
    assert_eq "[123]|demo|True" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/b.conf")" "all-malformed: malformed record kept for retry"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "all-malformed: only the malformed record remains"
}

# ---------------------------------------------------------------------------
# 93. Phase 5 repair-then-retry tail (#35-style fixture, additive case):
#     malformed attributed record kept on rc=1, components repaired in
#     the manifest, retry succeeds and drops the record
# ---------------------------------------------------------------------------
test_phase5_malformed_repair_retry() {
    local sandbox="/tmp/rollback-test-phase5-repair-retry"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-A\n' > "$sandbox/backups/manual/a.conf"
    printf 'CUSTOM-A\n' > "$sandbox/etc/a.conf"
    printf 'ORIGINAL-B\n' > "$sandbox/backups/manual/b.conf"
    printf 'CUSTOM-B\n' > "$sandbox/etc/b.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/a.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/a.conf"},
    {"target": f"{sandbox}/etc/b.conf", "component": "demo", "components": [123], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/b.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "repair-retry: first rollback fails on malformed components (rc=1)"
    assert_eq "ORIGINAL-A" "$(cat "$sandbox/etc/a.conf")" "repair-retry: valid sibling restored on first rollback"
    assert_eq "CUSTOM-B" "$(cat "$sandbox/etc/b.conf")" "repair-retry: malformed file intact on first rollback"
    assert_eq "[123]|demo|True" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/b.conf")" "repair-retry: malformed record kept before repair"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"].endswith("/b.conf"):
        r["components"] = ["demo"]
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "repair-retry: retry succeeds after repairing components (rc=0)"
    assert_eq "ORIGINAL-B" "$(cat "$sandbox/etc/b.conf")" "repair-retry: repaired record restores its original on retry"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/b.conf")" "repair-retry: repaired record dropped on retry"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "repair-retry: no records remain after retry"
}

# ---------------------------------------------------------------------------
# 94. Phase 5 mixed mid-sequence: one run releases a shared file (kept
#     for the other owner, persisted) while a private file with a missing
#     backup fails (kept, rc=1); restoring the backup lets a retry
#     process only the private record
# ---------------------------------------------------------------------------
test_phase5_mixed_shared_release_private_missing_backup() {
    local sandbox="/tmp/rollback-test-phase5-mixed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'CUSTOM-PRIVATE\n' > "$sandbox/etc/private.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/shared.conf", "component": "demo", "components": ["demo", "other"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
    {"target": f"{sandbox}/etc/private.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/missing-private.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "mixed: first run fails on the private missing backup (rc=1)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "mixed: shared file kept in place on first run"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "mixed: shared release persisted on first run"
    assert_eq "CUSTOM-PRIVATE" "$(cat "$sandbox/etc/private.conf")" "mixed: private file left intact on first run"
    assert_eq '["demo"]|demo|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/private.conf")" "mixed: private record kept on first run"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "mixed: both records remain after first run"

    printf 'ORIGINAL-PRIVATE\n' > "$sandbox/backups/manual/missing-private.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "mixed: retry succeeds once the private backup is restored (rc=0)"
    assert_eq "ORIGINAL-PRIVATE" "$(cat "$sandbox/etc/private.conf")" "mixed: private file restored on retry"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/private.conf")" "mixed: private record dropped on retry"
    assert_not_contains "Processing rollback for: $sandbox/etc/shared.conf" "$(cat "$sandbox/out.txt")" "mixed: retry processes only the private record"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "mixed: shared file still kept for the other owner after retry"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "mixed: shared record unchanged by retry"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "mixed: only the shared record remains after retry"
}

# ---------------------------------------------------------------------------
# 95. Phase 5 installed_at preservation (raw JSON asserts): a co-owner
#     append and a Phase 3 materialization both preserve the seeded
#     installed_at byte-value (and its baseline backup_path)
# ---------------------------------------------------------------------------
test_phase5_installed_at_preservation() {
    local sandbox="/tmp/rollback-test-phase5-installedat-append"
    local target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM\n' > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/shared.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "installed_at": "2023-05-06 07:08:09"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "2023-05-06 07:08:09" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["installed_at"])' "$sandbox/manifest/install-manifest.json")" "installed_at append: seeded value as written (raw JSON)"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "installed_at append: co-owner appended"
    assert_eq "2023-05-06 07:08:09" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["installed_at"])' "$sandbox/manifest/install-manifest.json")" "installed_at append: value preserved byte-for-byte (raw JSON)"
    assert_eq "$sandbox/backups/manual/shared.conf" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")" "installed_at append: baseline backup_path preserved (raw JSON)"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "installed_at append: release keeps the remaining owner"
    assert_eq "2023-05-06 07:08:09" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["installed_at"])' "$sandbox/manifest/install-manifest.json")" "installed_at append: value preserved through release (raw JSON)"

    # Materialization on a legacy shared record preserves it too.
    sandbox="/tmp/rollback-test-phase5-installedat-materialize"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    assert_eq "2024-01-01 00:00:00" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["installed_at"])' "$sandbox/manifest/install-manifest.json")" "installed_at materialize: seeded value as written (raw JSON)"

    local rc
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "installed_at materialize: audio rollback succeeds with materialization"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "installed_at materialize: counterpart persisted after release"
    assert_eq "2024-01-01 00:00:00" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"][0]; print(r["installed_at"])' "$sandbox/manifest/install-manifest.json")" "installed_at materialize: value preserved byte-for-byte (raw JSON)"
}

# ---------------------------------------------------------------------------
# 96. Phase 5 manifest mode preservation: mkstemp creates 0600, but the
#     replaced manifest must keep its pre-existing mode (0644 for a fresh
#     skeleton) so plain unprivileged readers (manifest_has_target) work
# ---------------------------------------------------------------------------
test_phase5_manifest_mode_preservation() {
    local sandbox="/tmp/rollback-test-phase5-mode"
    local target
    local rc=0
    local nobody_out=""
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  is-enabled|is-active) exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"

    # (a) Fresh manifest via manifest_add_entry (through the aware backup).
    run_sandboxed "$sandbox" '
        umask 022
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    assert_eq "644" "$(stat -c %a "$sandbox/manifest/install-manifest.json")" "mode preservation fresh: manifest_add_entry on absent manifest creates mode 0644"

    # Optional unprivileged read of the fresh 0644 manifest as nobody.
    if id nobody > /dev/null 2>&1; then
        chmod o+x "$sandbox" "$sandbox/manifest"
        rc=0
        set +e
        nobody_out="$(sudo -u nobody env CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" LOG_FILE="$sandbox/nobody.log" bash -c 'source "$1/lib/backup.sh"; manifest_has_target "$2"' _ "$REPO_ROOT" "$sandbox/etc/demo.conf" 2>&1)" || rc=$?
        set -e
        assert_eq "" "$nobody_out" "mode preservation: nobody manifest_has_target emits no corrupt-manifest error"
        assert_eq "0" "$rc" "mode preservation: unprivileged nobody manifest_has_target on fresh 0644 manifest returns 0"
    else
        echo "skip: nobody user absent, unprivileged manifest read not checked"
    fi

    # (b) Pre-existing 0640 manifest survives manifest_add_entry.
    chmod 640 "$sandbox/manifest/install-manifest.json"
    assert_eq "640" "$(stat -c %a "$sandbox/manifest/install-manifest.json")" "mode preservation 640 seed: chmod applied before add_entry"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "other" "1" ""
    '
    assert_eq "640" "$(stat -c %a "$sandbox/manifest/install-manifest.json")" "mode preservation: manifest_add_entry preserves pre-existing mode 0640"

    # (c) Pre-existing 0640 manifest survives manifest_add_service.
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    '
    assert_eq "640" "$(stat -c %a "$sandbox/manifest/install-manifest.json")" "mode preservation: manifest_add_service preserves pre-existing mode 0640"

    # (d) Pre-existing 0640 manifest survives the rollback persist.
    sandbox="/tmp/rollback-test-phase5-mode-rollback"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/manual/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/shared.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [
    {"target": target, "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": backup},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    chmod 640 "$sandbox/manifest/install-manifest.json"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "mode preservation rollback: rollback succeeds on 0640 manifest"
    assert_eq "FIRST" "$(cat "$target")" "mode preservation rollback: sole-owner rollback restores the backup"
    assert_eq "640" "$(stat -c %a "$sandbox/manifest/install-manifest.json")" "mode preservation: rollback persist preserves pre-existing mode 0640"
}

# ---------------------------------------------------------------------------
# 97. Phase 5 preview duplicate grouping mirrors the real rollback:
#     well-formed component duplicates preview as a shared KEPT note,
#     legacy shared duplicates preview as materialized-kept, and a
#     backup_path=123 duplicate stays ungrouped (attributed failure on
#     both the preview and the real side)
# ---------------------------------------------------------------------------
test_phase5_preview_duplicate_grouping() {
    local sandbox="/tmp/rollback-test-phase5-preview-dupgroup"
    local target="$sandbox/etc/shared.conf"
    local rc
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": first, "installed_at": "2024-01-01 00:00:00"},
    {"target": target, "component": "power", "components": ["power"], "was_existing": True, "backup_path": second, "installed_at": "2024-02-02 00:00:00"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "preview dup grouping: first-owner dry rollback succeeds"
    assert_contains "would be KEPT for other owners (power)" "$(cat "$sandbox/out.txt")" "preview dup grouping: well-formed duplicates preview as shared KEPT for power"
    assert_file_unchanged "$target" "$sandbox/shared.before" "preview dup grouping: dry run leaves file byte-identical"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "preview dup grouping: dry run leaves manifest byte-identical"

    # Legacy duplicates on a shared WP target preview as materialized-kept.
    sandbox="/tmp/rollback-test-phase5-preview-dupgroup-legacy-wp"
    target="$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc/wireplumber/wireplumber.conf.d" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "was_existing": True, "backup_path": first, "installed_at": "2024-01-01 00:00:00"},
    {"target": target, "component": "power", "was_existing": True, "backup_path": second, "installed_at": "2024-02-02 00:00:00"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt" "1")"
    assert_eq "0" "$rc" "preview dup grouping legacy WP: dry audio rollback succeeds"
    assert_contains "would be KEPT via materialized co-owner power" "$(cat "$sandbox/out.txt")" "preview dup grouping legacy WP: duplicates preview as materialized-kept for power"
    assert_file_unchanged "$target" "$sandbox/shared.before" "preview dup grouping legacy WP: dry run leaves file byte-identical"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "preview dup grouping legacy WP: dry run leaves manifest byte-identical"

    # Malformed backup_path in the second duplicate: the set stays
    # ungrouped, so the preview shows the attributed failure and the
    # real rollback fails rc=1 with both records kept.
    sandbox="/tmp/rollback-test-phase5-preview-dupgroup-badbp"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": first},
    {"target": target, "component": "power", "components": ["power"], "was_existing": True, "backup_path": 123},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "preview dup grouping bad backup_path: dry power rollback succeeds as a preview"
    assert_contains "(backup_path is not a string) attributed to power" "$(cat "$sandbox/out.txt")" "preview dup grouping bad backup_path: dry run previews the attributed backup_path failure"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "preview dup grouping bad backup_path: dry run does not preview a grouped KEPT release"
    assert_file_unchanged "$target" "$sandbox/shared.before" "preview dup grouping bad backup_path: dry run leaves file byte-identical"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "preview dup grouping bad backup_path: dry run leaves manifest byte-identical"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "1" "$rc" "preview dup grouping bad backup_path: real power rollback fails rc=1"
    assert_contains "backup_path is not a string" "$(cat "$sandbox/out.txt")" "preview dup grouping bad backup_path: real rollback reports the backup_path type failure"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "preview dup grouping bad backup_path: real rollback does not release as a grouped shared file"
    assert_eq "CUSTOM" "$(cat "$target")" "preview dup grouping bad backup_path: real rollback leaves file intact"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "preview dup grouping bad backup_path: real rollback keeps both records ungrouped"
}

# ---------------------------------------------------------------------------
# 98. Phase 5 grouping of generic (non-shared) legacy duplicates: the
#     union representation keeps both owners, so either owner's
#     rollback releases only itself (last owner restores the FIRST
#     baseline), and an unrelated-component rollback persist-collapses
#     the duplicates without losing owners
# ---------------------------------------------------------------------------
seed_phase5_generic_legacy_dups() {
    # $1=sandbox $2=target $3=first-backup $4=second-backup
    sudo python3 - "$1/manifest/install-manifest.json" "$2" "$3" "$4" << 'EOF'
import json, sys
mp, target, first, second = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "was_existing": True, "backup_path": first, "installed_at": "2024-01-01 00:00:00"},
    {"target": target, "component": "power", "was_existing": True, "backup_path": second, "installed_at": "2024-02-02 00:00:00"},
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
}

test_phase5_duplicate_grouping_legacy_nonshared() {
    local sandbox="/tmp/rollback-test-phase5-legacy-nonshared-audio-first"
    local target="$sandbox/etc/shared.conf"
    local rc
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"
    seed_phase5_generic_legacy_dups "$sandbox" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "legacy nonshared audio-first: two legacy records seeded"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "legacy nonshared audio-first: audio rollback succeeds"
    assert_eq "CUSTOM" "$(cat "$target")" "legacy nonshared audio-first: file kept after audio release"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "legacy nonshared audio-first: persisted components contains power"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "legacy nonshared audio-first: duplicates collapsed to one record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "legacy nonshared audio-first: power rollback succeeds as last owner"
    assert_eq "FIRST" "$(cat "$target")" "legacy nonshared audio-first: last owner restores FIRST baseline"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "legacy nonshared audio-first: record dropped after last owner"

    # Reverse order: power releases first and keeps audio.
    sandbox="/tmp/rollback-test-phase5-legacy-nonshared-power-first"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"
    seed_phase5_generic_legacy_dups "$sandbox" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "legacy nonshared power-first: power rollback succeeds"
    assert_eq "CUSTOM" "$(cat "$target")" "legacy nonshared power-first: file kept after power release"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "legacy nonshared power-first: persisted owners kept as [audio]"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "legacy nonshared power-first: audio rollback succeeds as last owner"
    assert_eq "FIRST" "$(cat "$target")" "legacy nonshared power-first: last owner restores FIRST baseline"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "legacy nonshared power-first: record dropped after last owner"

    # Unrelated-component rollback: persist-collapse retains BOTH owners.
    sandbox="/tmp/rollback-test-phase5-legacy-nonshared-unrelated"
    target="$sandbox/etc/shared.conf"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups/first" "$sandbox/backups/second" "$sandbox/manifest"
    echo "FIRST" > "$sandbox/backups/first/shared.conf"
    echo "SECOND" > "$sandbox/backups/second/shared.conf"
    echo "CUSTOM" > "$target"
    seed_phase5_generic_legacy_dups "$sandbox" "$target" "$sandbox/backups/first/shared.conf" "$sandbox/backups/second/shared.conf"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "other"
    ')"
    assert_eq "0" "$rc" "legacy nonshared unrelated: unrelated rollback succeeds with no match"
    assert_file_unchanged "$target" "$sandbox/shared.before" "legacy nonshared unrelated: file kept byte-identical"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "legacy nonshared unrelated: duplicates persist-collapsed to one record"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "legacy nonshared unrelated: both owners retained in components"
    assert_eq '["audio", "power"]' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["records"][0]["components"]))' "$sandbox/manifest/install-manifest.json")" "legacy nonshared unrelated: raw JSON components retains both owners"
}

# ---------------------------------------------------------------------------
# 99. user-scoped records (#48): a record with user=alice rolls back a
#     target under /home/alice/ (recorded by the aware writer with the
#     user field); a user=bob record for the same home, and a no-user
#     (system) record for /home/alice/, stay out of scope and kept;
#     a user=root record rolls back under /root/
# ---------------------------------------------------------------------------
test_user_scoped_records() {
    # Hermeticity guard: a pre-existing /home/alice with non-test
    # content is a real home on this host — refuse to run case 99
    # against it rather than risk clobbering personal files.
    if alice_home_has_non_test_content; then
        fail "refusing to run case 99: /home/alice has non-test content"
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
# 100. malformed user (#48): writers refuse an invalid user argument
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
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry-run malformed user: validator warns"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run malformed user: manifest untouched"
}

# ---------------------------------------------------------------------------
# 101. force refresh of a user-scoped record WITHOUT a user argument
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
# 102. production default prefix: /var/lib/alsa/ is in lib/backup.sh's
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
        echo "SKIP: case 102: $target exists without the $marker test marker; leaving the real file untouched"
        ok
        return 0
    fi
    if [ ! -d /var/lib/alsa ]; then
        TEST_CREATED_ALSA_DIR=1
    fi
    if ! sudo mkdir -p /var/lib/alsa 2> /dev/null; then
        echo "SKIP: case 102: /var/lib/alsa is not writable even via sudo"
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
# 103. pw_dir home vs fallback home: carol's pw_dir is /var/home/carol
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
        echo "SKIP: case 103 carol: $target already exists"
        ok
    elif [ "$(id -u)" != "0" ]; then
        echo "SKIP: case 103 carol: not running as root (useradd unavailable to the suite)"
        ok
    elif id carol > /dev/null 2>&1; then
        if [ "$(getent passwd carol | cut -d: -f6)" = "/var/home/carol" ]; then
            carol_proceed=1
        else
            echo "SKIP: case 103 carol: pre-existing carol home is not /var/home/carol"
            ok
        fi
    elif ! command -v useradd > /dev/null 2>&1; then
        echo "SKIP: case 103 carol: useradd unavailable"
        ok
    elif useradd -M -d /var/home/carol carol 2> /dev/null; then
        TEST_CREATED_CAROL=1
        carol_proceed=1
    else
        echo "SKIP: case 103 carol: useradd failed"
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
        echo "SKIP: case 103 ghost999: not running as root"
        ok
    elif id ghost999 > /dev/null 2>&1; then
        echo "SKIP: case 103 ghost999: account unexpectedly exists (fallback untestable)"
        ok
    elif [ -e "$target" ]; then
        echo "SKIP: case 103 ghost999: $target already exists"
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
# 104. malformed-user extensions: manifest_has_target rc=2 readers, a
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
        echo "SKIP: case 104 a-1: not running as root"
        ok
    elif [ -e "$atarget" ]; then
        echo "SKIP: case 104 a-1: $atarget already exists"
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
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry validator scoping: same-component malformed user warns"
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
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry validator scoping: shared record attributable via components warns for demo"
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: shared preview leaves the good target unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: shared preview leaves the manifest unchanged"

    # Dry-run manifest_add_entry scope snippet mirrors the scoped
    # real-writer validation: malformed "components" on an unrelated
    # record must not mask a scope failure for the target being
    # added (dry rc=1 SCOPE_FAIL, like the real writer), while a
    # non-object record anywhere is INDETERMINATE (rc=0 with the
    # skipped-scope warning; the real run aborts).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "other.conf"), "component": "power", "components": "bogus", "was_existing": True, "backup_path": ""},
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "1" "$rc" "dry scope snippet scoping: other-target malformed components does not mask SCOPE_FAIL (dry rc=1)"
    assert_contains "target is outside the effective user's home" "$(cat "$sandbox/out.txt")" "dry scope snippet scoping: SCOPE_FAIL warning reported"
    if grep -qF "scope check skipped" "$sandbox/out.txt"; then fail "dry scope snippet scoping: other-target malformed components does not warn scope-check-skipped"; else ok; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry scope snippet scoping: manifest untouched by the dry SCOPE_FAIL"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    "bogus-non-object",
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "dry scope snippet non-object: preview stays rc=0 with a non-object record"
    assert_contains "scope check skipped" "$(cat "$sandbox/out.txt")" "dry scope snippet non-object: skipped-scope warning reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry scope snippet non-object: manifest untouched by the preview"

    # manifest_recorded_backup_path mirrors manifest_has_target
    # scoping: "components" is validated only for the queried target
    # (unrelated malformed components still returns the recorded
    # path), while a non-object record anywhere is rc=2 corrupt.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
backup = os.path.join(root, "backups", "manual", "demo.conf")
records = [
    {"target": os.path.join(root, "etc", "other.conf"), "component": "power", "components": "bogus", "was_existing": True, "backup_path": ""},
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup_path "$2/etc/demo.conf"
    ')"
    assert_eq "0" "$rc" "recorded path scoping: rc=0 despite unrelated malformed components"
    assert_contains "$sandbox/backups/manual/demo.conf" "$(cat "$sandbox/out.txt")" "recorded path scoping: recorded backup path returned despite unrelated malformed components"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
backup = os.path.join(root, "backups", "manual", "demo.conf")
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": "bogus", "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup_path "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "recorded path scoping: rc=2 on malformed components for the queried target"
    assert_contains '"components" is not a list of non-empty strings' "$(cat "$sandbox/out.txt")" "recorded path scoping: queried-target malformed components reported corrupt"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
backup = os.path.join(root, "backups", "manual", "demo.conf")
records = [
    123,
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup_path "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "recorded path scoping: rc=2 on a non-object record anywhere"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "recorded path scoping: non-object record reported corrupt"
}

# ---------------------------------------------------------------------------
# 105. user re-scope transitions, shared-by-user records, and user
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
test_scoped_components_validation
test_nondict_record_corrupt_writers
test_register_dependency_if_tracked
test_graphics_real_skip_unrelated_malformed
test_graphics_real_corrupt_for_target_preflight
test_graphics_real_untracked_correct_unclaimed
test_graphics_real_deploy_branch
test_graphics_real_transient_write_failure_retry
test_graphics_real_uninstall_failure_keeps_files
test_graphics_real_uninstall_success
test_audio_deploy_wireplumber_failure
test_shared_target_drift_guard
test_graphics_real_uninstall_retry_partial_failure
test_graphics_real_uninstall_missing_lib
test_graphics_real_dry_run_previews
test_graphics_real_deploy_aware_failure_pre_grub
test_graphics_real_grub_corrupt_post_modprobe_retry
test_graphics_real_uninstall_marker_write_failure_aborts
test_legacy_shared_wp_dual_audio_first_new
test_legacy_shared_wp_dual_audio_first_existing
test_legacy_shared_wp_dual_power_first_existing
test_legacy_shared_wp_single_audio_only
test_legacy_shared_wp_single_power_only
test_legacy_shared_modprobe_dual_power_first_new
test_legacy_shared_modprobe_dual_graphics_first_existing
test_legacy_shared_counterpart_first
test_legacy_shared_rollback_all
test_legacy_shared_dry_run
test_legacy_shared_new_format_control
test_legacy_shared_service_group_evidence
test_legacy_shared_falsy_malformed_components
test_legacy_shared_truthy_malformed_and_evidence_attribution
test_legacy_shared_out_of_scope
test_phase4_preview_mixed_fixture
test_phase4_preview_unattributed_only
test_phase4_preview_nondict_record
test_phase4_preview_bad_target_backup_path
test_phase4_preview_nul_target
test_phase4_preview_surrogate_target
test_phase4_preview_surrogate_coowner
test_phase4_preview_absent_manifest
test_phase4_preview_nondict_service
test_phase4_preview_nul_nonfirst_owner
test_phase4_preview_legacy_component_not_owner
test_phase5_service_group_global_validation
test_phase5_duplicate_target_grouping_rollback
test_phase5_unique_tmp_no_leftovers
test_phase5_rollback_all_after_partial_and_repeat
test_phase5_rollback_all_malformed_sibling
test_phase5_malformed_repair_retry
test_phase5_mixed_shared_release_private_missing_backup
test_phase5_installed_at_preservation
test_phase5_manifest_mode_preservation
test_phase5_preview_duplicate_grouping
test_phase5_duplicate_grouping_legacy_nonshared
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
