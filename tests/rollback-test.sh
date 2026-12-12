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
# 44. user-scoped records (#48): a record with user=alice rolls back a
#     target under /home/alice/ (recorded by the aware writer with the
#     user field); a user=bob record for the same home, and a no-user
#     (system) record for /home/alice/, stay out of scope and kept;
#     a user=root record rolls back under /root/
# ---------------------------------------------------------------------------
test_user_scoped_records() {
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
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
    # chown the restore to the record owner. Only assertable when
    # running as root with a real alice account (CI container);
    # otherwise skip gracefully.
    if [ "$(id -u)" = "0" ] && id alice > /dev/null 2>&1; then
        assert_eq "$(id -u alice)" "$(stat -c %u "$target")" "user-scoped: root-owned backup restored with the record owner uid"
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
        sudo rmdir /home/alice 2> /dev/null || sudo rm -rf /home/alice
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
        sudo rmdir /home/alice 2> /dev/null || sudo rm -rf /home/alice
    fi
}

# ---------------------------------------------------------------------------
# 47. user service capture (#47): manifest_add_service_user records the
#     target user, was_enabled/was_active captured via the owner bus
#     (sudo -u <user> env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/<uid> systemctl
#     --user ...), first record wins; a bus-unavailable capture records
#     state_unknown; a malformed user argument is refused.
#     Phase 1 (#70) adds 34 checks here: cat-race cross-check,
#     re-probe failure, post-query re-probe failures (both-
#     nonzero cat-fail cross-check and either-nonzero cat-ok
#     queries), invalid unit/component rejection (with a valid-
#     run log sanity check), and dedup-hit signaling.
# ---------------------------------------------------------------------------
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
if [ "$user_mode" = "1" ] && [ -n "${STUB_BUS_DOWN_FILE:-}" ] && [ -e "$STUB_BUS_DOWN_FILE" ]; then
    echo "Failed to connect to user scope bus via local transport: No such file or directory" >&2
    exit 1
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
    is-enabled) [ -f "$effective_state_dir/enabled" ] ;;
    is-active) [ -f "$effective_state_dir/active" ] ;;
    enable)
        mkdir -p "$effective_state_dir"
        : > "$effective_state_dir/enabled"
        case " $* " in *" --now "*) : > "$effective_state_dir/active" ;; esac
        ;;
    disable) rm -f "$effective_state_dir/enabled" ;;
    start) mkdir -p "$effective_state_dir"; : > "$effective_state_dir/active" ;;
    stop) rm -f "$effective_state_dir/active" ;;
    daemon-reload)
        # Temporal-order probe (#56): snapshot the unit file as seen
        # at daemon-reload time, so the test can prove the reload ran
        # AFTER the file restore (ORIGINAL, not CUSTOM). The marker
        # deliberately avoids "--user daemon-reload" so existing
        # log-order / action greps in #47-#55 are unaffected.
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
    svc="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0]["was_enabled"], s[0]["was_active"])' "$sandbox/manifest/install-manifest.json")"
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

    # Bus unavailable at capture: state_unknown record, known-false flags.
    sandbox="/tmp/rollback-test-usersvc-unknown"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/bus-down"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"state_unknown": true' "$svc" "bus-unavailable capture records state_unknown"
    assert_contains '"was_enabled": false' "$svc" "bus-unavailable capture records was_enabled=false"
    assert_contains '"was_active": false' "$svc" "bus-unavailable capture records was_active=false"
    assert_contains '"user": "alice"' "$svc" "bus-unavailable capture still records the user (file tracking protects content)"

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
    # the capture raced a transient bus/unit change and must record
    # state_unknown, not known-disabled.
    sandbox="/tmp/rollback-test-usersvc-catrace"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    : > "$sandbox/state/enabled"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"state_unknown": true' "$svc" "cat-fail but is-enabled ok: capture records state_unknown"
    assert_contains '"was_enabled": false' "$svc" "cat-fail but is-enabled ok: unknown record carries was_enabled=false"
    assert_eq "2" "$(grep -c 'show-environment' "$sandbox/systemctl.log" || true)" "cat-fail path re-probes show-environment before trusting absent"

    # Phase 1 (#70): probe ok, cat fails, re-probe fails -> the bus
    # raced, so the capture is unknown (probe budget: only the first
    # show-environment succeeds).
    sandbox="/tmp/rollback-test-usersvc-reprobe"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=1
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"state_unknown": true' "$svc" "cat-fail plus re-probe-fail: capture records state_unknown"
    assert_contains '"was_enabled": false' "$svc" "cat-fail plus re-probe-fail: unknown record carries was_enabled=false"
    assert_eq "2" "$(cat "$sandbox/probe-count")" "cat-fail path attempted the show-environment re-probe"

    # Phase 1 (#70) post-query re-probe: probe ok, cat fails,
    # re-probe ok (probe budget 2), is-enabled/is-active both rc 1
    # (would conclude known-absent), but the post-query
    # show-environment re-probe (3rd) fails -> unknown, not
    # known-false: the bus died between the cross-check and the
    # re-probe, so the both-nonzero result was not trustworthy.
    sandbox="/tmp/rollback-test-usersvc-postprobe"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state"
    write_user_service_stubs "$sandbox"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$2/no-unit.service"
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=2
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"state_unknown": true' "$svc" "cat-fail plus post-query re-probe-fail: capture records state_unknown"
    assert_contains '"was_enabled": false' "$svc" "cat-fail plus post-query re-probe-fail: unknown record carries was_enabled=false"
    assert_eq "3" "$(cat "$sandbox/probe-count")" "post-query re-probe attempted after both-nonzero cross-check"

    # Phase 1 (#70) LOW-1 post-query re-probe on the cat-ok path:
    # probe ok (budget 1), cat ok, is-enabled rc 0 but is-active
    # rc 1 (inactive default in the stub: no active flag file), so
    # either-nonzero fires the post-query show-environment
    # re-probe, which fails (2nd probe, over budget) -> unknown
    # with both flags reset false, not known enabled/inactive.
    sandbox="/tmp/rollback-test-usersvc-catpostprobe"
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
        export STUB_BUS_DOWN_FILE="$2/bus-down"
        export STUB_PROBE_COUNT_FILE="$2/probe-count" STUB_PROBE_OK_COUNT=1
        source "$1/lib/backup.sh"
        manifest_add_service_user "demo-user.service" "demo" "alice"
    '
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"state_unknown": true' "$svc" "cat-ok plus post-query re-probe-fail on either-nonzero: capture records state_unknown"
    assert_contains '"was_enabled": false' "$svc" "cat-ok plus post-query re-probe-fail: unknown record resets was_enabled=false"
    assert_contains '"was_active": false' "$svc" "cat-ok plus post-query re-probe-fail: unknown record carries was_active=false"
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

    # Phase 1 (#70): a dedup hit is observable. A bus-down reinstall
    # must not silently appear to record unknown over the known
    # first record: the writer note surfaces via log_warn and the
    # first (known) record is kept unchanged.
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
    assert_eq "0" "$dedup_rc" "dedup-hit reinstall still succeeds"
    assert_contains "already exists" "$(cat "$sandbox/out.txt")" "dedup hit surfaces the writer note"
    assert_contains "ignoring the newly captured state" "$(cat "$sandbox/out.txt")" "dedup hit states the new capture is ignored"
    svc="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0]["was_enabled"], s[0]["was_active"], "state_unknown" in s[0])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 True True False" "$svc" "dedup hit keeps the known first record unchanged"
}

# ---------------------------------------------------------------------------
# 48. user service rollback (#47): a user record restores enable+start
#     (was_enabled/was_active) or disable+stop via the owner bus, and
#     file rollback proceeds alongside
# ---------------------------------------------------------------------------
run_user_service_rollback_case() {
    # $1=slug $2=was_enabled $3=was_active $4=initial(on/off) $5=want_enable $6=want_start
    local slug="$1" was_enabled="$2" was_active="$3" initial="$4" want_enable="$5" want_start="$6"
    local sandbox="/tmp/rollback-test-usersvc-$slug"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    if [ "$initial" = "on" ]; then
        : > "$sandbox/state/enabled"
        : > "$sandbox/state/active"
    fi
    local want_enabled_json="false" want_active_json="false"
    [ "$was_enabled" = "1" ] && want_enabled_json="true"
    [ "$was_active" = "1" ] && want_active_json="true"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":%s,"was_active":%s,"user":"alice"}],"groups":[]}' \
        "$target" "$want_enabled_json" "$want_active_json" > "$sandbox/manifest/install-manifest.json"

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
    if [ ! -e "$target" ]; then ok; else fail "user svc rollback ($slug): created unit file removed"; fi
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
# 49. state_unknown service record (#47): rollback skips systemctl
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
# 50. malformed user in a service record (#47): isolated per-record on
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
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry-run malformed service user: validator warns"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run malformed service user: manifest untouched"
}

# ---------------------------------------------------------------------------
# 51. rollback with the owner bus down (#47 fix-up): the show-environment
#     probe fails, so the run fails, the user service record is KEPT
#     (service state untouched) while the file record is still rolled
#     back and persisted; with the bus back, a retry succeeds, disables
#     via --user and drops the record. The stub emits the systemd 259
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
    if [ ! -e "$target" ]; then ok; else fail "bus-down: file record still rolled back (created file removed)"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "bus-down: file record dropped and manifest persisted"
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

    # Bus back up: retry applies the recorded state and drops the record.
    # The unit file is gone by now (file rollback above), so recreate it
    # for the retry's cat probe, as a reinstall/repair would.
    rm -f "$sandbox/bus-down"
    printf 'DEPLOYED\n' > "$target"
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
}

# ---------------------------------------------------------------------------
# 52. system vs user service records coexist (#47 fix-up): the system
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
# Phase 2 (#70) user-service additions (#53-#56 below): 54 checks total
# (8 ghost-user + 15 bool-validation + 14 wants-cleanup + 17
# daemon-reload/restart), in addition to the Phase 1 checks above.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# 53. ghost user service record (#70 Phase 2): pwd KeyError AND the id
#     fallback fails, so the UID cannot be determined. The record is
#     dropped like a vanished unit with one counted service failure
#     (rc!=0 first rollback) instead of being kept forever, while a
#     sibling file record is still processed; a second rollback is rc=0.
#     (8 checks)
# ---------------------------------------------------------------------------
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
    assert_contains "dropping service record like a vanished unit" "$(cat "$sandbox/out.txt")" "ghost user: vanished-drop is reported"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "ghost user: sibling file record still processed"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "ghost user: service record dropped, not kept forever"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "ghost user: sibling file record dropped"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    assert_eq "0" "$rc" "ghost user: second rollback succeeds with the poison record gone"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "ghost user: service record stays absent on retry"
}

# ---------------------------------------------------------------------------
# 54. bool type validation in rollback (#70 Phase 2): state_unknown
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
    assert_contains "was_enabled/was_active must be bool" "$(cat "$sandbox/out.txt")" "bool was_enabled string is reported malformed"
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
    assert_contains "was_enabled/was_active must be bool" "$(cat "$sandbox/out.txt")" "missing was_active is reported malformed"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "missing was_active: record kept"
    if grep -q -- "--user start bool-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "missing was_active: no start action may run"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 55. wants-symlink cleanup (#70 Phase 2): a symlink named exactly the
#     unit under <unit_dir>/*.wants/ is removed when a created-by-
#     installer unit file is removed in the file phase (bus-down first
#     uninstall: service kept for retry, symlink already gone), and on
#     the service-only vanished-drop path (actions fail, unit absent).
#     A regular file with the unit name under *.wants/ is never touched.
#     (14 checks: 10 bus-down sequence + 4 service-only vanished)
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
    if [ ! -e "$target" ]; then ok; else fail "wants bus-down: created unit file removed in file phase"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "wants bus-down: file record dropped"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "wants bus-down: service record kept for retry"
    if [ ! -L "$wants_link" ]; then ok; else fail "wants bus-down: file-phase removal drops the wants symlink"; fi
    if [ -f "$wants_regular" ] && [ ! -L "$wants_regular" ]; then ok; else fail "wants bus-down: regular file under *.wants/ is never touched"; fi

    # Bus back up, retry WITHOUT recreating the unit file: cat fails
    # and the gated actions fail, so this is the vanished-drop path.
    rm -f "$sandbox/bus-down"
    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "wants vanished retry without recreated file: rollback succeeds as vanished drop"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "wants vanished retry: service record dropped"
    if [ ! -L "$wants_link" ]; then ok; else fail "wants vanished retry: symlink gone after drop"; fi

    # Service-only vanished drop (no file record at all): the wants
    # cleanup must come from the service phase-A vanished-drop path.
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
    assert_eq "0" "$rc" "wants service-only vanished: rollback is a vanished drop"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "wants service-only vanished: service record dropped"
    if [ ! -L "$wants_link" ]; then ok; else fail "wants service-only vanished: phase-A vanished drop removes the wants symlink"; fi
    if [ -f "$wants_regular" ] && [ ! -L "$wants_regular" ]; then ok; else fail "wants service-only vanished: regular file under *.wants/ is never touched"; fi
}

# ---------------------------------------------------------------------------
# 56. user daemon-reload + restart after file restore (#70 Phase 2):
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
    assert_contains "--user restart demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload active: restart runs when was_active is true"
    assert_eq "daemon-reload-saw:ORIGINAL" "$(grep '^daemon-reload-saw:' "$sandbox/systemctl.log" | head -n 1 || true)" "reload active: daemon-reload sees restored file content (temporal order)"
    local enable_line daemon_line restart_line
    enable_line="$(grep -n -- '--user enable demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    daemon_line="$(grep -n -- '--user daemon-reload' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    restart_line="$(grep -n -- '--user restart demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    if [ -n "$enable_line" ] && [ -n "$daemon_line" ] && [ -n "$restart_line" ] && [ "$enable_line" -lt "$daemon_line" ] && [ "$daemon_line" -lt "$restart_line" ]; then
        ok
    else
        fail "reload active: log order must be phase-A enable, then daemon-reload, then restart (enable=$enable_line daemon-reload=$daemon_line restart=$restart_line)"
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
    if grep -q -- "--user restart demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload inactive: restart must not run when was_active is false"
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
    if grep -qE -- "--user (daemon-reload|restart)" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload unknown: neither daemon-reload nor restart may run for state_unknown"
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
# Phase 4a (#70) user-service additions (#57-#67 below): 128 checks total
# (24 mixed combos + 6 exact-uid rollback + 10 action-failure keep/drop
# + 12 bus-down rerun + 11 reload-failure retry + 12 capture uid-fail/
# corrupt/dry-run + 15 coexist rollback/two-user + 5 root record
# + 10 ghost wants/already-gone + 19 malformed variants + 4 timeout),
# in addition to the Phase 1/2 checks above. Phase 4a also adds 3
# asserts to #47 (is-active log line; was_active=false on the bus-down
# and absent capture records) and replaces #49's vacuous grep-else
# with a pre-created empty-log assert (net 0). The final-fixer
# additions below (#68-#69: 20 reload-verb-failure + 9 capture
# state-query timeout/signal) add 29 more, so the isolated
# user-service section (#47-#69) total is 158 + 3 + 128 + 29 = 318.
# Standalone cases below use mktemp sandboxes under /tmp/rollback-test-*
# (matching the section allowed-prefix pattern) with cleanup; the
# helper-based #57 keeps the helper's fixed-sandbox convention.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# 57. mixed was_enabled/was_active combos (#70 Phase 4a, M1): the
#     rollback helper's on/off pairs cover (1,1) and (0,0); here
#     (1,0) must enable+stop (never disable/start) and (0,1) must
#     disable+start (never enable/stop). (24 checks: 10 + 2 per mix)
# ---------------------------------------------------------------------------
test_user_service_rollback_mixed() {
    run_user_service_rollback_case "mixedonoff" 1 0 on 1 0
    local sandbox="/tmp/rollback-test-usersvc-mixedonoff"
    if grep -q -- "--user disable demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "mixed (1,0): disable must not run when was_enabled is true"
    else
        ok
    fi
    if grep -q -- "--user start demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "mixed (1,0): start must not run when was_active is false"
    else
        ok
    fi
    rm -rf "$sandbox"

    run_user_service_rollback_case "mixedoffon" 0 1 off 0 1
    sandbox="/tmp/rollback-test-usersvc-mixedoffon"
    if grep -q -- "--user enable demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "mixed (0,1): enable must not run when was_enabled is false"
    else
        ok
    fi
    if grep -q -- "--user stop demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "mixed (0,1): stop must not run when was_active is true"
    else
        ok
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 58. exact UID/sudo target on rollback (#70 Phase 4a, M2): the
#     rollback actions (not just capture) must address the exact
#     owner: sudo.log carries the full "-u alice env -u ... XDG_..."
#     prefix and systemctl.log the exact XDG_RUNTIME_DIR line.
#     (6 checks)
# ---------------------------------------------------------------------------
test_user_service_exact_uid_rollback() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc58.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":true,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"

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
    if [ ! -e "$target" ]; then ok; else fail "exact uid rollback: created unit file removed"; fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "exact uid rollback: service record dropped"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "exact uid rollback: file record dropped"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 59. action failure keep/drop (#70 Phase 4a, M5): (i) enable fails on
#     a present unit -> rc!=0, service record KEPT, file record still
#     processed/dropped; (ii) enable fails with the unit absent ->
#     vanished drop (rc=0, record dropped, wants symlink cleaned).
#     (10 checks: 6 + 4)
# ---------------------------------------------------------------------------
test_user_service_action_failure() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-usersvc59a.XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/state" \
        "$sandbox/home/alice/.config/systemd/user"
    local target="$sandbox/home/alice/.config/systemd/user/demo-user.service"
    printf 'DEPLOYED\n' > "$target"
    write_user_service_stubs "$sandbox"
    printf '{"version":"2.0","records":[{"target":"%s","component":"demo","components":["demo"],"user":"alice","was_existing":false,"backup_path":""}],"services":[{"name":"demo-user.service","component":"demo","was_enabled":true,"was_active":false,"user":"alice"}],"groups":[]}' \
        "$target" > "$sandbox/manifest/install-manifest.json"

    local snippet='
        export PATH="$2/stub:$PATH"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/home/alice/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export STUB_SUDO_LOG="$2/sudo.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        export STUB_STATE_DIR="$2/state" STUB_UNIT_FILE="$3"
        export STUB_ACTIONS_REQUIRE_UNIT_FILE=1 STUB_FAIL_VERB=enable
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "action-fail present unit: rollback must fail (rc=$rc)"; fi
    assert_contains "systemctl enable demo-user.service failed (rc=3)" "$(cat "$sandbox/out.txt")" "action-fail present unit: forced enable failure is reported"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "action-fail present unit: service record kept for retry"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "action-fail present unit: file record processed and dropped"
    if [ ! -e "$target" ]; then ok; else fail "action-fail present unit: created unit file removed in file phase"; fi
    if [ ! -e "$sandbox/state/enabled" ]; then ok; else fail "action-fail present unit: failed enable must not set the enabled flag"; fi
    rm -rf "$sandbox"

    # Unit absent: cat fails, enable is forced to fail, and the gated
    # stop also fails, but the unit is gone so this is the vanished
    # drop: record dropped, rc=0, wants symlink cleaned.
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
    assert_eq "0" "$rc" "action-fail absent unit: rollback is a vanished drop"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "action-fail absent unit: service record dropped"
    if [ ! -L "$wants_link" ]; then ok; else fail "action-fail absent unit: wants symlink cleaned on the vanished drop"; fi
    assert_contains "--user enable demo-user.service" "$(cat "$sandbox/systemctl.log")" "action-fail absent unit: enable was attempted before the drop"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 60. bus-down rerun semantics (#70 Phase 4a, M4b/d): (i) a capture
#     recorded unknown while the bus was down is NOT healed by a
#     reachable rerun (first record wins); (ii) a bus-down rollback
#     run twice fails both times, keeps exactly one service record,
#     and the already-dropped file record does not crash the retry.
#     (12 checks: 4 + 8)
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
    run_sandboxed "$sandbox" "$snippet"
    local svc
    svc="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0].get("user"), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 alice False False True" "$svc" "bus-down rerun capture: first capture records unknown with false flags"

    rm -f "$sandbox/bus-down"
    : > "$sandbox/systemctl.log"
    run_sandboxed "$sandbox" "$snippet"
    svc="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0].get("user"), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 alice False False True" "$svc" "bus-down rerun capture: reachable rerun does not heal the unknown first record"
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
    assert_eq "0" "$(manifest_record_count "$sandbox")" "double bus-down rollback: first run drops the file record"
    if [ ! -e "$target" ]; then ok; else fail "double bus-down rollback: first run removes the created unit file"; fi

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$rollback_snippet" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "double bus-down rollback: second run must fail again (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "double bus-down rollback: second run still keeps exactly one service record"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "double bus-down rollback: second run has no file record to crash on"
    assert_contains "user bus unavailable" "$(cat "$sandbox/out.txt")" "double bus-down rollback: second run fails from the bus probe again"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 61. reload-phase probe failure keep+retry (#70 Phase 2 deferred,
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
    assert_contains "show-environment failed for demo-user.service in daemon-reload phase" "$(cat "$sandbox/out.txt")" "reload probe failure: failure is reported from the reload phase"
    assert_eq "2" "$(cat "$sandbox/probe-count")" "reload probe failure: exactly the phase-A and reload probes ran"
    local enable_line second_probe_line
    enable_line="$(grep -n -- '--user enable demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    second_probe_line="$(grep -n -- '--user show-environment' "$sandbox/systemctl.log" | sed -n '2p' | cut -d: -f1 || true)"
    if [ -n "$enable_line" ] && [ -n "$second_probe_line" ] && [ "$enable_line" -lt "$second_probe_line" ]; then
        ok
    else
        fail "reload probe failure: log order must be phase-A enable before the second (reload-phase) show-environment probe (enable=$enable_line second-probe=$second_probe_line)"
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
    assert_contains "--user restart demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload probe failure retry: restart runs on the retry"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 62. capture uid-fail + corrupt + dry-run (#70 Phase 4a, M6/m2/m3):
#     (i) STUB_ID_FAIL=1 makes the capture uid lookup fail: the
#     record is written state_unknown with false flags, rc=0;
#     (ii) a corrupt manifest makes manifest_add_service_user fail
#     rc!=0 with the manifest byte-identical; (iii) dry-run capture
#     records nothing; (iv) dry-run rollback of a valid user record
#     runs no systemctl actions and mutates nothing. (12 checks:
#     2 + 3 + 3 + 4)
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
    assert_eq "0" "$rc" "uid-fail capture: succeeds recording unknown state"
    local svc
    svc="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0].get("user"), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 alice False False True" "$svc" "uid-fail capture: unknown record with false flags"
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
# 63. coexist rollback + two-user (#70 Phase 4a, m6): (i) system and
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
# 64. root user record (#70 Phase 4a, m5-test): a hand-seeded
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
# 65. ghost wants + already-gone (#70 Phase 2 deferred, Phase 4a):
#     (i) a ghost user record drops and its wants symlink at the
#     sandbox home candidate (allowed-prefix/<home>/<ghost>/ tree the
#     production cleanup computes) is removed; (ii) a created file
#     target deleted before rollback takes the already-gone branch
#     (distinct from #55's present-target removal branch): bus-down
#     first keeps the service record and drops the file record and
#     wants symlink, bus-up retry then succeeds. (10 checks: 4 + 6)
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
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "ghost wants: service record dropped"
    if [ ! -L "$wants_link" ]; then ok; else fail "ghost wants: wants symlink at the candidate home path is removed"; fi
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
    assert_eq "0" "$(manifest_record_count "$sandbox")" "already-gone bus-down: file record dropped despite the missing target"
    if [ ! -L "$wants_link" ]; then ok; else fail "already-gone bus-down: wants symlink cleaned by the already-gone branch"; fi

    rm -f "$sandbox/bus-down"
    printf 'DEPLOYED\n' > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet" "$target")"
    assert_eq "0" "$rc" "already-gone bus-up retry: rollback succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "already-gone bus-up retry: service record dropped"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 66. malformed variants + vacuous assert fix (#70 Phase 4a, m4/m10):
#     #49's vacuous grep-else is replaced above with a pre-created
#     empty-log assert (net 0 there); here the writer refuses
#     "Alice"/"bad user"/"" user arguments and rollback keeps
#     user:null and user:"" service records (rc!=0, siblings
#     proceed), extending the #50 pattern. (19 checks: 9 + 10)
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
}

# ---------------------------------------------------------------------------
# 67. timeout execution (#70 Phase 1 LOW-3, Phase 4a): a capture probe
#     that sleeps past the 5s capture timeout classifies as
#     bus-unavailable: capture completes rc=0 with a state_unknown
#     record, well inside a tolerant 20s bound. (4 checks)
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
    assert_eq "0" "$rc" "capture timeout: capture completes despite the sleeping probe"
    local svc
    svc="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 False False True" "$svc" "capture timeout: timed-out probe records state_unknown with false flags"
    assert_contains "--user show-environment" "$(cat "$sandbox/systemctl.log")" "capture timeout: the sleeping probe was attempted (and logged)"
    if [ "$elapsed_secs" -lt 20 ]; then
        ok
    else
        fail "capture timeout: capture took too long (elapsed=${elapsed_secs}s, bound 20s)"
    fi
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 68. reload-phase verb failures (#70 final fixer): #61 covers the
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
    if grep -q -- "--user restart demo-user.service" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "reload daemon-reload failure: restart must not be attempted after a failed daemon-reload"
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
    assert_contains "--user restart demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload daemon-reload failure retry: restart runs on the retry"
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
        export STUB_FAIL_VERB=restart
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_fail" "$target")"
    if [ "$rc" -ne 0 ]; then ok; else fail "reload restart failure: rollback must fail (rc=$rc)"; fi
    assert_contains "[FAILED] systemctl --user restart" "$(cat "$sandbox/out.txt")" "reload restart failure: failure is reported from the reload phase"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload restart failure: service record kept for retry"
    assert_eq "ORIGINAL" "$(cat "$target")" "reload restart failure: tracked file already restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "reload restart failure: file record already dropped"
    local daemon_line restart_line
    daemon_line="$(grep -n -- '--user daemon-reload' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    restart_line="$(grep -n -- '--user restart demo-user.service' "$sandbox/systemctl.log" | head -n 1 | cut -d: -f1 || true)"
    if [ -n "$daemon_line" ] && [ -n "$restart_line" ] && [ "$daemon_line" -lt "$restart_line" ]; then
        ok
    else
        fail "reload restart failure: log order must be daemon-reload before the failed restart attempt (daemon-reload=$daemon_line restart=$restart_line)"
    fi

    : > "$sandbox/systemctl.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet_ok" "$target")"
    assert_eq "0" "$rc" "reload restart failure retry: rollback succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload restart failure retry: service record dropped"
    assert_contains "--user daemon-reload" "$(cat "$sandbox/systemctl.log")" "reload restart failure retry: daemon-reload runs on the retry"
    assert_contains "--user restart demo-user.service" "$(cat "$sandbox/systemctl.log")" "reload restart failure retry: restart runs on the retry"
    rm -rf "$sandbox"
}

# ---------------------------------------------------------------------------
# 69. capture state-query timeout + signal death (#70 final fixer):
#     #67 covers a sleeping show-environment probe (bus-unavailable);
#     here the probe and cat succeed (unit present) but is-enabled
#     times out (a) or dies by signal (b, rc 139), and the cat-fail
#     cross-check is-active dies by signal (c): each records
#     state_unknown with false flags (the 124/137 timeout and
#     rc>=128 signal branches, never a guessed false or a
#     known-absent conclusion). STUB_SLEEP_VERB=is-enabled matches
#     the stub's verb extraction (first non-option arg). (9 checks:
#     3 + 3 + 3)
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
    assert_eq "0" "$rc" "state-query timeout capture: succeeds recording unknown state"
    local svc svc_summary
    svc_summary="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 False False True" "$svc_summary" "state-query timeout capture: is-enabled timeout records state_unknown with false flags"
    assert_contains "--user is-enabled demo-user.service" "$(cat "$sandbox/systemctl.log")" "state-query timeout capture: the sleeping is-enabled query was attempted (and logged)"
    rm -rf "$sandbox"

    # (b) is-enabled dies by signal (exit 139): unknown directly, no
    # guessed enabled state even though the stub state says enabled.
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
    assert_eq "0" "$rc" "state-query signal capture: succeeds recording unknown state"
    svc="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    svc_summary="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 False False True" "$svc_summary" "state-query signal capture: is-enabled signal death records state_unknown with false flags"
    if printf '%s' "$svc" | grep -q '"was_enabled": true'; then
        fail "state-query signal capture: signal death must not record was_enabled:true"
    else
        ok
    fi
    rm -rf "$sandbox"

    # (c) cat-fail cross-check: unit absent (cat fails), is-enabled
    # reports not-found (no state files) and is-active dies by
    # signal (exit 139) -> unknown, not known-absent.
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
    assert_eq "0" "$rc" "cross-check signal capture: succeeds recording unknown state"
    svc_summary="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print(len(s), s[0]["was_enabled"], s[0]["was_active"], s[0].get("state_unknown"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "1 False False True" "$svc_summary" "cross-check signal capture: is-active signal death records state_unknown, not known-absent"
    assert_contains "--user is-active demo-user.service" "$(cat "$sandbox/systemctl.log")" "cross-check signal capture: the signal-killed is-active cross-check was attempted (and logged)"
    rm -rf "$sandbox"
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
test_user_service_exact_uid_rollback
test_user_service_action_failure
test_user_service_bus_down_rerun
test_user_service_reload_failure_retry
test_user_service_capture_failures
test_user_service_coexist_rollback_two_user
test_user_service_root_record
test_user_service_ghost_wants_already_gone
test_user_service_malformed_variants
test_user_service_capture_timeout
test_user_service_reload_verb_failures
test_user_service_capture_state_query_failures

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
