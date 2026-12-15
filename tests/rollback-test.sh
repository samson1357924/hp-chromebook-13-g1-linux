#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/rollback-test.sh - Sandboxed tests for lib/backup.sh backup/rollback
# primitives (install plan backup, manifest schema 2.0, service & group
# restoration). Run as root or with passwordless sudo:
#
#   sudo bash tests/rollback-test.sh
#
# Note: alternate python3.10/3.11/3.12 interpreters are optional for
# ordinary runs (a SKIP line is printed if no pre-3.12 interpreter is
# exercised); set ROLLBACK_TEST_REQUIRE_PRE312_PYTHON=1 only where a
# pre-3.12 interpreter is guaranteed (dedicated CI job). Note sudo's
# secure_path may hide user-local interpreters, affecting which
# optional checks run.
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
        mkdir -p "$sandbox/pybin" || return 99
        ln -sf "$pybin" "$sandbox/pybin/python3" || return 99
        [ -x "$sandbox/pybin/python3" ] || return 98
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

# Sandbox helper: run --list with a PATH farm containing only the tools
# the script needs (no python3), so the no-python fallback is exercised
# deterministically. stdout/stderr land in $sandbox/list.out /
# $sandbox/list.err and the exit status is the return value (callers
# capture it with || rc=$?). Farm-building failures fail loudly and
# return 0 with empty outputs, so the caller's exit-status asserts fail
# instead of the harness aborting under set -e.
run_list_no_python() {
    local sandbox="$1" rc=0 tool tool_path leaked_python=""
    local farm="$sandbox/nopybin"
    mkdir -p "$farm" || return 99
    for tool in bash env dirname date mkdir ls basename id pwd; do
        if [ "$tool" = "pwd" ]; then
            tool_path="$(type -P "$tool" || true)"
        else
            tool_path="$(command -v "$tool" || true)"
        fi
        if [ -z "$tool_path" ]; then
            fail "no-python farm is missing required tool: $tool"
            : > "$sandbox/list.out"
            : > "$sandbox/list.err"
            return 0
        fi
        ln -s "$tool_path" "$farm/$tool" || return 99
    done
    leaked_python="$(PATH="$farm" command -v python3 || true)"
    if [ -n "$leaked_python" ]; then
        fail "no-python shim leaked python3"
        : > "$sandbox/list.out"
        : > "$sandbox/list.err"
        return 0
    fi
    PATH="$farm" \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        "$farm/bash" "$REPO_ROOT/scripts/backup-restore.sh" --list \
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
# $2=exit status captured from run_list, $3=path of a byte-for-byte copy
# of the manifest taken before the run, $4=branch-specific stderr
# substring expected.
assert_corrupt_list_result() {
    local sandbox="$1" rc="$2" before_copy="$3" needle="$4"
    assert_eq "1" "$rc" "--list fails on a corrupt manifest"

    local err=""
    if [ -f "$sandbox/list.err" ]; then
        ok
        err="$(cat "$sandbox/list.err")"
    else
        fail "--list must produce stderr output for a corrupt manifest (missing: '$sandbox/list.err')"
    fi
    assert_contains "$needle" "$err" "--list prints the expected corrupt-manifest error"
    assert_contains "$sandbox/manifest/install-manifest.json" "$err" "--list corrupt-manifest error names the manifest path"
    assert_contains "may be corrupt" "$err" "--list reports the corrupt manifest on stderr"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback for a corrupt manifest" "$sandbox/list.out" "$sandbox/list.err"

    if [ -f "$sandbox/list.out" ] && [ ! -s "$sandbox/list.out" ]; then
        ok
    else
        fail "--list must not print a listing to stdout for a corrupt manifest"
    fi

    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then
        fail "--list must not delete a corrupt manifest"
    elif cmp -s "$before_copy" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "--list leaves a corrupt manifest untouched"
    fi
    if [ ! -e "$sandbox/manifest/install-manifest.json.tmp" ] && [ ! -L "$sandbox/manifest/install-manifest.json.tmp" ]; then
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
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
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
    # (no backslash-escaped quotes inside f-string expressions). Passing
    # under 3.12 is weak grammar evidence only (PEP 701 tolerates syntax
    # 3.11 rejects); the binding case is an actual 3.10/3.11 interpreter
    # by version query, not binary name.
    local pyver pybin actual default_pyver="" pre312=0
    default_pyver="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2> /dev/null || true)"
    case "$default_pyver" in
        3.10 | 3.11) pre312=1 ;;
    esac
    for pyver in python3.10 python3.11 python3.12; do
        pybin="$(command -v "$pyver" || true)"
        [ -n "$pybin" ] || continue
        actual="$("$pybin" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2> /dev/null || true)"
        case "$actual" in
            3.10 | 3.11) pre312=1 ;;
        esac
        rc=0
        run_list "$sandbox" "$pybin" || rc=$?
        assert_eq "0" "$rc" "--list succeeds under $pyver"
        assert_contains "Total installed entries: 2" "$(cat "$sandbox/list.out")" "--list under $pyver shows the record count"
    done
    if [ "$pre312" -eq 0 ]; then
        if [ "${ROLLBACK_TEST_REQUIRE_PRE312_PYTHON:-0}" = "1" ]; then
            fail "--list pre-3.12 matrix required (ROLLBACK_TEST_REQUIRE_PRE312_PYTHON=1) but neither python3.10 nor python3.11 (named or default) was exercised"
        else
            echo "SKIP: --list pre-3.12 interpreter checks (python3.10/python3.11) not exercised; not required for ordinary runs"
        fi
    fi
}

# ---------------------------------------------------------------------------
# 14. backup-restore.sh --list with an empty manifest reports zero entries
# ---------------------------------------------------------------------------
test_list_empty() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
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
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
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
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{ not json\n\n\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 17. backup-restore.sh --list with a 0-byte manifest: invalid JSON, so it
#     fails cleanly like any other corrupt manifest and stays untouched
# ---------------------------------------------------------------------------
test_list_zero_byte_manifest() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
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
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"records":{}}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "records is not a list"

    printf '{"records":null}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "records is not a list"
}

# ---------------------------------------------------------------------------
# 19. backup-restore.sh --list with a top-level JSON array (not an object)
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_top_level_array() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '[]\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "expected a JSON object"

    printf 'null\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "expected a JSON object"
}

# ---------------------------------------------------------------------------
# 20. backup-restore.sh --list with a manifest missing "records" fails
#     cleanly as corrupt (contrast case 14: "records":[] succeeds)
# ---------------------------------------------------------------------------
test_list_missing_records() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"2.0","services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "records is missing"
}

# ---------------------------------------------------------------------------
# 21. backup-restore.sh --list with a non-object record after a valid one
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_mixed_valid_then_nonobject_record() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a.conf","component":"demo","installed_at":"2026-01-01 00:00:00"},null],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "a record is not a JSON object"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a.conf","component":"demo","installed_at":"2026-01-01 00:00:00"},"oops"],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "a record is not a JSON object"
}

# ---------------------------------------------------------------------------
# 22. backup-restore.sh --list with a record whose component/target/
#     installed_at fields have wrong types (or are missing) fails cleanly
#     as corrupt
# ---------------------------------------------------------------------------
test_list_bad_field_types() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    printf '%s\n' '{"version":"2.0","records":[{"target":123,"component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "component/target/installed_at must be strings"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a.conf","component":"demo","installed_at":null}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "component/target/installed_at must be strings"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a.conf","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "component/target/installed_at must be strings"
}

# ---------------------------------------------------------------------------
# 23. backup-restore.sh --list with a legacy (1.0) record lacking the
#     optional fields plus unknown extra keys still lists successfully
# ---------------------------------------------------------------------------
test_list_legacy_record_without_optional_fields() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"1.0","records":[{"target":"/etc/legacy.conf","component":"demo","was_existing":true,"extra_record_key":"extra"}],"future_top":123}' > "$sandbox/manifest/install-manifest.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with a legacy record without optional fields"

    local out
    out="$(cat "$sandbox/list.out")"
    assert_contains "Total installed entries: 1" "$out" "--list shows the legacy record count"
    assert_contains "[1] Component: demo | Target: /etc/legacy.conf | Installed: -" "$out" "--list shows '-' for a missing installed_at"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on a legacy record" "$sandbox/list.out" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 24. backup-restore.sh --list escapes surrogates and control characters
#     in record fields instead of emitting raw bytes that could forge
#     extra listing rows. Sub-fixtures also cover a literal backslash
#     versus a newline, C1/Zl/Zp/bidi and astral-tag escapes, and
#     printable Unicode preservation.
# ---------------------------------------------------------------------------
test_list_surrogate_and_controls_escaped() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a.conf","component":"demo","installed_at":"2026-01-01 00:00:00"},{"target":"/etc/\ud800","component":"demo2","installed_at":"2026-01-02 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with a surrogate escape in a target"

    local out
    out="$(cat "$sandbox/list.out")"
    assert_contains "Total installed entries: 2" "$out" "--list shows both records with a surrogate target"
    assert_contains "[1] Component: demo | Target: /etc/a.conf | Installed: 2026-01-01 00:00:00" "$out" "--list shows the first record next to a surrogate target"
    assert_contains '[2] Component: demo2 | Target: /etc/\ud800 | Installed: 2026-01-02 00:00:00' "$out" "--list escapes a surrogate in a target"
    assert_contains '\ud800' "$out" "--list stdout contains the literal surrogate escape"
    if cmp -s "$sandbox/before.json" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "--list leaves a surrogate-escape manifest untouched"
    fi
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on a surrogate target" "$sandbox/list.out" "$sandbox/list.err"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a\nb\u001b\u0000.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with control escapes in a target"

    out="$(cat "$sandbox/list.out")"
    assert_contains '\n' "$out" "--list stdout contains the literal newline escape"
    assert_contains '\x1b' "$out" "--list stdout contains the literal ESC escape"
    assert_contains '/etc/a\nb\x1b\x00.conf' "$out" "--list escapes controls in a target on one row"
    assert_no_match_in_files '\[99\]' "--list must not forge an extra row from control escapes" "$sandbox/list.out"
    if cmp -s "$sandbox/before.json" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "--list leaves a control-escape manifest untouched"
    fi
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on control escapes" "$sandbox/list.out" "$sandbox/list.err"

    local byte_rc=0
    python3 -c 'import sys; d = open(sys.argv[1], "rb").read(); sys.exit(1 if (b"\x00" in d or b"\x1b" in d) else 0)' "$sandbox/list.out" || byte_rc=$?
    assert_eq "0" "$byte_rc" "--list must not write raw NUL or ESC bytes for escaped controls"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/a\\nb","component":"demo","installed_at":"2026-01-01 00:00:00"},{"target":"/etc/a\nb","component":"demo2","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with a literal backslash and a newline in targets"

    out="$(cat "$sandbox/list.out")"
    assert_contains "Total installed entries: 2" "$out" "--list shows both records with backslash and newline targets"
    assert_contains '[1] Component: demo | Target: /etc/a\\nb | Installed: 2026-01-01 00:00:00' "$out" "--list escapes a literal backslash as a double backslash"
    assert_contains '[2] Component: demo2 | Target: /etc/a\nb | Installed: 2026-01-01 00:00:00' "$out" "--list escapes a newline as a single-backslash escape"
    if cmp -s "$sandbox/before.json" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "--list leaves a backslash-newline manifest untouched"
    fi
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on backslash and newline targets" "$sandbox/list.out" "$sandbox/list.err"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/x\u0085  [99] Component: forged | Target: /etc/evil","component":"demo","installed_at":"2026-01-01 00:00:00"},{"target":"/etc/x\u009b\u2028\u2029\u202e\u200e\u2066\u2060\ufeff\u061c\udb40\udc01y","component":"demo2","installed_at":"2026-01-02 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with C1, Zl/Zp, and bidi escapes in targets"

    out="$(cat "$sandbox/list.out")"
    assert_contains "Total installed entries: 2" "$out" "--list shows both records with C1 and bidi targets"
    assert_contains '[1] Component: demo | Target: /etc/x\u0085  [99] Component: forged | Target: /etc/evil | Installed: 2026-01-01 00:00:00' "$out" "--list escapes a C1 control without forging a row"
    assert_contains '[2] Component: demo2 | Target: /etc/x\u009b\u2028\u2029\u202e\u200e\u2066\u2060\ufeff\u061c\U000e0001y | Installed: 2026-01-02 00:00:00' "$out" "--list escapes C1, Zl/Zp, bidi, and astral-tag characters"
    if cmp -s "$sandbox/before.json" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "--list leaves a C1 and bidi manifest untouched"
    fi
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on C1 and bidi targets" "$sandbox/list.out" "$sandbox/list.err"

    byte_rc=0
    python3 -c 'import sys; d = open(sys.argv[1], "rb").read(); bad = [b"\xc2\x85", b"\xc2\x9b", b"\xe2\x80\xa8", b"\xe2\x80\xa9", b"\xe2\x80\xae", b"\xe2\x80\x8e", b"\xe2\x81\xa6", b"\xe2\x81\xa0", b"\xef\xbb\xbf", b"\xd8\x9c", b"\xf3\xa0\x80\x81", b"\n  [99]"]; sys.exit(1 if any(s in d for s in bad) else 0)' "$sandbox/list.out" || byte_rc=$?
    assert_eq "0" "$byte_rc" "--list must not write raw C1, Zl/Zp, bidi, or forged-row bytes"

    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/caf\u00e9-\u4e2d\u6587-\ud83d\ude00.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    LC_ALL=C PYTHONUTF8=1 \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list \
        > "$sandbox/list.out" 2> "$sandbox/list.err" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with printable Unicode escapes in a target"

    byte_rc=0
    python3 -c 'import sys; d = open(sys.argv[1], "rb").read(); present = [b"\xc3\xa9", b"\xe4\xb8\xad\xe6\x96\x87", b"\xf0\x9f\x98\x80"]; absent = [b"\\u00e9", b"\\u4e2d", b"\\U0001f600"]; sys.exit(0 if all(s in d for s in present) and all(s not in d for s in absent) else 1)' "$sandbox/list.out" || byte_rc=$?
    assert_eq "0" "$byte_rc" "--list preserves printable Unicode as raw UTF-8"
    if cmp -s "$sandbox/before.json" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "--list leaves a printable-Unicode manifest untouched"
    fi
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on printable Unicode" "$sandbox/list.out" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 25. backup-restore.sh --list with services/groups of the wrong type
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_services_groups_wrong_type() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"2.0","records":[],"services":{},"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "services is not a list"

    printf '%s\n' '{"version":"2.0","records":[],"services":[],"groups":"x"}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "groups is not a list"
}

# ---------------------------------------------------------------------------
# 26. backup-restore.sh --list with invalid UTF-8 bytes in the manifest
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_invalid_utf8_manifest() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[{"target":"/etc/\xff.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 27. backup-restore.sh --list with a non-regular manifest path (a
#     directory, a dangling symlink, then a FIFO) fails without
#     claiming the manifest may be corrupt
# ---------------------------------------------------------------------------
test_list_nonregular_manifest() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest/install-manifest.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "1" "$rc" "--list fails when the manifest path is a directory"
    if [ -f "$sandbox/list.out" ] && [ ! -s "$sandbox/list.out" ]; then
        ok
    else
        fail "--list must not print a listing to stdout when the manifest is a directory"
    fi
    assert_contains "not a regular file" "$(cat "$sandbox/list.err")" "--list reports a directory manifest is not a regular file"
    assert_no_match_in_files 'No install manifest' "--list must not claim a directory manifest is missing" "$sandbox/list.err"
    assert_no_match_in_files 'may be corrupt' "--list must not call a directory manifest corrupt" "$sandbox/list.err"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback for a directory manifest" "$sandbox/list.out" "$sandbox/list.err"

    rm -rf "$sandbox/manifest/install-manifest.json"
    ln -s "$sandbox/no-such-target" "$sandbox/manifest/install-manifest.json"

    rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "1" "$rc" "--list fails when the manifest path is a dangling symlink"
    if [ -f "$sandbox/list.out" ] && [ ! -s "$sandbox/list.out" ]; then
        ok
    else
        fail "--list must not print a listing to stdout when the manifest is a dangling symlink"
    fi
    assert_contains "not a regular file" "$(cat "$sandbox/list.err")" "--list reports a dangling-symlink manifest is not a regular file"
    assert_no_match_in_files 'No install manifest' "--list must not claim a dangling-symlink manifest is missing" "$sandbox/list.err"
    assert_no_match_in_files 'may be corrupt' "--list must not call a dangling-symlink manifest corrupt" "$sandbox/list.err"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback for a dangling-symlink manifest" "$sandbox/list.out" "$sandbox/list.err"

    rm -f "$sandbox/manifest/install-manifest.json"
    mkfifo "$sandbox/manifest/install-manifest.json"

    rc=0
    timeout 5 env \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list \
        > "$sandbox/list.out" 2> "$sandbox/list.err" || rc=$?
    assert_eq "1" "$rc" "--list fails when the manifest path is a FIFO"
    if [ -f "$sandbox/list.out" ] && [ ! -s "$sandbox/list.out" ]; then
        ok
    else
        fail "--list must not print a listing to stdout when the manifest is a FIFO"
    fi
    assert_contains "not a regular file" "$(cat "$sandbox/list.err")" "--list reports a FIFO manifest is not a regular file"
    assert_no_match_in_files 'No install manifest' "--list must not claim a FIFO manifest is missing" "$sandbox/list.err"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback for a FIFO manifest" "$sandbox/list.out" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 28. backup-restore.sh --list without python3 fails closed
# ---------------------------------------------------------------------------
test_list_no_python_fallback() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"

    local rc=0
    run_list_no_python "$sandbox" || rc=$?
    assert_eq "1" "$rc" "--list fails when python3 is not found"
    if [ -f "$sandbox/list.out" ] && [ ! -s "$sandbox/list.out" ]; then
        ok
    else
        fail "--list must not print a listing to stdout when python3 is not found"
    fi

    local err=""
    if [ -f "$sandbox/list.err" ]; then
        err="$(cat "$sandbox/list.err")"
    else
        fail "--list must produce stderr output when python3 is not found (missing: '$sandbox/list.err')"
    fi
    assert_contains "python3 not found" "$err" "--list reports python3 is not found"
    assert_no_match_in_files 'may be corrupt' "--list must not call the manifest corrupt when python3 is absent" "$sandbox/list.err"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback when python3 is absent" "$sandbox/list.out" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 29. backup-restore.sh --list reports the manifest listing before a
#     backup-directory ls failure, then fails with a clear error
# ---------------------------------------------------------------------------
test_list_backup_ls_failure() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/fakebin"
    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    printf '#!/bin/sh\nexit 2\n' > "$sandbox/fakebin/ls"
    chmod +x "$sandbox/fakebin/ls"

    local rc=0
    PATH="$sandbox/fakebin:$PATH" \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list \
        > "$sandbox/list.out" 2> "$sandbox/list.err" || rc=$?
    assert_eq "1" "$rc" "--list fails when listing the backup directory fails"
    assert_contains "Total installed entries: 1" "$(cat "$sandbox/list.out")" "--list shows the manifest before the backup ls failure"
    assert_contains "Failed to list backup directory" "$(cat "$sandbox/list.err")" "--list reports the backup directory listing failure"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback when ls fails" "$sandbox/list.out" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 30. backup-restore.sh --list with raw UTF-8 bytes in a target still
#     lists under the C locale with coercion/UTF-8 mode disabled
# ---------------------------------------------------------------------------
test_list_raw_utf8_ascii_locale() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[{"target":"/etc/caf\xc3\xa9.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"

    local rc=0
    LC_ALL=C PYTHONCOERCECLOCALE=0 PYTHONUTF8=0 \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list \
        > "$sandbox/list.out" 2> "$sandbox/list.err" || rc=$?
    assert_eq "0" "$rc" "--list succeeds with raw UTF-8 under the C locale"

    local out
    out="$(cat "$sandbox/list.out")"
    assert_contains "Total installed entries: 1" "$out" "--list shows the record count for a raw UTF-8 target"
    assert_contains '/etc/caf\xe9.conf' "$out" "--list shows the raw UTF-8 target escaped under the C locale"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not raise a Python traceback on a raw UTF-8 target" "$sandbox/list.out" "$sandbox/list.err"
    assert_no_match_in_files '\\u00e9' "--list must not field-escape é (ASCII encode step owns the fallback)" "$sandbox/list.out"
}

# ---------------------------------------------------------------------------
# 31. backup-restore.sh --list write failures (/dev/full, closed stdout,
#     broken pipe) fail cleanly without a traceback or a corrupt claim
# ---------------------------------------------------------------------------
test_list_write_failures() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"

    local rc=0
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list \
        > /dev/full 2> "$sandbox/list.err" || rc=$?
    assert_eq "1" "$rc" "--list fails when stdout is /dev/full"
    assert_contains "Failed to write manifest listing" "$(cat "$sandbox/list.err")" "--list reports the /dev/full write failure"
    assert_no_match_in_files 'may be corrupt' "--list must not call the manifest corrupt on a /dev/full write failure" "$sandbox/list.err"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback on a /dev/full write failure" "$sandbox/list.err"

    rc=0
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list >&- 2> "$sandbox/list.err" || rc=$?
    assert_eq "1" "$rc" "--list fails when stdout is closed"
    assert_contains "Failed to write manifest listing" "$(cat "$sandbox/list.err")" "--list reports the closed-stdout write failure"
    assert_no_match_in_files 'may be corrupt' "--list must not call the manifest corrupt on a closed-stdout write failure" "$sandbox/list.err"
    assert_no_match_in_files 'Traceback|SyntaxError' "--list must not print a Python traceback on a closed-stdout write failure" "$sandbox/list.err"

    python3 -c 'import json, sys; records = [{"target": "/etc/" + "x" * 200 + "/" + str(i), "component": "demo", "installed_at": "2026-01-01 00:00:00"} for i in range(2000)]; json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(sys.argv[1], "w"))' "$sandbox/manifest/install-manifest.json"
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash "$REPO_ROOT/scripts/backup-restore.sh" --list 2> "$sandbox/list.err" | head -n 1 > "$sandbox/list.out"
    rc=${PIPESTATUS[0]}
    assert_eq "1" "$rc" "--list fails when stdout is a broken pipe"
    assert_contains "Total installed entries: 2000" "$(cat "$sandbox/list.out")" "--list shows the first line before the broken pipe"
    assert_no_match_in_files 'Traceback|Exception ignored|may be corrupt|Failed to write manifest listing' "--list must fail silently on a broken pipe" "$sandbox/list.err"
}

# ---------------------------------------------------------------------------
# 32. backup-restore.sh --list with a BOM-prefixed valid manifest
#     fails cleanly as corrupt (plain utf-8 matches lib/backup.sh readers)
# ---------------------------------------------------------------------------
test_list_bom_manifest() {
    local sandbox
    sandbox="$(mktemp -d /tmp/rollback-test-list-XXXXXX)"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '\357\273\277%s\n' '{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 33. Corrupt-manifest writers fail closed (M1): manifest_has_target,
#     manifest_add_entry, manifest_add_service and manifest_add_group
#     preserve the original bytes, write a diagnostic copy when
#     writable, report on stderr, and return nonzero instead of
#     resetting the manifest to empty. A missing manifest keeps its
#     previous not-yet-created behavior.
# ---------------------------------------------------------------------------
test_corrupt_manifest_writers_fail_closed() {
    local sandbox="/tmp/rollback-test-corrupt-writers"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/etc" "$sandbox/stub"
    printf '{ not json\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  *) exit 1 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err"; echo $? > "$2/has.rc"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "" 2> "$2/entry.err"; echo $? > "$2/entry.rc"
        manifest_add_service "demo.service" "demo" 2> "$2/service.err"; echo $? > "$2/service.rc"
        manifest_add_group "plugdev" "testuser" "demo" 2> "$2/group.err"; echo $? > "$2/group.rc"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo" 2> "$2/aware.err"; echo $? > "$2/aware.rc"
        exit 0
    '

    assert_eq "2" "$(cat "$sandbox/has.rc")" "corrupt manifest: manifest_has_target returns 2 (distinct from absent=1)"
    assert_contains "corrupt/unreadable" "$(cat "$sandbox/has.err")" "corrupt manifest: manifest_has_target reports on stderr"
    assert_contains "refusing to rely on it" "$(cat "$sandbox/has.err")" "corrupt manifest: manifest_has_target preserves original bytes wording"
    local rc_name rc_val
    for rc_name in entry service group aware; do
        rc_val="$(cat "$sandbox/$rc_name.rc")"
        if [ "$rc_val" != "0" ]; then
            ok
        else
            fail "corrupt manifest: $rc_name writer must return nonzero (got 0)"
        fi
        assert_contains "corrupt/unreadable" "$(cat "$sandbox/$rc_name.err")" "corrupt manifest: $rc_name reports on stderr"
    done
    if cmp -s "$sandbox/before.json" "$sandbox/manifest/install-manifest.json"; then
        ok
    else
        fail "corrupt manifest: writers must leave the original bytes untouched"
    fi
    local diag_count
    diag_count="$(find "$sandbox/manifest" -maxdepth 1 -name 'install-manifest.json.corrupt.*' -print 2> /dev/null | wc -l)"
    if [ "$diag_count" -ge 1 ]; then
        ok
    else
        fail "corrupt manifest: a diagnostic .corrupt.* copy must be written next to the manifest"
    fi
    local diag_ok=0 diag_file=""
    for diag_file in "$sandbox"/manifest/install-manifest.json.corrupt.*; do
        if [ -f "$diag_file" ] && cmp -s "$sandbox/before.json" "$diag_file"; then
            diag_ok=1
        fi
    done
    assert_eq "1" "$diag_ok" "corrupt manifest: diagnostic copy preserves the original bytes"

    # Wrong-shape fixture: valid JSON object, but "records" is an
    # object instead of a list — equally fail-closed, bytes preserved.
    local sandbox3="/tmp/rollback-test-wrongshape-writers"
    rm -rf "$sandbox3"
    mkdir -p "$sandbox3/backups" "$sandbox3/manifest" "$sandbox3/stub"
    printf '{"version":"2.0","records":{},"services":[],"groups":[]}\n' > "$sandbox3/manifest/install-manifest.json"
    cp "$sandbox3/manifest/install-manifest.json" "$sandbox3/before.json"
    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  *) exit 1 ;;\nesac\n' > "$sandbox3/stub/systemctl"
    chmod +x "$sandbox3/stub/systemctl"
    run_sandboxed "$sandbox3" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_has_target "/etc/demo.conf" 2> "$2/has.err"; echo $? > "$2/has.rc"
        manifest_add_entry "/etc/demo.conf" "demo" "0" "" 2> "$2/entry.err"; echo $? > "$2/entry.rc"
        manifest_add_service "demo.service" "demo" 2> "$2/service.err"; echo $? > "$2/service.rc"
        exit 0
    '
    assert_eq "2" "$(cat "$sandbox3/has.rc")" "wrong-shape manifest: manifest_has_target returns 2"
    local ws_name ws_val
    for ws_name in entry service; do
        ws_val="$(cat "$sandbox3/$ws_name.rc")"
        if [ "$ws_val" != "0" ]; then
            ok
        else
            fail "wrong-shape manifest: $ws_name writer must return nonzero (got 0)"
        fi
        assert_contains "is not a list" "$(cat "$sandbox3/$ws_name.err")" "wrong-shape manifest: $ws_name names the bad shape on stderr"
    done
    if cmp -s "$sandbox3/before.json" "$sandbox3/manifest/install-manifest.json"; then
        ok
    else
        fail "wrong-shape manifest: writers must leave the original bytes untouched"
    fi

    # Missing manifest: unchanged not-yet-created behavior — has_target
    # is rc 1 with no corrupt diagnostic, and add_entry creates a valid
    # manifest recording the entry.
    local sandbox2="/tmp/rollback-test-missing-manifest"
    rm -rf "$sandbox2"
    mkdir -p "$sandbox2/backups" "$sandbox2/manifest"
    run_sandboxed "$sandbox2" '
        source "$1/lib/backup.sh"
        manifest_has_target "/etc/demo.conf" 2> "$2/has.err"; echo $? > "$2/has.rc"
        manifest_add_entry "/etc/demo.conf" "demo" "0" "" 2> "$2/entry.err"; echo $? > "$2/entry.rc"
        exit 0
    '
    assert_eq "1" "$(cat "$sandbox2/has.rc")" "missing manifest: manifest_has_target returns 1"
    if [ ! -s "$sandbox2/has.err" ]; then
        ok
    else
        fail "missing manifest: manifest_has_target must not print a corrupt diagnostic"
    fi
    assert_eq "0" "$(cat "$sandbox2/entry.rc")" "missing manifest: manifest_add_entry still creates the manifest"
    local recorded
    recorded="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$sandbox2/manifest/install-manifest.json")"
    assert_eq "1" "$recorded" "missing manifest: entry recorded in the newly created manifest"
}

# ---------------------------------------------------------------------------
# 34. backup_file cp failure fails closed (reviewer blocker): a failing
#     sudo cp via backup_file_manifest_aware returns nonzero, makes no
#     "Backed up" success claim, records no manifest entry (certainly
#     none with a bogus backup_path), and the caller flow leaves the
#     target untouched. The stub sudo fails only `cp` and execs the
#     real command for everything else.
# ---------------------------------------------------------------------------
test_backup_cp_failure_fails_closed() {
    local sandbox="/tmp/rollback-test-backup-cp-fail"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/etc" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    printf '#!/usr/bin/env bash\nif [ "${1:-}" = "cp" ]; then\n    echo "fake sudo cp failure" >&2\n    exit 1\nfi\nexec "$@"\n' > "$sandbox/stub/sudo"
    chmod +x "$sandbox/stub/sudo"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        if backup_file_manifest_aware "$2/etc/demo.conf" "demo" > "$2/aware.out" 2> "$2/aware.err"; then
            echo "CUSTOM" > "$2/etc/demo.conf"
            echo 0 > "$2/aware.rc"
        else
            echo $? > "$2/aware.rc"
        fi
        exit 0
    '

    local rc_val
    rc_val="$(cat "$sandbox/aware.rc")"
    if [ "$rc_val" != "0" ]; then
        ok
    else
        fail "backup cp failure: backup_file_manifest_aware must return nonzero (got 0)"
    fi
    : >> "$sandbox/log.txt"
    local combined=""
    combined="$(cat "$sandbox/aware.out" "$sandbox/aware.err" "$sandbox/log.txt" 2> /dev/null || true)"
    assert_contains "Failed to back up" "$combined" "backup cp failure: honest failure diagnostic"
    assert_no_match_in_files 'Backed up existing file' "backup cp failure: no Backed up success claim" "$sandbox/aware.out" "$sandbox/aware.err" "$sandbox/log.txt"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "backup cp failure: target unchanged (caller did not overwrite)"
    local record_count="-1"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        record_count="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json" 2> /dev/null || echo parse-failed)"
    else
        record_count="0"
    fi
    assert_eq "0" "$record_count" "backup cp failure: no manifest record (no bogus backup_path)"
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
test_list_missing_records
test_list_mixed_valid_then_nonobject_record
test_list_bad_field_types
test_list_legacy_record_without_optional_fields
test_list_surrogate_and_controls_escaped
test_list_services_groups_wrong_type
test_list_invalid_utf8_manifest
test_list_nonregular_manifest
test_list_no_python_fallback
test_list_backup_ls_failure
test_list_raw_utf8_ascii_locale
test_list_write_failures
test_list_bom_manifest
test_corrupt_manifest_writers_fail_closed
test_backup_cp_failure_fails_closed

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
