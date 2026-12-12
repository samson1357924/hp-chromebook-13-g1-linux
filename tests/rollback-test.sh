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
#     direct manifest_add_entry $6=1: untracked -> rc=3 byte-identical,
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

    # direct manifest_add_entry with $6=1 (require-existing) on the
    # tracked sandbox above (owners ["audio", "graphics"]): an untracked
    # target must exit rc=3 exactly, leave the manifest byte-identical
    # and create no record; a tracked target merges as co-owner (rc=0)
    echo "CUSTOM-USER" > "$sandbox/etc/user.conf"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/user.conf" "graphics" "0" "" "0" "1"
    ')"
    assert_eq "3" "$rc" "direct require-existing untracked: returns rc=3"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "direct require-existing untracked: manifest byte-identical"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "direct require-existing untracked: record count unchanged"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/user.conf")" "direct require-existing untracked: no new record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "power" "0" "" "0" "1"
    ')"
    assert_eq "0" "$rc" "direct require-existing tracked: returns rc=0"
    assert_eq '["audio", "graphics", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "direct require-existing tracked: co-owner merged"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "direct require-existing tracked: record count unchanged"

    # direct $6=1 with no manifest at all: rc=3 and NO file left behind
    # (the skeleton tee is skipped; python exits before any write)
    sandbox="/tmp/rollback-test-require-absent"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$sandbox/etc/shared.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "graphics" "0" "" "0" "1"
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
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf")" "audio deploy_wireplumber failure mid-state: AVS target has no record"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf")" "audio deploy_wireplumber failure mid-state: suspend target has no record"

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
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "deploy-branch aware failure: no record for the shared target"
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

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
