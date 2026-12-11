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

# Sandbox helper: run scripts/backup-restore.sh --list against a sandbox
# ($1=sandbox, $2=optional python binary exposed as python3 via a PATH
# shim); stdout/stderr land in $sandbox/list.out / list.err and the exit
# status is the return value (callers capture it with || rc=$?).
run_list() {
    local sandbox="$1" pybin="${2:-}" rc=0 list_path="$PATH"
    if [ -n "$pybin" ]; then
        mkdir -p "$sandbox/pybin"
        ln -sf "$pybin" "$sandbox/pybin/python3"
        list_path="$sandbox/pybin:$PATH"
    fi
    PATH="$list_path" \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list \
        > "$sandbox/list.out" 2> "$sandbox/list.err" || rc=$?
    return "$rc"
}

# Negative-match assert over output files: $1=ERE pattern, $2=failure
# label, $3...=files to search. Every file's existence is asserted
# before grep runs, and a grep error (rc>=2, e.g. a missing file) is a
# failure rather than a pass: match (rc=0) fails, no match (rc=1) passes.
assert_no_match_in_files() {
    local pattern="$1" label="$2"
    shift 2
    local f grep_rc=0
    for f in "$@"; do
        if [ ! -f "$f" ]; then
            fail "$label (missing output file: '$f')"
            return 0
        fi
    done
    grep -qE -- "$pattern" "$@" || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        fail "$label (unexpected match: '$pattern')"
    elif [ "$grep_rc" -eq 1 ]; then
        ok
    else
        fail "$label (grep failed with rc=$grep_rc)"
    fi
    return 0
}

# Post-run asserts for a corrupt-manifest --list run: $1=sandbox,
# $2=exit status captured from run_list, $3=manifest content before
# the run, $4=branch-specific stderr substring expected.
assert_corrupt_list_result() {
    local sandbox="$1" rc="$2" before="$3" needle="$4"
    assert_eq "1" "$rc" "--list fails on a corrupt manifest"

    local err=""
    if [ -f "$sandbox/list.err" ]; then
        ok
        err="$(cat "$sandbox/list.err")"
    else
        fail "--list must produce stderr output for a corrupt manifest (missing: '$sandbox/list.err')"
    fi
    assert_contains "$needle" "$err" "--list prints the expected corrupt-manifest error"
    assert_contains "may be corrupt" "$err" "--list reports the corrupt manifest on stderr"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback for a corrupt manifest" "$sandbox/list.out" "$sandbox/list.err"

    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        assert_eq "$before" "$(cat "$sandbox/manifest/install-manifest.json")" "--list leaves a corrupt manifest untouched"
    else
        fail "--list must not delete a corrupt manifest"
    fi
    if [ ! -e "$sandbox/manifest/install-manifest.json.tmp" ]; then
        ok
    else
        fail "--list must not create a temporary manifest file"
    fi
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
# 13. backup-restore.sh --list shows every record of a populated manifest
# ---------------------------------------------------------------------------
test_list_populated() {
    local sandbox="/tmp/rollback-test-list-populated"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    cat > "$sandbox/manifest/install-manifest.json" << 'EOF'
{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"audio","was_existing":true,"installed_at":"2026-01-01 00:00:00","backup_path":"/var/backups/demo.conf"},{"target":"/etc/other.conf","component":"keyboard","was_existing":false,"installed_at":"2026-01-02 11:11:11","backup_path":""}],"services":[],"groups":[]}
EOF

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with a populated manifest"

    local out
    out="$(cat "$sandbox/list.out")"
    assert_contains "Total installed entries: 2" "$out" "--list shows the record count"
    assert_contains "[1] Component: audio | Target: /etc/demo.conf | Installed: 2026-01-01 00:00:00" "$out" "--list shows the first record fields"
    assert_contains "[2] Component: keyboard | Target: /etc/other.conf | Installed: 2026-01-02 11:11:11" "$out" "--list shows the second record fields"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on a populated manifest" "$sandbox/list.out" "$sandbox/list.err"

    # The embedded Python must also run under older supported interpreters
    # (no backslash-escaped quotes inside f-string expressions).
    local pyver pybin
    for pyver in python3.11 python3.12; do
        pybin="$(command -v "$pyver" || true)"
        [ -n "$pybin" ] || continue
        rc=0
        run_list "$sandbox" "$pybin" || rc=$?
        assert_eq "0" "$rc" "--list succeeds under $pyver"
        assert_contains "Total installed entries: 2" "$(cat "$sandbox/list.out")" "--list under $pyver shows the record count"
    done
}

# ---------------------------------------------------------------------------
# 14. backup-restore.sh --list with an empty manifest reports zero entries
# ---------------------------------------------------------------------------
test_list_empty() {
    local sandbox="/tmp/rollback-test-list-empty"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    echo '{"version":"2.0","records":[],"services":[],"groups":[]}' \
        > "$sandbox/manifest/install-manifest.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with an empty manifest"
    assert_contains "Total installed entries: 0" "$(cat "$sandbox/list.out")" "--list reports zero entries for an empty manifest"
    assert_no_match_in_files 'Component:' "--list must not show records for an empty manifest" "$sandbox/list.out"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on an empty manifest" "$sandbox/list.out" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 15. backup-restore.sh --list with no manifest keeps its current behavior:
#     informational message, success exit, and nothing is created
# ---------------------------------------------------------------------------
test_list_no_manifest() {
    local sandbox="/tmp/rollback-test-list-none"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds when no manifest exists"
    assert_contains "No install manifest found" "$(cat "$sandbox/list.err")" "--list reports the missing manifest"
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then
        ok
    else
        fail "--list must not create a manifest when none exists"
    fi
}

# ---------------------------------------------------------------------------
# 16. backup-restore.sh --list with a corrupt manifest fails cleanly:
#     nonzero exit, clear error on stderr, no traceback, manifest untouched
# ---------------------------------------------------------------------------
test_list_corrupt_manifest() {
    local sandbox="/tmp/rollback-test-list-corrupt"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{ not json\n' > "$sandbox/manifest/install-manifest.json"

    local before
    before="$(cat "$sandbox/manifest/install-manifest.json")"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$before" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 17. backup-restore.sh --list with a 0-byte manifest: invalid JSON, so it
#     fails cleanly like any other corrupt manifest and stays untouched
# ---------------------------------------------------------------------------
test_list_zero_byte_manifest() {
    local sandbox="/tmp/rollback-test-list-zero-byte"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '' > "$sandbox/manifest/install-manifest.json"

    local before
    before="$(cat "$sandbox/manifest/install-manifest.json")"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$before" "could not read manifest"
    if [ ! -s "$sandbox/manifest/install-manifest.json" ]; then
        ok
    else
        fail "--list must leave a 0-byte manifest empty"
    fi
}

# ---------------------------------------------------------------------------
# 18. backup-restore.sh --list with a valid-JSON but wrong-shape manifest
#     (records is an object, not a list) fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_records_not_list() {
    local sandbox="/tmp/rollback-test-list-records-not-list"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"records":{}}\n' > "$sandbox/manifest/install-manifest.json"

    local before
    before="$(cat "$sandbox/manifest/install-manifest.json")"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$before" "records is not a list"
}

# ---------------------------------------------------------------------------
# 19. backup-restore.sh --list with a top-level JSON array (not an object)
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_top_level_array() {
    local sandbox="/tmp/rollback-test-list-top-level-array"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '[]\n' > "$sandbox/manifest/install-manifest.json"

    local before
    before="$(cat "$sandbox/manifest/install-manifest.json")"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$before" "expected a JSON object"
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
test_list_populated
test_list_empty
test_list_no_manifest
test_list_corrupt_manifest
test_list_zero_byte_manifest
test_list_records_not_list
test_list_top_level_array

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
