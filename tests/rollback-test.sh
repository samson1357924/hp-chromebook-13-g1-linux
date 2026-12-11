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
    run_sandboxed "$sandbox" "$snippet" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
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

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
