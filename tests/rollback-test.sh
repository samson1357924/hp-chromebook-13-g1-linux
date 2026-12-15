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
SKIP=0

# Sandboxes are unique per run (mktemp -d) and removed by the EXIT trap, so
# a rerun after a sudo run never trips over root-owned leftovers and
# concurrent runs cannot delete each other's directories.
CLEANUP_DIRS=()
cleanup() {
    local dir
    for dir in "${CLEANUP_DIRS[@]}"; do
        [ -n "$dir" ] || continue
        sudo rm -rf -- "$dir" 2> /dev/null || true
    done
}
trap cleanup EXIT

make_sandbox() {
    # $1=variable name to receive the path. Deliberately not a command
    # substitution: that runs in a subshell, where CLEANUP_DIRS+= would be
    # lost and the EXIT trap would never remove the directory.
    local dir
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rollback-test-XXXXXX")"
    CLEANUP_DIRS+=("$dir")
    printf -v "$1" '%s' "$dir"
}

as_root() {
    # Sandbox files created by backup.sh under sudo are root-owned; only
    # escalate when the suite itself is not already running as root.
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

skip() {
    # $1=reason. Counted so an environment-limited check is distinguishable
    # from a pass in the summary.
    echo "SKIP: $1"
    SKIP=$((SKIP + 1))
}

run_test() {
    # $1=test function. errexit is off for the whole body so one broken test
    # cannot abort the suite, but that alone would mask a mid-test failure
    # followed by a successful command. With errtrace enabled the ERR trap
    # is inherited by functions and records the first unexpected failure;
    # expected-failure idioms (cmd || ..., if ! cmd, conditions) never
    # trigger ERR, so there are no false positives.
    local rc=0 err_rc=0 prev_errtrace=0 prev_err_trap
    prev_err_trap="$(trap -p ERR)"
    case "$-" in
        *E*) prev_errtrace=1 ;;
    esac
    set -E
    trap 'err_rc=99' ERR
    set +e
    "$1"
    rc=$?
    set -e
    trap - ERR
    if [ -n "$prev_err_trap" ]; then
        eval "$prev_err_trap"
    fi
    if [ "$prev_errtrace" -eq 0 ]; then
        set +E
    fi
    if [ "$rc" -eq 0 ] && [ "$err_rc" -ne 0 ]; then
        rc=$err_rc
    fi
    if [ "$rc" -ne 0 ]; then
        fail "$1 aborted with rc=$rc"
    fi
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

assert_recorded_target() {
    # $1=manifest $2=target $3=message - exact list membership; a substring
    # check would accept libfprint-2.so.2 as a match for libfprint-2.so.2.0.0.
    if python3 -c '
import json, sys
records = json.load(open(sys.argv[1])).get("records", [])
sys.exit(0 if any(isinstance(r, dict) and r.get("target") == sys.argv[2] for r in records) else 1)
' "$1" "$2"; then
        ok
    else
        fail "$3 (missing target: '$2')"
    fi
}

manifest_tmp_leftover_count() {
    # $1=sandbox; prints the count of leftover manifest temp files
    # (unique mkstemp temps and legacy fixed .tmp paths).
    find "$1/manifest" \( -name '.install-manifest-*' -o -name '*.tmp*' \) 2> /dev/null | wc -l | tr -d ' '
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

manifest_service_state() {
    # $1=sandbox $2=unit; prints "<was_enabled>|<was_active>" for the
    # first service entry for $2, or NOSERVICE/NOMANIFEST.
    python3 -c '
import json, os, sys
mp, name = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    print("NOMANIFEST")
    raise SystemExit
for s in json.load(open(mp)).get("services", []):
    if isinstance(s, dict) and s.get("name") == name:
        print("%s|%s" % (s.get("was_enabled"), s.get("was_active")))
        raise SystemExit
print("NOSERVICE")
' "$1/manifest/install-manifest.json" "$2"
}

manifest_service_entries_raw() {
    # $1=manifest path $2=unit $3=component; prints a canonical JSON dump
    # of every dict service entry matching the unit/component regardless
    # of schema validity, so tests can assert malformed or duplicate
    # records were preserved verbatim.
    python3 -c '
import json, sys
mp, unit, comp = sys.argv[1:4]
data = json.load(open(mp))
matches = [
    s for s in data.get("services", [])
    if isinstance(s, dict)
    and s.get("name") == unit
    and s.get("component") == comp
]
print(json.dumps(matches, sort_keys=True))
' "$1" "$2" "$3"
}

assert_not_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpected: '$1')"
    else
        ok
    fi
}

install_sudo_shim() {
    # $1=sandbox: a sudo that just runs the command, so PATH-pinned stubs
    # (systemctl/gpasswd) are honored inside rollback's python subprocesses.
    mkdir -p "$1/stub"
    cat > "$1/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    case "${1:-}" in
        -n) shift ;;
        -u) shift 2 ;;
        *) break ;;
    esac
done
exec "$@"
EOF
    chmod +x "$1/stub/sudo"
}

install_ec_stubs() {
    # $1=sandbox: stubs so install/uninstall_ec_tools never touch the real
    # system; every invocation is appended to ${STUB_CALL_LOG}.
    mkdir -p "$1/stub"
    local cmd
    for cmd in install tee udevadm usermod groupadd chmod gpasswd rm; do
        cat > "$1/stub/$cmd" << EOF
#!/usr/bin/env bash
printf '%s\n' "$cmd \$*" >> "\${STUB_CALL_LOG:-/dev/null}"
exit 0
EOF
        chmod +x "$1/stub/$cmd"
    done
    cat > "$1/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "systemctl $*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    is-enabled) echo enabled ;;
    is-active) echo active ;;
esac
exit 0
EOF
    chmod +x "$1/stub/systemctl"
    cat > "$1/stub/id" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "id $*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    -nG) printf '%s\n' "${STUB_USER_GROUPS:-users}" ;;
esac
exit 0
EOF
    chmod +x "$1/stub/id"
    cat > "$1/stub/getent" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "getent $*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    group) exit 0 ;;
    passwd) printf 'testuser:x:1000:1000::/home/testuser:/bin/bash\n' ;;
esac
exit 0
EOF
    chmod +x "$1/stub/getent"
    # pretend no udev rule references the group (this host may have real ones)
    cat > "$1/stub/grep" << 'EOF'
#!/usr/bin/env bash
case "$*" in
    *"/etc/udev/rules.d/"*) exit 1 ;;
esac
exec /bin/grep "$@"
EOF
    chmod +x "$1/stub/grep"
    install_sudo_shim "$1"
}

install_systemctl_stub() {
    # $1=sandbox: succeeds for every verb (with real state tokens) and logs
    # each invocation to ${STUB_SYSTEMCTL_LOG:-/dev/null}.
    mkdir -p "$1/stub"
    cat > "$1/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
case "${1:-}" in
    is-enabled) echo enabled ;;
    is-active) echo active ;;
    cat) echo "[Unit]" ;;
esac
exit 0
EOF
    chmod +x "$1/stub/systemctl"
}

install_gpasswd_stub() {
    # $1=sandbox [$2=exit code]: logs invocations so tests can prove the
    # real group database was never touched.
    mkdir -p "$1/stub"
    cat > "$1/stub/gpasswd" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\${STUB_GPASSWD_LOG:-/dev/null}"
exit ${2:-0}
EOF
    chmod +x "$1/stub/gpasswd"
}

install_systemctl_state_stub() {
    # $1=sandbox: systemctl whose per-verb result comes from STUB_<VERB>_RC
    # and STUB_<VERB>_OUT (is-enabled defaults to disabled/rc1, is-active to
    # inactive/rc3). Logs every invocation to STUB_SYSTEMCTL_LOG.
    mkdir -p "$1/stub"
    cat > "$1/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
if [ "${STUB_SLEEP_VERB:-}" = "${1:-}" ]; then
    sleep "${STUB_SLEEP_SECONDS:-2}"
fi
case "${1:-}" in
    cat)
        printf '%s\n' "${STUB_CAT_OUT-[Unit]}"
        printf '%s' "${STUB_CAT_ERR:-}" >&2
        exit "${STUB_CAT_RC:-0}"
        ;;
    is-enabled)
        printf '%s\n' "${STUB_IS_ENABLED_OUT-disabled}"
        printf '%s' "${STUB_IS_ENABLED_ERR:-}" >&2
        exit "${STUB_IS_ENABLED_RC:-1}"
        ;;
    is-active)
        printf '%s\n' "${STUB_IS_ACTIVE_OUT-inactive}"
        printf '%s' "${STUB_IS_ACTIVE_ERR:-}" >&2
        exit "${STUB_IS_ACTIVE_RC:-3}"
        ;;
    enable) exit "${STUB_ENABLE_RC:-0}" ;;
    disable) exit "${STUB_DISABLE_RC:-0}" ;;
    start) exit "${STUB_START_RC:-0}" ;;
    stop) exit "${STUB_STOP_RC:-0}" ;;
    daemon-reload) exit "${STUB_DAEMON_RELOAD_RC:-0}" ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "$1/stub/systemctl"
}

install_manifest_replace_guard() {
    # $1=sandbox: python3 stub running the real interpreter under an
    # os.replace guard. Manifest replaces (the "-c" argv[1] path, matched
    # exactly plus the install-manifest.json suffix fallback) are counted
    # per process and logged to FAIL_GUARD_LOG with an "engaged" marker
    # for the rollback "-c" invocation; the Nth raises OSError(EIO) when
    # FAIL_MANIFEST_REPLACE_N is set (0/absent = never). Restore replaces
    # pass through untouched. The sudo shim keeps the stub on PATH.
    local real_python
    real_python="$(command -v python3)"
    mkdir -p "$1/stub"
    install_sudo_shim "$1"
    cat > "$1/stub/python3" << EOF
#!/usr/bin/env bash
export FAIL_GUARD_MANIFEST="$1/manifest/install-manifest.json"
exec "$real_python" "$1/stub/python-replace-guard.py" "\$@"
EOF
    cat > "$1/stub/python-replace-guard.py" << 'PYEOF'
import errno
import os
import sys

_manifest = os.environ.get("FAIL_GUARD_MANIFEST", "")
_args = sys.argv[1:]
_is_c = bool(_args) and _args[0] == "-c" and len(_args) > 2
if _is_c and _args[2].endswith("install-manifest.json"):
    _manifest = _args[2]
_log = os.environ.get("FAIL_GUARD_LOG", "")
try:
    _fail_n = int(os.environ.get("FAIL_MANIFEST_REPLACE_N", "0") or "0")
except ValueError:
    _fail_n = 0
_count = 0
_real_replace = os.replace


def _log_line(line):
    if not _log:
        return
    try:
        with open(_log, "a") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def _guarded_replace(src, dst, *args, **kwargs):
    global _count
    try:
        dst_s = os.fsdecode(dst)
    except Exception:
        dst_s = ""
    is_manifest = bool(dst_s) and ((_manifest and dst_s == _manifest)
                                   or (dst_s.endswith("install-manifest.json")
                                       and not dst_s.endswith(".tmp")))
    if not is_manifest:
        return _real_replace(src, dst, *args, **kwargs)
    _count += 1
    inject = _fail_n > 0 and _count == _fail_n
    _log_line("attempt %d dst=%s result=%s" % (_count, dst_s,
              "injected-failure" if inject else "pass-through"))
    if inject:
        raise OSError(errno.EIO, "injected manifest replace failure", dst_s)
    return _real_replace(src, dst, *args, **kwargs)


os.replace = _guarded_replace
if _is_c and _args[2].endswith("install-manifest.json"):
    _log_line("engaged manifest=%s" % _args[2])
if _args and _args[0] == "-c" and len(_args) > 1:
    sys.argv = ["-c"] + _args[2:]
    exec(compile(_args[1], "<string>", "exec"), {"__name__": "__main__"})
else:
    os.execv(sys.executable, [sys.executable] + _args)
PYEOF
    chmod +x "$1/stub/python3"
}

# Sandbox helper: run a backup.sh snippet with sandboxed dirs and an
# ALLOWED_PREFIXES restricted to the sandbox (out-of-scope tests use a
# second fake directory instead of real /etc or /usr). The syscheck
# mutation opt-in is set so caller-level tests (ec/power/audio install
# paths) also run on non-Chell CI hosts instead of only on a real Chell.
run_sandboxed() {
    # $1=sandbox, $2=snippet, remaining args become $3.. in the snippet
    local sandbox="$1"
    shift
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="$sandbox/" \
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

# Run a sandboxed snippet, capturing combined output to $2 and echoing its
# exit code. Lets failure-path tests assert rc!=0 without tripping the
# suite's set -e.
run_sandboxed_capture() {
    # The OR-list is enough to survive errexit; never toggle it globally or
    # a caller's set -e state leaks out of this helper. Extra args become
    # $3.. in the snippet.
    local sandbox="$1" outfile="$2" snippet="$3"
    shift 3
    local rc=0
    run_sandboxed "$sandbox" "$snippet" "$@" > "$outfile" 2>&1 || rc=$?
    echo "$rc"
}

# Bounded variant of run_sandboxed_capture: a manifest path that gets
# opened when it must not (a FIFO would block forever) fails the suite with
# rc=124 instead of hanging it. Delegates to run_sandboxed so the sandbox
# environment lives in exactly one place.
run_sandboxed_timeout() {
    local sandbox="$1" seconds="$2" snippet="$3" wrapped rc=0
    printf -v wrapped 'timeout %s bash -c %q _ "$1" "$2"' "$seconds" "$snippet"
    run_sandboxed "$sandbox" "$wrapped" > "$sandbox/out.txt" 2>&1 || rc=$?
    echo "$rc"
}

# ---------------------------------------------------------------------------
# 1. install -> uninstall of a pre-existing file restores the original bytes
# ---------------------------------------------------------------------------
test_restore_existing() {
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    local i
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
    local sandbox outside
    make_sandbox sandbox
    make_sandbox outside
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$outside/var/log" "$outside/share"
    echo "OUTSIDE-ORIGINAL" > "$outside/var/log/foo.log"
    echo "OUTSIDE-DEMO" > "$outside/share/test-demo.txt"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/in-scope.conf" "demo"
        backup_file_manifest_aware "$3/var/log/foo.log" "demo"
        backup_file_manifest_aware "$3/share/test-demo.txt" "demo"
    ' "$outside"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    local remaining
    remaining="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "2" "$remaining" "out-of-scope targets remain in the manifest"
    assert_eq "OUTSIDE-ORIGINAL" "$(cat "$outside/var/log/foo.log")" "out-of-scope file left untouched"
    if [ -e "$sandbox/etc/in-scope.conf" ]; then
        fail "in-scope created-then-gone record should have been dropped"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 5. symlinks are restored as symlinks
# ---------------------------------------------------------------------------
test_symlink_restore() {
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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

    local manifest="$sandbox/manifest/install-manifest.json"
    assert_recorded_target "$manifest" "$sandbox/root/usr/lib/libfprint-2.so.2.0.0" "plan records the .so.2.0.0"
    assert_recorded_target "$manifest" "$sandbox/root/usr/lib/libfprint-2.so.2" "plan records the soname symlink"
    assert_recorded_target "$manifest" "$sandbox/root/usr/lib/libfprint-2.so" "plan records the .so symlink"
    assert_recorded_target "$manifest" "$sandbox/root/usr/lib/pkgconfig/libfprint-2.pc" "plan records the .pc file"
    assert_recorded_target "$manifest" "$sandbox/root/usr/share/gir-1.0/FPrint-2.0.gir" "plan records the .gir file"
    local records
    records="$(python3 -c 'import json,sys; print(json.dumps([r["target"] for r in json.load(open(sys.argv[1]))["records"]]))' "$manifest")"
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/etc"
    install_sudo_shim "$sandbox"
    install_systemctl_stub "$sandbox"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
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
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '

    local services
    services="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "0" "$services" "service record removed from manifest after rollback"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "file record removed after rollback"
    # Compare as a multiset: the exact call set matters, its order does not.
    # No "cat": a nonzero cat is not proof of anything and is never consulted.
    local expected
    expected="$(printf 'disable demo.service\nstop demo.service' | sort)"
    assert_eq "$expected" "$(sort "$sandbox/systemctl.log")" "service state restored through the stubbed systemctl"
}

# ---------------------------------------------------------------------------
# 8. group membership: record is written with was_member and user
# ---------------------------------------------------------------------------
test_group_manifest() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        # explicit 0 keeps the test hermetic (no id -nG on the host users)
        manifest_add_group "plugdev" "testuser" "demo" "0"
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/etc"
    echo "{\"version\":\"1.0\",\"records\":[{\"target\":\"$sandbox/etc/legacy.conf\",\"component\":\"demo\",\"was_existing\":true}]}" \
        > "$sandbox/manifest/install-manifest.json"
    echo "LEGACY" > "$sandbox/etc/legacy.conf"
    mkdir -p "$sandbox/backups/20260101_000000000000000${sandbox}/etc"
    echo "ORIGINAL" > "$sandbox/backups/20260101_000000000000000${sandbox}/etc/legacy.conf"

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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        # explicit 0 keeps the test independent of the host user database
        manifest_add_group "plugdev" "testuser" "demo" "0"
    '
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        # reinstall: user is now a member (state WE created) - must NOT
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"

    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    is-enabled)
        if [ -e "${STUB_UNIT_STATE_FILE:-}" ]; then echo enabled; exit 0; fi
        echo disabled
        exit 1
        ;;
    is-active)
        if [ -e "${STUB_UNIT_STATE_FILE:-}" ]; then echo active; exit 0; fi
        echo inactive
        exit 3
        ;;
    *) exit 0 ;;
esac
EOF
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    install_sudo_shim "$sandbox"
    install_gpasswd_stub "$sandbox" 1
    # the user is still a member, so the failed removal must keep the record
    printf '#!/usr/bin/env bash\ncase "$1" in -nG) printf "%%s\\n" "cros-testgrp" ;; esac\nexit 0\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_GPASSWD_LOG="$2/gpasswd.log"
        source "$1/lib/backup.sh"
        manifest_add_group "cros-testgrp" "nobody" "demo" "0"
        # stub gpasswd fails while the user is still a member: keep record
        rc=0
        remove_group_membership "cros-testgrp" "nobody" "demo" || rc=$?
        echo "$rc" > "$2/rc"
    '

    local groups
    groups="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"group": "cros-testgrp"' "$groups" "group record kept when gpasswd fails"
    assert_contains "-d nobody cros-testgrp" "$(cat "$sandbox/gpasswd.log")" "gpasswd was invoked through the stub"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "gpasswd failure while still a member must return nonzero"; fi
}

# ---------------------------------------------------------------------------
# 13. failed cp must fail the backup (and a set -e caller) before anything
#     is recorded, leaving the target untouched
# ---------------------------------------------------------------------------
test_backup_cp_failure() {
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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
    make_sandbox sandbox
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
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    rm "$sandbox/etc/demo.conf"
    as_root rm -rf "$sandbox/backups"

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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "CUSTOMIZED" > "$sandbox/etc/demo.conf"
    printf '{invalid json\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  is-enabled) echo disabled; exit 1 ;;\n  is-active) echo inactive; exit 3 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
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
    local sandbox
    make_sandbox sandbox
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

    # legacy manifest without services/groups lists: still tracked
    printf '{"version":"1.0","records":[{"target":"%s/etc/demo.conf","component":"demo","was_existing":true}]}' "$sandbox" \
        > "$sandbox/manifest/install-manifest.json"
    run_has_target
    assert_eq "0" "$(cat "$has_rc_file")" "legacy manifest without lists is tracked (rc=0)"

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
    local sandbox
    make_sandbox sandbox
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

    as_root python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/bad.sock" << 'EOF'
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

    local kept_b kept_a
    kept_b="$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and r.get("target") == sys.argv[2] for r in json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/b.conf")"
    assert_eq "True" "$kept_b" "failed record is retained in the manifest"
    kept_a="$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and r.get("target") == sys.argv[2] for r in json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/a.conf")"
    assert_eq "False" "$kept_a" "successful sibling record must be dropped from the manifest"
}

# ---------------------------------------------------------------------------
# 19. rollback of a component with no matching records warns (rc=0)
# ---------------------------------------------------------------------------
test_rollback_zero_match_warns() {
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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

    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{bad json\n' > "$sandbox/build/meson-info/intro-installed.json"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "invalid install plan JSON must return nonzero (rc=$rc)"; fi
    assert_contains "not valid JSON" "$(cat "$sandbox/out.txt")" "invalid install plan is reported loudly"

    # zero-destination plan {} records nothing and must fail
    make_sandbox sandbox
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
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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
    local sandbox
    make_sandbox sandbox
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
    as_root rm "$v2backup"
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
    local sandbox
    make_sandbox sandbox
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
    make_sandbox sandbox
    mkdir -p "$sandbox/etc/appdir" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIG" > "$sandbox/etc/appdir/inner.txt"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/appdir" "demo"
    '

    local backupdir
    backupdir="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    as_root mkfifo "$backupdir/bad.fifo"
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/a.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/a.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/a.conf"

    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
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

    local kept_target kept_service
    kept_target="$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and r.get("target") == 123 for r in json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "True" "$kept_target" "malformed file record is kept"
    kept_service="$(python3 -c 'import json,sys; print(any(isinstance(s, dict) and s.get("name") == 123 for s in json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "True" "$kept_service" "malformed service record is kept"

    # groups-as-dict: structurally corrupt manifest aborts before mutation
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/a.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/a.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/a.conf"
    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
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
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "groups-as-dict is reported as a corrupt manifest"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "groups-as-dict manifest preserved byte-for-byte"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/a.conf")" "no file mutation when the manifest is structurally corrupt"
}

# ---------------------------------------------------------------------------
# 26. service restore failure for a unit that still exists: logged, the
#     service record is kept, the run fails, files are still processed
# ---------------------------------------------------------------------------
test_service_restore_failure() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    printf '#!/usr/bin/env bash\ncase "$1" in\n  cat) exit 0 ;;\n  enable) echo "stub systemctl: enable denied" >&2; exit 1 ;;\n  *) exit 0 ;;\nesac\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"
    install_sudo_shim "$sandbox"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/demo.conf"

    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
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
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '

    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    as_root rm -rf "$sandbox/backups"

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
    local sandbox
    make_sandbox sandbox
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
# 29. was_existing must be a REAL boolean: null/0/missing/"false"/1 never
#     unlink, rmtree or overwrite; the record is kept, rc=1, and a valid
#     sibling record is still restored. A directory target is included.
# ---------------------------------------------------------------------------
test_was_existing_variants() {
    local variant sandbox manifest target rc kept dropped
    for variant in null zero missing string_false one backup_path_numeric contradictory; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "ORIGINAL" > "$target"
        echo "SIBLING-ORIGINAL" > "$sandbox/etc/sibling.conf"

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
            backup_file_manifest_aware "$2/etc/sibling.conf" "demo"
        '
        echo "CUSTOM" > "$target"
        echo "SIBLING-CUSTOM" > "$sandbox/etc/sibling.conf"

        as_root python3 - "$manifest" "$variant" "$target" << 'EOF'
import json, sys
mp, variant, target = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        if variant == "missing":
            del r["was_existing"]
        elif variant == "string_false":
            r["was_existing"] = "false"
        elif variant == "null":
            r["was_existing"] = None
        elif variant == "zero":
            r["was_existing"] = 0
        elif variant == "one":
            r["was_existing"] = 1
        elif variant == "backup_path_numeric":
            r["backup_path"] = 123
        elif variant == "contradictory":
            # created file, yet a real original backup is recorded
            r["was_existing"] = False
json.dump(d, open(mp, "w"), indent=2)
EOF

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "record variant $variant must fail the rollback (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "record variant $variant must not remove/overwrite the target"
        assert_eq "SIBLING-ORIGINAL" "$(cat "$sandbox/etc/sibling.conf")" "valid sibling restored despite $variant"
        kept="$(python3 -c 'import json,sys; print(any(r.get("target") == sys.argv[2] for r in json.load(open(sys.argv[1]))["records"]))' "$manifest" "$target")"
        assert_eq "True" "$kept" "record variant $variant kept"
        dropped="$(python3 -c 'import json,sys; print(any(r.get("target") == sys.argv[2] for r in json.load(open(sys.argv[1]))["records"]))' "$manifest" "$sandbox/etc/sibling.conf")"
        assert_eq "False" "$dropped" "successful sibling dropped despite $variant"
    done

    # directory target with a non-boolean or contradictory was_existing must
    # never be rmtree'd
    for variant in null zero string_false one contradictory; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/appdir"
        mkdir -p "$target" "$sandbox/backups" "$sandbox/manifest"
        echo "INNER-ORIGINAL" > "$target/inner.txt"

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/appdir" "demo"
        '
        echo "INNER-CUSTOM" > "$target/inner.txt"

        as_root python3 - "$manifest" "$target" "$variant" << 'EOF'
import json, sys
mp, target, variant = sys.argv[1:4]
value = {"null": None, "zero": 0, "string_false": "false", "one": 1, "contradictory": False}[variant]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["was_existing"] = value
json.dump(d, open(mp, "w"), indent=2)
EOF

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "directory with was_existing=$variant must fail the rollback (rc=$rc)"; fi
        assert_eq "INNER-CUSTOM" "$(cat "$target/inner.txt")" "directory target not removed for was_existing=$variant"
        if [ -d "$target" ]; then ok; else fail "directory target must survive was_existing=$variant"; fi
        kept="$(python3 -c 'import json,sys; print(any(r.get("target") == sys.argv[2] for r in json.load(open(sys.argv[1]))["records"]))' "$manifest" "$target")"
        assert_eq "True" "$kept" "directory record kept for was_existing=$variant"
    done

    # positive controls: was_existing false with no original backup (""
    # or missing key) still means "created by us" and is deleted with rc 0
    for variant in empty_path no_key; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/created.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/created.conf" "demo"
        '
        echo "CREATED" > "$target"
        if [ "$variant" = "no_key" ]; then
            as_root python3 - "$manifest" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
del d["records"][0]["backup_path"]
json.dump(d, open(mp, "w"), indent=2)
EOF
        fi
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$rc" "false+$variant control still rolls back (rc=0)"
        if [ ! -e "$target" ]; then ok; else fail "false+$variant control must still delete the created file"; fi
    done

    # contradictory record is untrusted for the validators too
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest"
    printf '{"version":"2.0","records":[{"target":"%s/etc/demo.conf","component":"demo","was_existing":false,"backup_path":"/some/backup"}],"services":[],"groups":[]}\n' "$sandbox" \
        > "$sandbox/manifest/install-manifest.json"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rc=0
        manifest_validate || rc=$?
        echo "$rc" > "$2/validate.rc"
        rc=0
        manifest_has_target "$2/etc/demo.conf" || rc=$?
        echo "$rc" > "$2/has.rc"
    '
    assert_eq "2" "$(cat "$sandbox/validate.rc")" "manifest_validate rejects the contradictory record (rc=2)"
    assert_eq "2" "$(cat "$sandbox/has.rc")" "manifest_has_target rejects the contradictory record (rc=2)"
}

# ---------------------------------------------------------------------------
# 29b. record identifiers must be non-empty strings: empty/numeric/missing
#      target or component never mutates anything, keeps the record and
#      fails the run while a valid sibling is still restored
# ---------------------------------------------------------------------------
test_record_identifier_variants() {
    local variant sandbox manifest target rc kept count
    for variant in target_empty target_numeric component_empty component_numeric component_missing; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "ORIGINAL" > "$target"
        echo "SIBLING-ORIGINAL" > "$sandbox/etc/sibling.conf"

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
            backup_file_manifest_aware "$2/etc/sibling.conf" "demo"
        '
        echo "CUSTOM" > "$target"
        echo "SIBLING-CUSTOM" > "$sandbox/etc/sibling.conf"

        as_root python3 - "$manifest" "$variant" "$target" << 'EOF'
import json, sys
mp, variant, target = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        if variant == "target_empty":
            r["target"] = ""
        elif variant == "target_numeric":
            r["target"] = 123
        elif variant == "component_empty":
            r["component"] = ""
        elif variant == "component_numeric":
            r["component"] = 123
        elif variant == "component_missing":
            del r["component"]
json.dump(d, open(mp, "w"), indent=2)
EOF

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "identifier variant $variant must fail the rollback (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "identifier variant $variant must not mutate the target"
        assert_eq "SIBLING-ORIGINAL" "$(cat "$sandbox/etc/sibling.conf")" "valid sibling restored despite $variant"
        count="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")"
        assert_eq "1" "$count" "only the malformed record remains for $variant"
    done
}

# ---------------------------------------------------------------------------
# 30. service flags must be REAL booleans: no systemctl invocation at all
#     for null/0/missing/"false"/1; the record is kept and the run fails
# ---------------------------------------------------------------------------
test_service_flag_variants() {
    local variant sandbox manifest rc
    for variant in enabled_null enabled_zero enabled_missing enabled_string enabled_one \
        active_null active_zero active_missing active_string active_one \
        component_null component_missing component_numeric component_empty; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/backups" "$sandbox/manifest"
        install_sudo_shim "$sandbox"
        install_systemctl_stub "$sandbox"

        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
rec = {"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}
if variant == "enabled_null":
    rec["was_enabled"] = None
elif variant == "enabled_zero":
    rec["was_enabled"] = 0
elif variant == "enabled_missing":
    del rec["was_enabled"]
elif variant == "enabled_string":
    rec["was_enabled"] = "false"
elif variant == "enabled_one":
    rec["was_enabled"] = 1
elif variant == "active_null":
    rec["was_active"] = None
elif variant == "active_zero":
    rec["was_active"] = 0
elif variant == "active_missing":
    del rec["was_active"]
elif variant == "active_string":
    rec["was_active"] = "false"
elif variant == "active_one":
    rec["was_active"] = 1
elif variant == "component_null":
    rec["component"] = None
elif variant == "component_missing":
    del rec["component"]
elif variant == "component_numeric":
    rec["component"] = 123
elif variant == "component_empty":
    rec["component"] = ""
sibling = {"name": "demo2.service", "component": "demo", "was_enabled": False, "was_active": False}
json.dump({"version": "2.0", "records": [], "services": [rec, sibling], "groups": []}, open(mp, "w"), indent=2)
EOF

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "service $variant must fail the rollback (rc=$rc)"; fi
        if grep -q "demo.service" "$sandbox/systemctl.log"; then
            fail "service $variant must not invoke systemctl"
        else
            ok
        fi
        assert_eq "$(printf 'disable demo2.service\nstop demo2.service' | sort)" \
            "$(sort "$sandbox/systemctl.log")" "valid sibling service still processed despite $variant"
        assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$manifest")" "service $variant record kept"
        assert_eq "demo.service" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["services"][0]["name"])' "$manifest")" "service $variant is the kept record"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "manifest_validate must reject $variant (rc=$rc)"; fi
    done

    # "all" must not act on an unattributable service either, while a valid
    # sibling is still processed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [
               {"name": "bad.service", "component": None, "was_enabled": False, "was_active": False},
               {"name": "good.service", "component": "demo", "was_enabled": False, "was_active": False},
           ], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "all rollback must fail on an unattributable service (rc=$rc)"; fi
    if grep -q "bad.service" "$sandbox/systemctl.log"; then
        fail "all rollback must not invoke systemctl for an unattributable service"
    else
        ok
    fi
    assert_eq "$(printf 'disable good.service\nstop good.service' | sort)" "$(sort "$sandbox/systemctl.log")" "valid sibling service processed under all"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$manifest")" "unattributable service record kept under all"
    assert_eq "bad.service" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["services"][0]["name"])' "$manifest")" "kept record is the unattributable one"

    # the ONLY entry is an unattributable service: it is a reported failure,
    # so the misleading "nothing to rollback" warning must not print too
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "bad.service", "component": None, "was_enabled": False, "was_active": False}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unattributable-only service rollback must fail (rc=$rc)"; fi
    assert_contains "[FAILED]" "$(cat "$sandbox/out.txt")" "unattributable-only service is reported"
    if grep -q "no manifest records matched" "$sandbox/out.txt"; then
        fail "unattributable-only service must not print the nothing-to-rollback warning"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 31. group flags must be REAL booleans and group/user/component non-empty
#     strings: no gpasswd at all, the record is kept and the run fails
# ---------------------------------------------------------------------------
test_group_flag_variants() {
    local variant sandbox manifest rc
    for variant in member_null member_zero member_missing member_string member_one \
        group_numeric group_empty group_missing \
        user_numeric user_empty user_missing \
        component_numeric component_empty component_missing; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/backups" "$sandbox/manifest"
        install_sudo_shim "$sandbox"
        install_gpasswd_stub "$sandbox" 0

        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
rec = {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}
if variant == "member_null":
    rec["was_member"] = None
elif variant == "member_zero":
    rec["was_member"] = 0
elif variant == "member_missing":
    del rec["was_member"]
elif variant == "member_string":
    rec["was_member"] = "false"
elif variant == "member_one":
    rec["was_member"] = 1
elif variant == "group_numeric":
    rec["group"] = 123
elif variant == "group_empty":
    rec["group"] = ""
elif variant == "group_missing":
    del rec["group"]
elif variant == "user_numeric":
    rec["user"] = 123
elif variant == "user_empty":
    rec["user"] = ""
elif variant == "user_missing":
    del rec["user"]
elif variant == "component_numeric":
    rec["component"] = 123
elif variant == "component_empty":
    rec["component"] = ""
elif variant == "component_missing":
    del rec["component"]
json.dump({"version": "2.0", "records": [], "services": [], "groups": [rec]}, open(mp, "w"), indent=2)
EOF

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_GPASSWD_LOG="$2/gpasswd.log"
            source "$1/lib/backup.sh"
            remove_group_membership "cros-testgrp" "testuser" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "group $variant must fail (rc=$rc)"; fi
        assert_eq "" "$(cat "$sandbox/gpasswd.log" 2> /dev/null || true)" "group $variant must not invoke gpasswd"
        assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$manifest")" "group $variant record kept"
    done
}

# ---------------------------------------------------------------------------
# 32. fast path only triggers on rc=0: a structurally corrupt manifest
#     (groups/services as dict) or a matching record with was_existing:null
#     makes manifest_has_target return 2, so the aware backup refuses
#     before creating a backup, and target+manifest stay byte-identical
# ---------------------------------------------------------------------------
test_fast_path_malformed_record() {
    local variant sandbox manifest target has_rc rc backup_count
    for variant in groups_dict services_dict was_existing_null; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOMIZED" > "$target"
        case "$variant" in
            groups_dict)
                printf '{"records":[{"target":"%s","component":"demo","was_existing":true}],"groups":{}}\n' "$target" > "$manifest"
                ;;
            services_dict)
                printf '{"records":[{"target":"%s","component":"demo","was_existing":true}],"services":{}}\n' "$target" > "$manifest"
                ;;
            was_existing_null)
                printf '{"records":[{"target":"%s","component":"demo","was_existing":null}]}\n' "$target" > "$manifest"
                ;;
        esac
        cp "$manifest" "$sandbox/manifest.before"

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rc=0
            manifest_has_target "$2/etc/demo.conf" || rc=$?
            echo "$rc" > "$2/has.rc"
        '
        has_rc="$(cat "$sandbox/has.rc")"
        assert_eq "2" "$has_rc" "manifest_has_target rejects $variant (rc=2)"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "aware backup must refuse $variant (rc=$rc)"; fi
        assert_eq "CUSTOMIZED" "$(cat "$target")" "target untouched for $variant"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "manifest untouched for $variant"
        backup_count="$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)"
        assert_eq "0" "$backup_count" "no backup created for $variant"
    done
}

# ---------------------------------------------------------------------------
# 33. remove_group_membership validates the FULL manifest (not only
#     "groups"): corrupt records/services blocks gpasswd and the rewrite
# ---------------------------------------------------------------------------
test_remove_group_corrupt_manifest() {
    local variant sandbox manifest rc
    for variant in records_dict services_string records_malformed groups_dict group_malformed; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/backups" "$sandbox/manifest"
        install_sudo_shim "$sandbox"
        install_gpasswd_stub "$sandbox" 0

        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
d = {"version": "2.0", "records": [], "services": [],
     "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}]}
if variant == "records_dict":
    d["records"] = {"bad": 1}
elif variant == "services_string":
    d["services"] = "bad"
elif variant == "records_malformed":
    d["records"] = [{"target": 123, "component": "demo", "was_existing": True}]
elif variant == "groups_dict":
    d["groups"] = {"bad": 1}
elif variant == "group_malformed":
    d["groups"] = [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": 0}]
json.dump(d, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_GPASSWD_LOG="$2/gpasswd.log"
            source "$1/lib/backup.sh"
            remove_group_membership "cros-testgrp" "testuser" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "remove_group_membership must fail for $variant (rc=$rc)"; fi
        assert_eq "" "$(cat "$sandbox/gpasswd.log" 2> /dev/null || true)" "no gpasswd for $variant"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "manifest preserved for $variant"
    done
}

# ---------------------------------------------------------------------------
# 34. non-regular manifest path (directory / FIFO): rollback fails with the
#     path preserved, writers refuse, and a FIFO is never opened (bounded by
#     timeout instead of hanging the suite forever)
# ---------------------------------------------------------------------------
test_non_regular_manifest() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback must fail on a directory manifest (rc=$rc)"; fi
    if [ -d "$manifest" ]; then ok; else fail "directory manifest must be preserved"; fi
    assert_contains "not a regular file" "$(cat "$sandbox/out.txt")" "directory manifest is reported as corrupt"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_entry must refuse a directory manifest (rc=$rc)"; fi
    if [ -d "$manifest" ]; then ok; else fail "directory manifest must survive the writer"; fi
    assert_contains "not a regular file" "$(cat "$sandbox/out.txt")" "directory writer refusal is reported"

    # FIFO: rollback and the writer must fail fast without opening it
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    mkfifo "$manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"

    rc="$(run_sandboxed_timeout "$sandbox" 10 '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then ok; else fail "rollback must fail fast on a FIFO manifest, not hang (rc=$rc)"; fi
    if [ -p "$manifest" ]; then ok; else fail "FIFO manifest must be preserved"; fi
    assert_contains "not a regular file" "$(cat "$sandbox/out.txt")" "FIFO rollback refusal is reported"

    rc="$(run_sandboxed_timeout "$sandbox" 10 '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then ok; else fail "writer must fail fast on a FIFO manifest, not hang (rc=$rc)"; fi
    if [ -p "$manifest" ]; then ok; else fail "FIFO manifest must survive the writer"; fi
    assert_contains "not a regular file" "$(cat "$sandbox/out.txt")" "FIFO writer refusal is reported"
}

# ---------------------------------------------------------------------------
# 35. unreadable manifest: the reader retries via sudo -n before declaring
#     it untrusted; without sudo it reports "unreadable", not "corrupt";
#     and a valid world-readable manifest never warns corrupt in dry-run
#     just because sudo is unavailable
# ---------------------------------------------------------------------------
test_unreadable_manifest_retry() {
    local sandbox real_python
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '{"version":"2.0","records":[{"target":"%s/etc/demo.conf","component":"demo","was_existing":true}],"services":[],"groups":[]}\n' "$sandbox" \
        > "$sandbox/manifest/install-manifest.json"
    real_python="$(command -v python3)"

    # python3 that pretends the manifest is unreadable unless it runs "as
    # root" (FAKE_SUDO=1 is set by the sudo stub below).
    cat > "$sandbox/stub/python3" << EOF
#!/usr/bin/env bash
if [ "\${FAKE_SUDO:-0}" != "1" ]; then
    exit 3
fi
exec "$real_python" "\$@"
EOF
    chmod +x "$sandbox/stub/python3"

    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ "${1:-}" = "-n" ]; do
    shift
done
FAKE_SUDO=1 exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rc=0
        manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || rc=$?
        echo "$rc" > "$2/has.rc"
    '
    assert_eq "0" "$(cat "$sandbox/has.rc")" "unreadable manifest is retried via sudo -n and found tracked"

    # no usable sudo: still untrusted, but reported as a permission problem
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
    chmod +x "$sandbox/stub/sudo"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        rc=0
        manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || rc=$?
        echo "$rc" > "$2/has.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has.rc")" "unreadable manifest without sudo is untrusted (rc=2)"
    assert_contains "Unreadable install manifest" "$(cat "$sandbox/has.err")" "permission problem is reported as unreadable, not corrupt"
    if grep -q "corrupt install manifest" "$sandbox/has.err"; then
        fail "permission problem must not be reported as corrupt"
    else
        ok
    fi

    # Real permission-hidden manifest paths cannot be simulated as root
    # (root bypasses DAC), so these two cases only run unprivileged.
    if [ "$(id -u)" -eq 0 ]; then
        skip "permission-hidden manifest cases (root bypasses DAC)"
    else
        # 0700 root-owned manifest dir + failing sudo: unknown, not absent
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
        as_root chown root:root "$sandbox/manifest"
        as_root chmod 700 "$sandbox/manifest"
        printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
        chmod +x "$sandbox/stub/sudo"
        local hidden_rc
        hidden_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$hidden_rc" -ne 0 ]; then ok; else fail "permission-hidden manifest without sudo must fail rollback (rc=$hidden_rc)"; fi
        if grep -q "No install manifest found" "$sandbox/out.txt"; then
            fail "permission-hidden manifest must not be reported as absent"
        else
            ok
        fi
        assert_contains "Unreadable install manifest" "$(cat "$sandbox/out.txt")" "permission-hidden manifest is reported as unreadable"

        # dry-run policy: the same unknown state only warns (rc=0)
        hidden_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/dry.out" '
            export PATH="$2/stub:$PATH" DRY_RUN=1
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$hidden_rc" "dry-run with a permission-hidden manifest previews instead of aborting"
        assert_contains "dry-run preview only" "$(cat "$sandbox/dry.out")" "dry-run warns about the unreadable manifest"

        # 0111 root-owned dir: absence of a known child only needs search
        # permission, so this is absent (rc=0), not unknown
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        as_root chown root:root "$sandbox/manifest"
        as_root chmod 111 "$sandbox/manifest"
        printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
        chmod +x "$sandbox/stub/sudo"
        hidden_rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$hidden_rc" "searchable manifest dir with no manifest is absent"
        assert_contains "No install manifest found" "$(cat "$sandbox/out.txt")" "0111 dir is not treated as unreadable"

        # a real chmod 000 manifest is unreadable, not corrupt
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        printf '{}\n' > "$sandbox/manifest/install-manifest.json"
        chmod 000 "$sandbox/manifest/install-manifest.json"
        printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
        chmod +x "$sandbox/stub/sudo"
        run_sandboxed "$sandbox" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            rc=0
            manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || rc=$?
            echo "$rc" > "$2/has.rc"
        '
        assert_eq "2" "$(cat "$sandbox/has.rc")" "chmod 000 manifest without sudo is untrusted (rc=2)"
        assert_contains "Unreadable install manifest" "$(cat "$sandbox/has.err")" "real EACCES is reported as unreadable"
    fi

    # dry-run: valid manifest + unavailable sudo must not warn corrupt
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
    chmod +x "$sandbox/stub/sudo"
    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run with unavailable sudo still succeeds"
    if grep -q "corrupt or unreadable" "$sandbox/out.txt"; then
        fail "valid world-readable manifest must not warn corrupt when sudo is unavailable"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 36. manifest recording failure after a successful backup removes the
#     just-created orphan backup and propagates the failure
# ---------------------------------------------------------------------------
test_backup_cleanup_on_manifest_failure() {
    local sandbox rc backups
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        # fail only the manifest write, after the backup succeeded; record
        # what existed so the test can prove the cleanup removed something
        # ($2 is captured here: inside the function it means "component")
        snapshot="$2/backup-before.txt"
        manifest_add_entry() {
            find "$BACKUP_BASE_DIR" \( -type f -o -type l \) > "$snapshot"
            return 1
        }
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest write failure must propagate (rc=$rc)"; fi
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "target untouched after manifest failure"
    assert_eq "1" "$(wc -l < "$sandbox/backup-before.txt")" "a backup existed before the manifest failure"
    local leftover_backup=""
    local recorded_backup
    while IFS= read -r recorded_backup; do
        [ ! -e "$recorded_backup" ] || leftover_backup="$recorded_backup"
    done < "$sandbox/backup-before.txt"
    assert_eq "" "$leftover_backup" "the orphan backup no longer exists"
    backups="$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)"
    assert_eq "0" "$backups" "orphan backup removed when manifest recording fails"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        fail "no manifest should be written when manifest_add_entry fails"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 37. manifest_add_group without the was_member override snapshots id -nG
#     (the ${4:-0} default used to make that branch dead)
# ---------------------------------------------------------------------------
test_group_snapshot_without_override() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '#!/usr/bin/env bash\nprintf "plugdev extra\\n"\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    '
    assert_eq "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$sandbox/manifest/install-manifest.json")" "omitted override snapshots id -nG membership"

    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '#!/usr/bin/env bash\nprintf "othergroup\\n"\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    '
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$sandbox/manifest/install-manifest.json")" "omitted override snapshots a non-member as false"

    # id -nG failure: refuse instead of guessing "not a member"
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '#!/usr/bin/env bash\nprintf "users\\n"\nexit 1\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "id -nG failure must make manifest_add_group fail"; fi
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then fail "id -nG failure must not create a manifest"; else ok; fi
    assert_contains "Cannot determine" "$(cat "$sandbox/out.txt")" "id -nG failure is reported"

    # regex metacharacters in the group name are matched literally
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '#!/usr/bin/env bash\nprintf "plugdevx\\n"\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev." "testuser" "demo"
    '
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$sandbox/manifest/install-manifest.json")" "group name with a regex metachar does not match another token"

    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    printf '#!/usr/bin/env bash\nprintf "plugdev.\\n"\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev." "testuser" "demo"
    '
    assert_eq "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$sandbox/manifest/install-manifest.json")" "exact group token still matches"
}

# ---------------------------------------------------------------------------
# 38. final manifest write: skipped when nothing changed (inode kept),
#     preserves the original mode, and a write error exits 1 with a
#     message instead of a traceback
# ---------------------------------------------------------------------------
test_rollback_manifest_write() {
    local sandbox manifest inode_before inode_after rc

    # 1. zero-match rollback does not rewrite the manifest at all
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "other"
    '
    as_root chmod 600 "$manifest"
    inode_before="$(stat -c '%i' "$manifest")"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    inode_after="$(stat -c '%i' "$manifest")"
    assert_eq "$inode_before" "$inode_after" "zero-match rollback does not rewrite the manifest"
    assert_eq "600" "$(stat -c '%a' "$manifest")" "zero-match rollback preserves the manifest mode"

    # 2. a real change keeps the original mode (the temp file is chmod'ed)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    as_root chmod 600 "$manifest"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "600" "$(stat -c '%a' "$manifest")" "rollback write preserves the manifest mode"
    # the manifest is root-owned 0600 here, so read it with the privileges
    # that wrote it
    assert_eq "0" "$(as_root python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "successful rollback drops the record"

    # 3. write error: inject a failure in the protective manifest replace
    # (unique mkstemp temps no longer use the old fixed .tmp path, so the
    # former directory squat no longer applies); rc must be 1 with a
    # message, not an uncaught traceback
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    # The aware path now mints a durable _canonical_key baseline, so
    # strip it to the legacy shape this protective-abort case targets:
    # with no baseline present rollback must persist one before any
    # mutation, and that protective write is the one failed below.
    # (With a baseline already durable no protective write is needed
    # and the injected failure would only fail the final write, after a
    # legitimate restore.)
    as_root python3 -c 'import json,sys; mp=sys.argv[1]; d=json.load(open(mp)); [r.pop("_canonical_key", None) for r in d.get("records", []) if isinstance(r, dict)]; json.dump(d, open(mp, "w"), indent=2)' "$manifest"
    install_manifest_replace_guard "$sandbox"
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest write error must fail the rollback (rc=$rc)"; fi
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "manifest write error is reported"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "manifest write error guard injected the failure"
    if grep -q "Traceback" "$sandbox/out.txt"; then
        fail "manifest write error must not produce a traceback"
    else
        ok
    fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "failed write keeps the record in the manifest"
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "manifest write error leaves the target untouched (protective abort)"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "failed write leaves no manifest temp file"

    # 4. manifest writers preserve an existing manifest's mode too
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$manifest"
    as_root chmod 600 "$manifest"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "0" ""
        manifest_add_group "cros-testgrp" "testuser" "demo" "0"
    '
    assert_eq "600" "$(stat -c '%a' "$manifest")" "manifest writers preserve the manifest mode"
}

# ---------------------------------------------------------------------------
# 39. remove_group_membership success path: gpasswd runs once and the
#     record is dropped when the membership was created by the installer
# ---------------------------------------------------------------------------
test_group_remove_success() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    install_sudo_shim "$sandbox"
    install_gpasswd_stub "$sandbox" 0
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_GPASSWD_LOG="$2/gpasswd.log"
        source "$1/lib/backup.sh"
        remove_group_membership "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "successful membership removal returns 0"
    assert_eq "-d testuser cros-testgrp" "$(cat "$sandbox/gpasswd.log")" "gpasswd -d invoked exactly once through the stub"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$manifest")" "group record dropped after successful removal"
}

# ---------------------------------------------------------------------------
# 40. broken-symlink manifest: lexists but cannot be resolved => corrupt,
#     never absent; the symlink is preserved and writers refuse
# ---------------------------------------------------------------------------
test_broken_symlink_manifest() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    ln -s "$sandbox/missing-manifest" "$manifest"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback must fail on a broken-symlink manifest (rc=$rc)"; fi
    if [ -L "$manifest" ]; then ok; else fail "broken-symlink manifest must be preserved"; fi
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "broken-symlink manifest is reported as corrupt"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "writer must refuse a broken-symlink manifest (rc=$rc)"; fi
    if [ -L "$manifest" ]; then ok; else fail "writer must not replace a broken-symlink manifest"; fi
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "writer reports the broken-symlink manifest as corrupt"
}

# ---------------------------------------------------------------------------
# 41. backup_file stages the copy: a failed cp never leaves a partial file at
#     a legacy-glob-visible path, staging is cleaned and BACKUP_LAST_PATH is
#     empty; a legacy record then fails rollback instead of restoring it
# ---------------------------------------------------------------------------
test_backup_staging_failure() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    cat > "$sandbox/stub/cp" << 'EOF'
#!/usr/bin/env bash
# cp -a SRC DST: write a truncated prefix, then fail like a full disk
src="$2"
dst="$3"
head -c 4 "$src" > "$dst" 2> /dev/null || true
exit 1
EOF
    chmod +x "$sandbox/stub/cp"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        BACKUP_LAST_PATH="sentinel"
        rc=0
        backup_file "$2/etc/demo.conf" || rc=$?
        echo "$rc" > "$2/backup.rc"
        echo "$BACKUP_LAST_PATH" > "$2/backup.last"
    '
    assert_eq "1" "$(cat "$sandbox/backup.rc")" "failed cp fails backup_file"
    assert_eq "" "$(cat "$sandbox/backup.last")" "failed cp leaves BACKUP_LAST_PATH empty"
    assert_eq "0" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "no partial copy at any glob-visible backup path"
    assert_eq "0" "$(find "$sandbox/backups" -name '.staging.*' 2> /dev/null | wc -l)" "staging directory cleaned on failure"

    # A legacy record (no backup_path) for the same target must not restore
    # the partial copy: rollback fails and keeps the record.
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    printf '{"version":"1.0","records":[{"target":"%s/etc/demo.conf","component":"demo","was_existing":true}]}' "$sandbox" \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "legacy rollback with no complete backup must fail (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "partial copy is never restored"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record kept when only a failed backup exists"
}

# ---------------------------------------------------------------------------
# 42. two backups of the same target in the same second get distinct roots
#     (stubbed date) so neither overwrites the other
# ---------------------------------------------------------------------------
test_backup_timestamp_collision() {
    local sandbox first second
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    printf '#!/usr/bin/env bash\nprintf "20260101_000000000000000\\n"\n' > "$sandbox/stub/date"
    chmod +x "$sandbox/stub/date"

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_file "$2/etc/demo.conf"
        echo "$BACKUP_LAST_PATH" > "$2/first.path"
        backup_file "$2/etc/demo.conf"
        echo "$BACKUP_LAST_PATH" > "$2/second.path"
    '
    first="$(cat "$sandbox/first.path")"
    second="$(cat "$sandbox/second.path")"
    if [ -n "$first" ] && [ -n "$second" ] && [ "$first" != "$second" ]; then
        ok
    else
        fail "same-second backups must get distinct paths ('$first' vs '$second')"
    fi
    assert_eq "ORIGINAL" "$(cat "$first")" "first same-second backup intact"
    assert_eq "ORIGINAL" "$(cat "$second")" "second same-second backup intact"
    assert_eq "2" "$(find "$sandbox/backups" -name demo.conf 2> /dev/null | wc -l)" "both same-second backups exist"
}

# ---------------------------------------------------------------------------
# 43. reinstall fast path verifies the recorded backup still exists: a
#     deleted backup is refreshed, an intact one is kept
# ---------------------------------------------------------------------------
test_reinstall_missing_backup_fails_closed() {
    local sandbox manifest target bp1 bp2 rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    bp1="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$manifest")"
    assert_eq "1" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "first install creates one backup"

    # backup intact: reinstall keeps it
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    assert_eq "1" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "reinstall with an intact backup creates no new backup"
    assert_eq "$bp1" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$manifest")" "reinstall keeps the recorded backup path"

    # provably deleted backup: reinstall FAILS CLOSED instead of
    # re-baselining the installed CUSTOM file as the original
    echo "CUSTOM" > "$target"
    as_root rm "$bp1"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "reinstall with a deleted recorded backup must fail (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "failed reinstall leaves the manifest byte-identical"
    assert_eq "CUSTOM" "$(cat "$target")" "failed reinstall leaves the target untouched"
    assert_eq "0" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "failed reinstall creates no new backup"
    assert_contains "refusing to re-baseline" "$(cat "$sandbox/out.txt")" "re-baseline refusal is reported"

    # rollback afterwards must still fail and keep the record (no fake success)
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback after a failed reinstall must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "record kept after the failed rollback"
    assert_eq "CUSTOM" "$(cat "$target")" "failed rollback leaves the target"

    # target ALSO missing: the record must not flip to was_existing=false
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    bp1="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$manifest")"
    echo "CUSTOM" > "$target"
    as_root rm "$bp1" "$target"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "reinstall with missing target and backup must fail (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "missing target/backup leaves the manifest unchanged"
    assert_eq "True True $bp1" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"][0]; print(r["was_existing"], bool(r["backup_path"]), r["backup_path"])' "$manifest")" "record still says was_existing=true with the original path"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "rollback with missing target and backup must fail (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "record kept after the missing-target rollback"

    # reader error (rc>=2) must abort too, never keep silently. Override the
    # reader so the test cannot silently stop exercising the branch if the
    # library source changes.
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup() { return 2; }
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "a failing recorded-backup reader must abort the reinstall (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "reader error leaves the manifest unchanged"
    assert_eq "0" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "reader error creates no new backup"

    # dry-run: warn "would refuse", preview only, rc 0
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    assert_eq "0" "$rc" "dry-run with a missing backup previews (rc=0)"
    assert_contains "would refuse" "$(cat "$sandbox/out.txt")" "dry-run warns that a real run would refuse"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "dry-run leaves the manifest unchanged"
    assert_eq "0" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "dry-run creates no new backup"

    # force=1 (explicit opt-in) still refreshes the baseline
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    bp1="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$manifest")"
    echo "CUSTOM" > "$target"
    as_root rm "$bp1"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo" 1
    ')"
    assert_eq "0" "$rc" "force refresh still succeeds"
    bp2="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$manifest")"
    if [ -n "$bp2" ] && [ "$bp2" != "$bp1" ] && [ "$(cat "$bp2")" = "CUSTOM" ]; then
        ok
    else
        fail "force refresh must record the current CUSTOM content as the new baseline"
    fi
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "CUSTOM" "$(cat "$target")" "rollback after force refresh restores the refreshed baseline"

    # legacy record without backup_path keeps the old keep-the-backup
    # behavior even when the glob backup is gone (manifest byte-identical)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    as_root python3 - "$manifest" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
del d["records"][0]["backup_path"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    as_root rm -rf "$sandbox/backups"
    cp "$manifest" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "legacy record reinstall leaves the manifest untouched"
    assert_eq "0" "$(find "$sandbox/backups" -type f 2> /dev/null | wc -l)" "legacy record reinstall creates no new backup"

    # An INTACT backup hidden behind a root-owned 0700 tree must not look
    # missing: -e as the user is false, so the sudo -n probe decides.
    # Root sees everything, so this is only meaningful unprivileged.
    if [ "$(id -u)" -eq 0 ]; then
        skip "permission-hidden recorded backup cases (root bypasses DAC)"
    else
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "ORIGINAL" > "$target"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        '
        as_root chown root:root "$sandbox/backups"
        as_root chmod 700 "$sandbox/backups"
        cp "$manifest" "$sandbox/manifest.before"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        '
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "hidden but intact recorded backup is kept"
        assert_eq "1" "$(as_root find "$sandbox/backups" -type f | wc -l)" "hidden but intact recorded backup is not duplicated"

        # Without a usable sudo probe the absence is unknown: keep, never
        # re-baseline over a possibly intact original.
        mkdir -p "$sandbox/stub"
        printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
        chmod +x "$sandbox/stub/sudo"
        run_sandboxed "$sandbox" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        '
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "unprovable backup absence keeps the record"
        assert_eq "1" "$(as_root find "$sandbox/backups" -type f | wc -l)" "unprovable backup absence creates no new backup"
    fi
}

# ---------------------------------------------------------------------------
# 44. meson plan: a failed introspect removes the truncated plan so the next
#     run retries successfully
# ---------------------------------------------------------------------------
test_meson_plan_retry() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub" "$sandbox/root/usr/lib"
    touch "$sandbox/root/usr/lib/libdemo.so"
    cat > "$sandbox/stub/meson" << EOF
#!/usr/bin/env bash
if [ ! -e "$sandbox/meson-failed-once" ]; then
    touch "$sandbox/meson-failed-once"
    echo '{bad'
    exit 1
fi
printf '{"src": "%s"}\n' "$sandbox/root/usr/lib/libdemo.so"
EOF
    chmod +x "$sandbox/stub/meson"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "failed introspect must return nonzero (rc=$rc)"; fi
    if [ -e "$sandbox/build/meson-info/intro-installed.json" ]; then
        fail "failed introspect must remove the truncated plan"
    else
        ok
    fi

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    assert_eq "0" "$rc" "second run retries and succeeds"
    assert_recorded_target "$sandbox/manifest/install-manifest.json" "$sandbox/root/usr/lib/libdemo.so" "retried plan records its destination"

    # A present but 0-byte plan must be regenerated (a "[ ! -f ]" check
    # would treat it as present and then fail forever on the empty file).
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub" "$sandbox/root/usr/lib"
    touch "$sandbox/root/usr/lib/libzero.so"
    : > "$sandbox/build/meson-info/intro-installed.json"
    cat > "$sandbox/stub/meson" << EOF
#!/usr/bin/env bash
printf '{"src": "%s"}\n' "$sandbox/root/usr/lib/libzero.so"
EOF
    chmod +x "$sandbox/stub/meson"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    assert_eq "0" "$rc" "0-byte plan is regenerated"
    assert_recorded_target "$sandbox/manifest/install-manifest.json" "$sandbox/root/usr/lib/libzero.so" "regenerated plan records its destination"
}

# ---------------------------------------------------------------------------
# 45. meson plan: list values are flattened, unexpected value types fail
#     loudly, and an all-filtered plan warns but succeeds
# ---------------------------------------------------------------------------
test_meson_plan_lists_and_filter() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" \
        "$sandbox/root/usr/lib" "$sandbox/root/usr/share"
    touch "$sandbox/root/usr/lib/one.so" "$sandbox/root/usr/lib/two.so" "$sandbox/root/usr/share/three.gir"
    cat > "$sandbox/build/meson-info/intro-installed.json" << EOF
{
  "src1": ["$sandbox/root/usr/lib/one.so", "$sandbox/root/usr/lib/two.so"],
  "src2": "$sandbox/root/usr/share/three.gir"
}
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    assert_eq "0" "$rc" "plan with list values succeeds"
    local manifest="$sandbox/manifest/install-manifest.json"
    assert_recorded_target "$manifest" "$sandbox/root/usr/lib/one.so" "list destination one backed up"
    assert_recorded_target "$manifest" "$sandbox/root/usr/lib/two.so" "list destination two backed up"
    assert_recorded_target "$manifest" "$sandbox/root/usr/share/three.gir" "string destination backed up"

    # unexpected value type: fail loudly, do not silently skip
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{"src": 42}\n' > "$sandbox/build/meson-info/intro-installed.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "unexpected plan value type must fail (rc=$rc)"; fi
    assert_contains "unexpected destination value" "$(cat "$sandbox/out.txt")" "unexpected plan value type is reported"

    # every destination filtered: warn and succeed, nothing recorded
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{"src": "%s"}\n' "$sandbox/root/usr/libexec/installed-tests/demo.test" \
        > "$sandbox/build/meson-info/intro-installed.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    assert_eq "0" "$rc" "all-filtered plan succeeds"
    assert_contains "nothing to back up" "$(cat "$sandbox/out.txt")" "all-filtered plan warns"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        fail "all-filtered plan must not create a manifest"
    else
        ok
    fi

    # a list containing a non-string is corrupt, not partially usable
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{"src": ["/some/where.so", 42]}\n' > "$sandbox/build/meson-info/intro-installed.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "list with a non-string value must fail (rc=$rc)"; fi
    assert_contains "unexpected destination value" "$(cat "$sandbox/out.txt")" "list with a non-string is reported"

    # an empty list has no destination at all: still an error
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest"
    printf '{"src": []}\n' > "$sandbox/build/meson-info/intro-installed.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "empty destination list must fail (rc=$rc)"; fi
    assert_contains "no destinations" "$(cat "$sandbox/out.txt")" "empty destination list is reported"

    # mixed list: filtered entries dropped, the rest still backed up
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/root/usr/lib"
    touch "$sandbox/root/usr/lib/real.so"
    printf '{"src": ["%s", "%s"]}\n' "$sandbox/root/usr/libexec/installed-tests/x.test" "$sandbox/root/usr/lib/real.so" \
        > "$sandbox/build/meson-info/intro-installed.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    assert_eq "0" "$rc" "mixed filtered/unfiltered list succeeds"
    assert_recorded_target "$sandbox/manifest/install-manifest.json" "$sandbox/root/usr/lib/real.so" "unfiltered list member backed up"
    assert_eq "False" "$(python3 -c 'import json,sys; print(any(r.get("target") == sys.argv[2] for r in json.load(open(sys.argv[1])).get("records", []) if isinstance(r, dict)))' "$sandbox/manifest/install-manifest.json" "$sandbox/root/usr/libexec/installed-tests/x.test")" "filtered list member not backed up"
}

# ---------------------------------------------------------------------------
# 45a. meson plan: empty, relative, or control-bearing destinations are
#      rejected in the parser before any backup is recorded (even when
#      they sit under a filtered installed-tests prefix); a valid
#      absolute destination still records normally
# ---------------------------------------------------------------------------
test_meson_plan_invalid_destinations() {
    local sandbox rc case_name valid
    for case_name in empty_only empty_plus_valid relative_only relative_in_list embedded_newline embedded_cr valid_then_invalid filtered_invalid; do
        make_sandbox sandbox
        mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/root/usr/lib"
        touch "$sandbox/root/usr/lib/real.so"
        valid="$sandbox/root/usr/lib/real.so"
        case "$case_name" in
            empty_only)
                printf '{"src": ""}\n' > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            empty_plus_valid)
                printf '{"src1": "", "src2": "%s"}\n' "$valid" > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            relative_only)
                printf '{"src": "relative/path.so"}\n' > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            relative_in_list)
                printf '{"src": ["%s", "relative/path.so"]}\n' "$valid" > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            embedded_newline)
                printf '{"src": "%s\\n/some/phantom.so"}\n' "$valid" > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            embedded_cr)
                printf '{"src": "%s\\r/some/phantom.so"}\n' "$valid" > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            valid_then_invalid)
                printf '{"src1": "%s", "src2": "relative/bad.so"}\n' "$valid" > "$sandbox/build/meson-info/intro-installed.json"
                ;;
            filtered_invalid)
                # control char under a skip prefix: validation must run
                # BEFORE filtering, else this is silently treated as
                # all-filtered and succeeds with rc0
                printf '{"src": "%s/bad\\nname"}\n' "$sandbox/root/usr/share/installed-tests" > "$sandbox/build/meson-info/intro-installed.json"
                ;;
        esac
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            backup_meson_install_plan "$2/build" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "$case_name: invalid meson destination must fail (rc=$rc)"; fi
        assert_contains "invalid meson destination" "$(cat "$sandbox/out.txt")" "$case_name: invalid meson destination is reported"
        if [ -f "$sandbox/manifest/install-manifest.json" ]; then
            fail "$case_name: no manifest records must be created for an invalid destination"
        else
            ok
        fi
    done

    # lone-surrogate destination: fails strict UTF-8 encoding, so the
    # parser rejects it with "invalid meson destination" instead of a
    # traceback when printing the destination list
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/root/usr/lib"
    python3 - "$sandbox/build/meson-info/intro-installed.json" "$sandbox" << 'EOF'
import json, sys
dest = sys.argv[2] + "/root/usr/lib/bad" + chr(0xD800) + ".so"
json.dump({"src": dest}, open(sys.argv[1], "w"))
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "lone-surrogate meson destination must fail (rc=$rc)"; fi
    assert_contains "invalid meson destination" "$(cat "$sandbox/out.txt")" "lone-surrogate meson destination is rejected as invalid"
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then
        fail "no manifest records must be created for a lone-surrogate destination"
    else
        ok
    fi
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "lone-surrogate meson destination must not produce a traceback" "$sandbox/out.txt"

    # control: a valid absolute destination still records normally
    make_sandbox sandbox
    mkdir -p "$sandbox/build/meson-info" "$sandbox/backups" "$sandbox/manifest" "$sandbox/root/usr/lib"
    touch "$sandbox/root/usr/lib/real.so"
    printf '{"src": "%s"}\n' "$sandbox/root/usr/lib/real.so" > "$sandbox/build/meson-info/intro-installed.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_meson_install_plan "$2/build" "demo"
    ')"
    assert_eq "0" "$rc" "valid absolute meson destination succeeds"
    assert_recorded_target "$sandbox/manifest/install-manifest.json" "$sandbox/root/usr/lib/real.so" "valid absolute meson destination is recorded"
}

# ---------------------------------------------------------------------------
# 46. restore preserves ownership and mode: setuid/setgid bits survive the
#     chown, inner directory entries get their backup owner back, and a
#     symlink inside a directory backup is never followed
# ---------------------------------------------------------------------------
test_restore_preserves_metadata() {
    # Non-root cannot chown foreign owners; the ownership/mode guarantees
    # are root-only (best-effort otherwise, covered by the failure test).
    if [ "$(id -u)" -ne 0 ]; then
        skip "restore metadata preservation (root-only)"
        return 0
    fi
    local sandbox target
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/outside"

    # setuid + setgid file: 06755 must not degrade to 0755
    target="$sandbox/etc/suid.conf"
    echo "ORIGINAL" > "$target"
    chmod 6755 "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/suid.conf" "demo"
    '
    echo "CUSTOM" > "$target"
    chmod 0644 "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "6755" "$(stat -c '%a' "$target")" "setuid+setgid mode preserved on restore"
    assert_eq "0:0" "$(stat -c '%u:%g' "$target")" "owner preserved on restore"

    # setgid only file: 02755
    target="$sandbox/etc/sgid.conf"
    echo "ORIGINAL" > "$target"
    chmod 2755 "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/sgid.conf" "demo"
    '
    echo "CUSTOM" > "$target"
    chmod 0644 "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "2755" "$(stat -c '%a' "$target")" "setgid mode preserved on restore"

    # directory backup: inner file/dir owner uid 1000 must be restored
    local dir="$sandbox/etc/appdir"
    mkdir -p "$dir/sub"
    echo "INNER" > "$dir/inner.txt"
    echo "DEEP" > "$dir/sub/deep.txt"
    echo "OUTSIDE" > "$sandbox/outside/real.txt"
    ln -s "$sandbox/outside/real.txt" "$dir/link"
    chown -R 1000:1000 "$dir"
    chown -h 1000:1000 "$dir/link"
    # Distinct modes and mtimes per entry: a fix that chowns but never
    # copystats inner entries must fail these assertions. The inner file
    # keeps a setuid bit because chown clears it.
    chmod 0600 "$dir/sub/deep.txt"
    chmod 4640 "$dir/inner.txt"
    chmod 0750 "$dir/sub"
    touch -t 202003040506.07 "$dir/sub/deep.txt"
    touch -t 202002030405.06 "$dir/inner.txt"
    touch -t 202001020304.05 "$dir/sub"
    local mode_sub mode_inner mode_deep mtime_sub mtime_inner mtime_deep
    mode_sub="$(stat -c '%a' "$dir/sub")"
    mode_inner="$(stat -c '%a' "$dir/inner.txt")"
    mode_deep="$(stat -c '%a' "$dir/sub/deep.txt")"
    mtime_sub="$(stat -c '%Y' "$dir/sub")"
    mtime_inner="$(stat -c '%Y' "$dir/inner.txt")"
    mtime_deep="$(stat -c '%Y' "$dir/sub/deep.txt")"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/appdir" "demo"
    '

    echo "CUSTOM" > "$dir/inner.txt"
    chown -R 0:0 "$dir"
    chmod 0700 "$dir/sub"
    chmod 0666 "$dir/inner.txt"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "1000:1000" "$(stat -c '%u:%g' "$dir")" "restored directory owner"
    assert_eq "1000:1000" "$(stat -c '%u:%g' "$dir/inner.txt")" "restored inner file owner"
    assert_eq "1000:1000" "$(stat -c '%u:%g' "$dir/sub")" "restored inner directory owner"
    assert_eq "1000:1000" "$(stat -c '%u:%g' "$dir/sub/deep.txt")" "restored nested file owner"
    assert_eq "$mode_sub" "$(stat -c '%a' "$dir/sub")" "restored inner directory mode"
    assert_eq "$mode_inner" "$(stat -c '%a' "$dir/inner.txt")" "restored inner file mode"
    assert_eq "$mode_deep" "$(stat -c '%a' "$dir/sub/deep.txt")" "restored nested file mode"
    assert_eq "$mtime_sub" "$(stat -c '%Y' "$dir/sub")" "restored inner directory mtime"
    assert_eq "$mtime_inner" "$(stat -c '%Y' "$dir/inner.txt")" "restored inner file mtime"
    assert_eq "$mtime_deep" "$(stat -c '%Y' "$dir/sub/deep.txt")" "restored nested file mtime"
    if [ -L "$dir/link" ] && [ "$(readlink "$dir/link")" = "$sandbox/outside/real.txt" ]; then
        ok
    else
        fail "inner symlink restored as a symlink to the same target"
    fi
    assert_eq "1000:1000" "$(stat -c '%u:%g' "$dir/link")" "restored symlink owner"
    assert_eq "0:0" "$(stat -c '%u:%g' "$sandbox/outside/real.txt")" "symlink target inside a directory backup is not followed"

    # optional: file capabilities survive when the filesystem supports them
    if command -v setcap > /dev/null 2>&1 && command -v getcap > /dev/null 2>&1; then
        target="$sandbox/etc/cap.conf"
        echo "CAP" > "$target"
        if setcap cap_net_raw+ep "$target" 2> /dev/null; then
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                backup_file_manifest_aware "$2/etc/cap.conf" "demo"
            '
            echo "CUSTOM" > "$target"
            chmod 0755 "$target"
            setcap -r "$target" 2> /dev/null || true
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                rollback_component "demo"
            '
            assert_contains "cap_net_raw" "$(getcap "$target" 2> /dev/null || true)" "file capability preserved on restore"
        else
            skip "file capability check (setcap not permitted here)"
        fi
    else
        skip "file capability check (setcap/getcap unavailable)"
    fi
}

# ---------------------------------------------------------------------------
# 47. root metadata failure is fatal for the record: target intact, record
#     kept, rollback rc=1 (simulated via a sitecustomize that fails lchown)
# ---------------------------------------------------------------------------
test_restore_metadata_failure_keeps_record() {
    if [ "$(id -u)" -ne 0 ]; then
        skip "restore metadata failure handling (root-only)"
        return 0
    fi
    local variant sandbox rc
    for variant in lchown copystat; do
        make_sandbox sandbox
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub" "$sandbox/fakepy"
        echo "ORIGINAL" > "$sandbox/etc/demo.conf"
        install_sudo_shim "$sandbox"
        if [ "$variant" = "lchown" ]; then
            cat > "$sandbox/fakepy/sitecustomize.py" << 'EOF'
import os


def _fail(*args, **kwargs):
    raise OSError(1, "simulated chown failure")


os.lchown = _fail
EOF
        else
            cat > "$sandbox/fakepy/sitecustomize.py" << 'EOF'
import shutil


def _fail(*args, **kwargs):
    raise OSError(1, "simulated copystat failure")


shutil.copystat = _fail
EOF
        fi

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        '
        echo "CUSTOM" > "$sandbox/etc/demo.conf"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" PYTHONPATH="$2/fakepy"
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "$variant failure must fail the rollback (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "$variant failure leaves the target intact"
        assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "$variant failure keeps the record"
    done
}

# ---------------------------------------------------------------------------
# 48. backup_file staging/publish error branches: mktemp, staging mkdir and
#     publish mv failures all clean up, leave BACKUP_LAST_PATH empty and
#     report the real error (the collision loop must not spin on them)
# ---------------------------------------------------------------------------
test_backup_staging_error_branches() {
    local sandbox real_mkdir
    real_mkdir="$(command -v mkdir)"

    # staging mktemp failure
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/mktemp"
    chmod +x "$sandbox/stub/mktemp"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        BACKUP_LAST_PATH="sentinel"
        rc=0
        backup_file "$2/etc/demo.conf" || rc=$?
        echo "$rc" > "$2/backup.rc"
        echo "$BACKUP_LAST_PATH" > "$2/backup.last"
    ' > "$sandbox/out.txt" 2>&1
    assert_eq "1" "$(cat "$sandbox/backup.rc")" "mktemp failure fails backup_file"
    assert_eq "" "$(cat "$sandbox/backup.last")" "mktemp failure leaves BACKUP_LAST_PATH empty"
    assert_contains "Failed to create staging directory" "$(cat "$sandbox/out.txt")" "mktemp failure is reported"

    # staging mkdir failure (the base dir mkdir still works)
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    cat > "$sandbox/stub/mkdir" << EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in
        */.staging.*)
            echo "stub mkdir: staging denied" >&2
            exit 1
            ;;
    esac
done
exec $real_mkdir "\$@"
EOF
    chmod +x "$sandbox/stub/mkdir"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        BACKUP_LAST_PATH="sentinel"
        rc=0
        backup_file "$2/etc/demo.conf" || rc=$?
        echo "$rc" > "$2/backup.rc"
        echo "$BACKUP_LAST_PATH" > "$2/backup.last"
    ' > "$sandbox/out.txt" 2>&1
    assert_eq "1" "$(cat "$sandbox/backup.rc")" "staging mkdir failure fails backup_file"
    assert_eq "" "$(cat "$sandbox/backup.last")" "staging mkdir failure leaves BACKUP_LAST_PATH empty"
    assert_eq "0" "$(find "$sandbox/backups" -name '.staging.*' 2> /dev/null | wc -l)" "staging mkdir failure cleans staging"
    assert_contains "Failed to create staging directory" "$(cat "$sandbox/out.txt")" "staging mkdir failure is reported"

    # publish mv failure
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/mv"
    chmod +x "$sandbox/stub/mv"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        BACKUP_LAST_PATH="sentinel"
        rc=0
        backup_file "$2/etc/demo.conf" || rc=$?
        echo "$rc" > "$2/backup.rc"
        echo "$BACKUP_LAST_PATH" > "$2/backup.last"
    ' > "$sandbox/out.txt" 2>&1
    assert_eq "1" "$(cat "$sandbox/backup.rc")" "publish mv failure fails backup_file"
    assert_eq "" "$(cat "$sandbox/backup.last")" "publish mv failure leaves BACKUP_LAST_PATH empty"
    assert_eq "0" "$(find "$sandbox/backups" -mindepth 1 2> /dev/null | wc -l)" "publish mv failure removes staging and the claimed root"
    assert_contains "Failed to publish backup" "$(cat "$sandbox/out.txt")" "publish mv failure is reported"

    # real mkdir error: the root path is occupied by a regular file. This is
    # not a collision, so it must abort immediately (old loop: 1000 spins)
    # with the real error, cleaning staging.
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/stub"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    printf '#!/usr/bin/env bash\nprintf "20260101_000000000000000\\n"\n' > "$sandbox/stub/date"
    chmod +x "$sandbox/stub/date"
    : > "$sandbox/backups/20260101_000000000000000"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        BACKUP_LAST_PATH="sentinel"
        rc=0
        backup_file "$2/etc/demo.conf" || rc=$?
        echo "$rc" > "$2/backup.rc"
        echo "$BACKUP_LAST_PATH" > "$2/backup.last"
    ' > "$sandbox/out.txt" 2>&1
    assert_eq "1" "$(cat "$sandbox/backup.rc")" "occupied backup root fails backup_file"
    assert_eq "" "$(cat "$sandbox/backup.last")" "occupied backup root leaves BACKUP_LAST_PATH empty"
    assert_eq "0" "$(find "$sandbox/backups" -name '.staging.*' 2> /dev/null | wc -l)" "occupied backup root cleans staging"
    assert_contains "Failed to create backup directory" "$(cat "$sandbox/out.txt")" "occupied backup root reports the real mkdir error"
    if grep -q "Failed to allocate a unique backup directory" "$sandbox/out.txt"; then
        fail "occupied backup root must not spin through the collision loop"
    else
        ok
    fi
    if [ -f "$sandbox/backups/20260101_000000000000000" ]; then ok; else fail "occupied backup root preserved"; fi
}

# ---------------------------------------------------------------------------
# 49. relative paths terminate in path_absent without a sudo probe (the
#     ancestor walk used to loop forever because dirname "." is ".")
# ---------------------------------------------------------------------------
test_relative_path_absent() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/stub"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
    chmod +x "$sandbox/stub/sudo"

    rc="$(run_sandboxed_timeout "$sandbox" 10 '
        export PATH="$2/stub:$PATH"
        cd "$2" || exit 1
        source "$1/lib/backup.sh"
        rc=0
        path_absent "relative/missing-path" || rc=$?
        echo "$rc" > "$2/path.rc"
        MANIFEST_DIR="relative-manifest"
        MANIFEST_FILE="$MANIFEST_DIR/install-manifest.json"
        rc=0
        manifest_path_absent || rc=$?
        echo "$rc" > "$2/manifest.rc"
    ')"
    if [ "$rc" -ne 124 ]; then
        ok
    else
        fail "relative path_absent must not hang"
    fi
    assert_eq "0" "$(cat "$sandbox/path.rc")" "relative missing path is provably absent (rc=0)"
    assert_eq "0" "$(cat "$sandbox/manifest.rc")" "relative manifest dir without sudo is provably absent (rc=0)"
}

# ---------------------------------------------------------------------------
# 50. service restore honesty: only real action results decide; `cat`
#     failures never prove absence, failed teardown is re-checked, a failed
#     restore keeps the record
# ---------------------------------------------------------------------------
test_service_restore_honesty() {
    local case_name svc_json envs expected_rc expected_left sandbox rc was_active was_enabled
    while IFS='|' read -r case_name svc_json envs expected_rc expected_left; do
        [ -n "$case_name" ] || continue
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        install_systemctl_state_stub "$sandbox"
        python3 - "$sandbox/manifest/install-manifest.json" "$svc_json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [json.loads(sys.argv[2])], "groups": []},
          open(sys.argv[1], "w"), indent=2)
EOF
        # complete defaults so one case cannot leak into the next
        export STUB_CAT_RC=0 STUB_ENABLE_RC=0 STUB_DISABLE_RC=0 STUB_START_RC=0 \
            STUB_STOP_RC=0 STUB_IS_ENABLED_RC=1 STUB_IS_ACTIVE_RC=3 \
            STUB_IS_ENABLED_OUT=disabled STUB_IS_ACTIVE_OUT=inactive STUB_DAEMON_RELOAD_RC=0
        eval "$envs"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "$expected_rc" "$rc" "$case_name: rollback rc"
        assert_eq "$expected_left" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "$case_name: service records left"
        was_active="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["was_active"])' "$svc_json")"
        if [ "$was_active" = "False" ] && grep -q "^start " "$sandbox/systemctl.log"; then
            fail "$case_name: started a unit that was inactive"
        else
            ok
        fi
        was_enabled="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["was_enabled"])' "$svc_json")"
        if [ "$was_enabled" = "False" ] && grep -q "^enable " "$sandbox/systemctl.log"; then
            fail "$case_name: enabled a unit that was disabled"
        else
            ok
        fi
        case "$case_name" in
            teardown_already_off)
                assert_contains "already disabled" "$(cat "$sandbox/out.txt")" "$case_name: disable warning"
                assert_contains "already inactive" "$(cat "$sandbox/out.txt")" "$case_name: stop warning"
                ;;
            teardown_bus_down)
                if grep -q "already disabled\|already inactive" "$sandbox/out.txt"; then
                    fail "$case_name: unknown state must not be reported as already off"
                else
                    ok
                fi
                ;;
            reload_fails)
                if grep -qE "^(enable|start) " "$sandbox/systemctl.log"; then
                    fail "$case_name: no enable/start after a failed daemon-reload"
                else
                    ok
                fi
                ;;
        esac
    done << 'CASES'
cat1_enable_fails|{"name":"demo.service","component":"demo","was_enabled":true,"was_active":false}|STUB_CAT_RC=1 STUB_ENABLE_RC=1|1|1
cat1_enable_ok|{"name":"demo.service","component":"demo","was_enabled":true,"was_active":false}|STUB_CAT_RC=1|0|0
teardown_ok|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}|STUB_CAT_RC=1|0|0
teardown_already_off|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}|STUB_DISABLE_RC=1 STUB_STOP_RC=1|0|0
teardown_bus_down|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}|STUB_DISABLE_RC=1 STUB_STOP_RC=1 STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT= STUB_IS_ACTIVE_RC=1 STUB_IS_ACTIVE_OUT=|1|1
teardown_absent|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}|STUB_DISABLE_RC=1 STUB_STOP_RC=1 STUB_IS_ENABLED_RC=4 STUB_IS_ENABLED_OUT=not-found STUB_IS_ACTIVE_RC=4 STUB_IS_ACTIVE_OUT=inactive|0|0
teardown_still_active|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}|STUB_DISABLE_RC=1 STUB_IS_ENABLED_RC=0 STUB_IS_ENABLED_OUT=enabled|1|1
teardown_timeout|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}|STUB_DISABLE_RC=1; export STUB_SLEEP_VERB=is-enabled STUB_SLEEP_SECONDS=3 CROS_SYSTEMCTL_QUERY_TIMEOUT=1|1|1
cat0_enable_fails|{"name":"demo.service","component":"demo","was_enabled":true,"was_active":false}|STUB_CAT_RC=0 STUB_ENABLE_RC=1|1|1
active_start_fails|{"name":"demo.service","component":"demo","was_enabled":false,"was_active":true}|STUB_START_RC=1|1|1
reload_fails|{"name":"demo.service","component":"demo","was_enabled":true,"was_active":true}|STUB_DAEMON_RELOAD_RC=1|1|1
CASES
    unset STUB_CAT_RC STUB_ENABLE_RC STUB_DISABLE_RC STUB_START_RC \
        STUB_STOP_RC STUB_IS_ENABLED_RC STUB_IS_ACTIVE_RC STUB_DAEMON_RELOAD_RC \
        STUB_IS_ENABLED_OUT STUB_IS_ACTIVE_OUT STUB_SLEEP_VERB STUB_SLEEP_SECONDS \
        CROS_SYSTEMCTL_QUERY_TIMEOUT
}

# ---------------------------------------------------------------------------
# 51. service restore ordering: enable/start run after the file records were
#     restored, with daemon-reload in between
# ---------------------------------------------------------------------------
test_service_restore_ordering() {
    local sandbox unit_file expected
    make_sandbox sandbox
    unit_file="$sandbox/usr/lib/systemd/system/demo.service"
    mkdir -p "$(dirname "$unit_file")" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "ORIGINAL-UNIT" > "$unit_file"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/usr/lib/systemd/system/demo.service" "demo"
    '
    echo "CUSTOM-UNIT" > "$unit_file"

    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_SYSTEMCTL_LOG"
case "${1:-}" in
    disable | stop)
        printf 'unit-at-%s=%s\n' "$1" "$(cat "$STUB_UNIT_FILE" 2> /dev/null)" >> "$STUB_SYSTEMCTL_LOG"
        ;;
    enable)
        printf 'unit-at-enable=%s\n' "$(cat "$STUB_UNIT_FILE" 2> /dev/null)" >> "$STUB_SYSTEMCTL_LOG"
        ;;
esac
exit 0
EOF
    chmod +x "$sandbox/stub/systemctl"
    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).extend([
    {"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True},
    {"name": "old.service", "component": "demo", "was_enabled": False, "was_active": False},
])
json.dump(d, open(mp, "w"), indent=2)
EOF

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            STUB_UNIT_FILE="$2/usr/lib/systemd/system/demo.service"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    '
    assert_eq "ORIGINAL-UNIT" "$(cat "$unit_file")" "unit file restored by the file record"
    expected="$(printf 'disable old.service\nunit-at-disable=CUSTOM-UNIT\nstop old.service\nunit-at-stop=CUSTOM-UNIT\ndaemon-reload\nenable demo.service\nunit-at-enable=ORIGINAL-UNIT\nstart demo.service')"
    assert_eq "$expected" "$(cat "$sandbox/systemctl.log")" "teardown runs before the file restore and enable/start after it, with daemon-reload in between"
}

# ---------------------------------------------------------------------------
# 52. EC uninstall preflight: an untrusted manifest aborts before any
#     hardware/service/file side effect
# ---------------------------------------------------------------------------
test_ec_uninstall_preflight() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    printf '{invalid json\n' > "$sandbox/manifest/install-manifest.json"
    install_ec_stubs "$sandbox"
    # A stub at the injected EC control path proves the preflight stops
    # uninstall before any hardware command (the path is otherwise real).
    printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
    chmod +x "$sandbox/ec-control"

    run_ec_uninstall() {
        run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
            CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
            CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            uninstall_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }

    rc="$(run_ec_uninstall)"
    assert_eq "1" "$(cat "$sandbox/rc")" "corrupt manifest aborts EC uninstall"
    assert_eq "" "$(cat "$sandbox/calls.log" 2> /dev/null || true)" "no side-effect command runs before the manifest preflight"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "corrupt manifest is reported by the preflight"
    assert_contains "not trustworthy" "$(cat "$sandbox/out.txt")" "untrusted manifest is reported"

    # dry-run policy: warn and preview instead of aborting
    rc="$(DRY_RUN=1 run_ec_uninstall)"
    assert_eq "0" "$(cat "$sandbox/rc")" "dry-run continues on an untrusted manifest"
    assert_contains "Preview only" "$(cat "$sandbox/out.txt")" "dry-run warns instead of aborting"

    # structurally valid manifest with one malformed record: the strict
    # preflight must still abort before any side effect
    printf '{"version":"2.0","records":[{"target":123,"component":"demo","was_existing":true}],"services":[],"groups":[]}\n' \
        > "$sandbox/manifest/install-manifest.json"
    : > "$sandbox/calls.log"
    rc="$(run_ec_uninstall)"
    assert_eq "1" "$(cat "$sandbox/rc")" "malformed record aborts EC uninstall"
    assert_eq "" "$(cat "$sandbox/calls.log")" "no side-effect command runs for a malformed record"
    assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "malformed record is reported by the preflight"
    if grep -qE "battery-full|fan-auto|systemctl|kbd-backlight" "$sandbox/calls.log" 2> /dev/null; then
        fail "no battery/fan/systemctl/user-unit action for a malformed record"
    else
        ok
    fi

    # unreadable (permission) manifest: simulated EACCES via a python
    # wrapper plus a failing sudo, so it works even when the suite is root
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    cat > "$sandbox/stub/python3" << EOF
#!/usr/bin/env bash
if [ "\${FAKE_SUDO:-0}" != "1" ]; then
    exit 3
fi
exec "$(command -v python3)" "\$@"
EOF
    chmod +x "$sandbox/stub/python3"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
    chmod +x "$sandbox/stub/sudo"
    : > "$sandbox/calls.log"
    rc="$(run_ec_uninstall)"
    assert_eq "1" "$(cat "$sandbox/rc")" "unreadable manifest aborts EC uninstall"
    assert_eq "" "$(cat "$sandbox/calls.log")" "no side-effect command runs for an unreadable manifest"
    assert_contains "Unreadable install manifest" "$(cat "$sandbox/out.txt")" "permission problem is reported distinctly"

    # positive signal: a valid manifest continues (the EC stub is reached)
    rm -f "$sandbox/stub/python3"
    install_sudo_shim "$sandbox"
    : > "$sandbox/calls.log"
    rc="$(run_ec_uninstall)"
    assert_eq "0" "$(cat "$sandbox/rc")" "valid manifest continues EC uninstall"
    assert_contains "ec-control battery-full" "$(cat "$sandbox/calls.log")" "EC control stub is reached with a valid manifest"
}

# ---------------------------------------------------------------------------
# 53. EC uninstall happy path: rollback + group cleanup + daemon-reload
# ---------------------------------------------------------------------------
test_ec_uninstall_happy_path() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub" "$sandbox/home/.config/systemd/user"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "ec", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    install_ec_stubs "$sandbox"
    # Injected paths: the real EC binary/user-unit locations are untouched.
    printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
    chmod +x "$sandbox/ec-control"
    echo "user unit" > "$sandbox/home/.config/systemd/user/kbd-backlight-follow-idle.service"
    echo "kbd script" > "$sandbox/kbd-follow-idle.sh"
    # real rm for the sandboxed paths (the generic stub would hide the result)
    rm -f "$sandbox/stub/rm"
    cat > "$sandbox/stub/getent" << EOF
#!/usr/bin/env bash
case "\${1:-}" in
    group) exit 0 ;;
    passwd) printf 'testuser:x:1000:1000::$sandbox/home:/bin/bash\n' ;;
esac
exit 0
EOF
    chmod +x "$sandbox/stub/getent"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
            CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
            CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
            CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
            CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
        repo="$1"
        sb="$2"
        set --
        source "$repo/ec/install-ec.sh"
        rc=0
        uninstall_ec_tools || rc=$?
        echo "$rc" > "$sb/rc"
    ')"
    assert_eq "0" "$(cat "$sandbox/rc")" "EC uninstall happy path succeeds"
    assert_contains "ec-control battery-full" "$(cat "$sandbox/calls.log")" "hardware state restored through the injected binary"
    assert_contains "ec-control fan-auto" "$(cat "$sandbox/calls.log")" "fan restored through the injected binary"
    assert_contains "-d testuser plugdev" "$(cat "$sandbox/calls.log")" "group membership removed through the stub"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$manifest")" "group record dropped after cleanup"
    assert_contains "daemon-reload" "$(cat "$sandbox/calls.log")" "daemon-reload runs after cleanup"
    if [ -e "$sandbox/home/.config/systemd/user/kbd-backlight-follow-idle.service" ]; then
        fail "user unit must be removed"
    else
        ok
    fi
    if [ -e "$sandbox/kbd-follow-idle.sh" ]; then
        fail "kbd follow script must be removed"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 54. EC install group ordering: the record is persisted before usermod, and
#     it is undone when usermod fails; a failed record write skips usermod
# ---------------------------------------------------------------------------
test_ec_group_ordering() {
    local sandbox rec_rc

    ec_install_run() {
        # $1=sandbox: install_ec_tools with the real group block, capturing
        # both its rc and its full output.
        run_sandboxed_capture "$1" "$1/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                STUB_USER_GROUPS="${STUB_USER_GROUPS:-users}" STUB_MANIFEST="$2/manifest/install-manifest.json" \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
                CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            install_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }

    ec_group_count() {
        python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$1/manifest/install-manifest.json"
    }

    ec_new_sandbox() {
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_ec_stubs "$sandbox"
    }

    # 1. happy path: record exists when usermod runs, rc0, success + warn
    ec_new_sandbox
    cat > "$sandbox/stub/usermod" << 'EOF'
#!/usr/bin/env bash
printf 'usermod %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if any(g.get("group") == "plugdev" for g in d.get("groups", [])) else 1)' "$STUB_MANIFEST"; then
    printf 'record-at-usermod=yes\n' >> "${STUB_CALL_LOG}"
else
    printf 'record-at-usermod=no\n' >> "${STUB_CALL_LOG}"
fi
exit 0
EOF
    chmod +x "$sandbox/stub/usermod"
    ec_install_run "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "happy path install rc0"
    assert_contains "usermod -aG plugdev testuser" "$(cat "$sandbox/calls.log")" "usermod adds the user to plugdev"
    assert_contains "record-at-usermod=yes" "$(cat "$sandbox/calls.log")" "group record persisted before usermod"
    assert_eq "1" "$(ec_group_count "$sandbox")" "group record written"
    assert_contains "added to plugdev" "$(cat "$sandbox/out.txt")" "new membership is announced"
    assert_contains "installed successfully" "$(cat "$sandbox/out.txt")" "happy path prints the success section"

    # 2. usermod failure: record undone, rc!=0, no success/false announce
    ec_new_sandbox
    cat > "$sandbox/stub/usermod" << 'EOF'
#!/usr/bin/env bash
printf 'usermod %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/usermod"
    ec_install_run "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "usermod failure must make install return nonzero"; fi
    assert_eq "0" "$(ec_group_count "$sandbox")" "group record removed after usermod failure"
    if grep -q "installed successfully" "$sandbox/out.txt"; then fail "usermod failure must not print the success section"; else ok; fi
    if grep -q "added to plugdev" "$sandbox/out.txt"; then fail "usermod failure must not announce a membership"; else ok; fi
    if grep -q "Configured udev access" "$sandbox/out.txt"; then fail "usermod failure must not announce configured udev access"; else ok; fi

    # 3. manifest write failure: usermod is never called, rc!=0
    ec_new_sandbox
    run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
            STUB_USER_GROUPS="users" STUB_MANIFEST="$2/manifest/install-manifest.json" \
            CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
            CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
            CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
            CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
        repo="$1"
        sb="$2"
        set --
        source "$repo/ec/install-ec.sh"
        manifest_add_group() { return 1; }
        rc=0
        install_ec_tools || rc=$?
        echo "$rc" > "$sb/rc"
    ' > /dev/null 2>&1
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "record write failure must make install return nonzero"; fi
    if grep -q "^usermod" "$sandbox/calls.log" 2> /dev/null; then
        fail "usermod must not run when the group record cannot be written"
    else
        ok
    fi
    if grep -q "installed successfully" "$sandbox/out.txt"; then fail "record write failure must not print the success section"; else ok; fi

    # 4. pre-existing record: a usermod failure must NOT delete it
    ec_new_sandbox
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "ec", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cat > "$sandbox/stub/usermod" << 'EOF'
#!/usr/bin/env bash
printf 'usermod %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/usermod"
    ec_install_run "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "usermod failure with a pre-existing record must return nonzero"; fi
    assert_eq "1" "$(ec_group_count "$sandbox")" "pre-existing group record survives a usermod failure"

    # 5. recorded state untrusted (stub rc2/rc3): refuse, no write, no
    #    usermod, manifest byte-identical on the second run
    for rec_rc in 2 3; do
        ec_new_sandbox
        ec_install_run "$sandbox"
        as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["groups"] = []
json.dump(d, open(mp, "w"), indent=2)
EOF
        cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
        : > "$sandbox/calls.log"
        run_sandboxed "$sandbox" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                STUB_USER_GROUPS="users" STUB_MANIFEST="$2/manifest/install-manifest.json" \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
                CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            manifest_group_recorded() { return '"$rec_rc"'; }
            manifest_add_group() { echo CALLED >> "$sb/group-write.log"; }
            rc=0
            install_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        ' > "$sandbox/out.txt" 2>&1
        if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "untrusted recorded state (rc=$rec_rc) must make install return nonzero"; fi
        if [ -e "$sandbox/group-write.log" ]; then fail "manifest_add_group must not run for untrusted state (rc=$rec_rc)"; else ok; fi
        if grep -q "^usermod" "$sandbox/calls.log" 2> /dev/null; then fail "usermod must not run for untrusted state (rc=$rec_rc)"; else ok; fi
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "manifest byte-identical for untrusted state (rc=$rec_rc)"
    done

    # 6. real malformed matching record: refused end-to-end, rc1
    ec_new_sandbox
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "ec", "was_member": 0}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    ec_install_run "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "malformed matching record must make install return nonzero"; fi
    if grep -q "^usermod" "$sandbox/calls.log" 2> /dev/null; then fail "usermod must not run for a malformed matching record"; else ok; fi
    assert_eq "1 0" "$(python3 -c 'import json,sys; g=json.load(open(sys.argv[1]))["groups"]; print(len(g), g[0].get("was_member"))' "$sandbox/manifest/install-manifest.json")" "malformed matching record is preserved"

    # 7. id -nG failure: cannot determine membership -> rc!=0, no record, no usermod
    ec_new_sandbox
    printf '#!/usr/bin/env bash\ncase "$1" in -nG) printf "users\\n"; exit 1 ;; esac\nexit 0\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"
    ec_install_run "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "membership lookup failure must make install return nonzero"; fi
    if grep -q "^usermod" "$sandbox/calls.log" 2> /dev/null; then fail "usermod must not run when membership is unknown"; else ok; fi
    assert_eq "0" "$(ec_group_count "$sandbox")" "no record written when membership is unknown"
    if grep -q "added to plugdev" "$sandbox/out.txt"; then fail "membership lookup failure must not announce a membership"; else ok; fi

    # 8. member/non-member controls record the right was_member
    ec_new_sandbox
    STUB_USER_GROUPS="plugdev" ec_install_run "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "member control rc0"
    assert_eq "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$sandbox/manifest/install-manifest.json")" "already-member recorded as true"
    if grep -q "added to plugdev" "$sandbox/out.txt"; then fail "already-member must not announce an add"; else ok; fi

    ec_new_sandbox
    STUB_USER_GROUPS="users" ec_install_run "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "non-member control rc0"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$sandbox/manifest/install-manifest.json")" "non-member recorded as false"

    # 9. id -u failure while a passwd entry exists is an unknown lookup, not
    #    a missing user: fail closed, no usermod, no record, no success
    ec_new_sandbox
    cat > "$sandbox/stub/id" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "id $*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    -u) exit 1 ;;
    -nG) printf '%s\n' "users" ;;
esac
exit 0
EOF
    chmod +x "$sandbox/stub/id"
    ec_install_run "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "id -u lookup failure must make install return nonzero"; fi
    if grep -q "^usermod" "$sandbox/calls.log" 2> /dev/null; then fail "usermod must not run when the UID lookup failed"; else ok; fi
    assert_eq "0" "$(ec_group_count "$sandbox")" "no record written when UID lookup failed"
    if grep -q "installed successfully" "$sandbox/out.txt"; then fail "UID lookup failure must not print the success section"; else ok; fi

    # 9b. truly nonexistent user (id fails, no passwd entry): warn-skip rc0
    ec_new_sandbox
    cat > "$sandbox/stub/id" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "id $*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/id"
    cat > "$sandbox/stub/getent" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "getent $*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    group) exit 0 ;;
    passwd) exit 1 ;;
esac
exit 0
EOF
    chmod +x "$sandbox/stub/getent"
    ec_install_run "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "nonexistent user control rc0"
    assert_contains "does not exist" "$(cat "$sandbox/out.txt")" "nonexistent user is warned and skipped"
}

# ---------------------------------------------------------------------------
# 55. audio WirePlumber failure aborts install_audio before mixers, service
#     restart and the completion message
# ---------------------------------------------------------------------------
test_audio_wireplumber_failure() {
    local sandbox rc

    # install failure
    make_sandbox sandbox
    mkdir -p "$sandbox/wp-src" "$sandbox/wp-dst" "$sandbox/stub" "$sandbox/manifest" "$sandbox/backups"
    echo "AVS" > "$sandbox/wp-src/50-avs-chell.conf"
    echo "DISABLE" > "$sandbox/wp-src/50-disable-suspend.conf"
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "install" ]; then
    exit 1
fi
exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 0
EOF
    chmod +x "$sandbox/stub/systemctl"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log"
        repo="$1"
        sb="$2"
        set --
        source "$repo/audio/install-audio.sh"
        # isolate install_audio from hardware probing and earlier steps
        check_dmi_board() { return 0; }
        check_avs_modules_local() { return 0; }
        check_avs_firmware_local() { return 0; }
        fix_ucm_fallbacks() { return 0; }
        fix_ucm_pcm_index() { return 0; }
        fix_mixers() { echo MIXERS-CALLED > "$sb/mixers.marker"; }
        get_real_user() { echo root; }
        get_real_user_uid() { echo 0; }
        WP_SRC_AVS="$sb/wp-src/50-avs-chell.conf"
        WP_SRC_DISABLE="$sb/wp-src/50-disable-suspend.conf"
        WP_DST="$sb/wp-dst"
        install_audio
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "WirePlumber install failure must fail install_audio (rc=$rc)"; fi
    if [ -e "$sandbox/mixers.marker" ]; then fail "mixers must not be touched after a WirePlumber failure"; else ok; fi
    if grep -q "AVS audio configuration complete" "$sandbox/out.txt"; then fail "completion message must not print after a WirePlumber failure"; else ok; fi
    if grep -q "^systemctl" "$sandbox/calls.log" 2> /dev/null; then fail "services must not be restarted after a WirePlumber failure"; else ok; fi

    # backup failure
    make_sandbox sandbox
    mkdir -p "$sandbox/wp-src" "$sandbox/wp-dst" "$sandbox/stub" "$sandbox/manifest" "$sandbox/backups"
    echo "AVS" > "$sandbox/wp-src/50-avs-chell.conf"
    echo "DISABLE" > "$sandbox/wp-src/50-disable-suspend.conf"
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 0
EOF
    chmod +x "$sandbox/stub/systemctl"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log"
        repo="$1"
        sb="$2"
        set --
        source "$repo/audio/install-audio.sh"
        check_dmi_board() { return 0; }
        check_avs_modules_local() { return 0; }
        check_avs_firmware_local() { return 0; }
        fix_ucm_fallbacks() { return 0; }
        fix_ucm_pcm_index() { return 0; }
        fix_mixers() { echo MIXERS-CALLED > "$sb/mixers.marker"; }
        get_real_user() { echo root; }
        get_real_user_uid() { echo 0; }
        backup_file_manifest_aware() { return 1; }
        WP_SRC_AVS="$sb/wp-src/50-avs-chell.conf"
        WP_SRC_DISABLE="$sb/wp-src/50-disable-suspend.conf"
        WP_DST="$sb/wp-dst"
        install_audio
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "WirePlumber backup failure must fail install_audio (rc=$rc)"; fi
    if [ -e "$sandbox/mixers.marker" ]; then fail "mixers must not be touched after a WirePlumber backup failure"; else ok; fi
    if grep -q "AVS audio configuration complete" "$sandbox/out.txt"; then fail "completion message must not print after a WirePlumber backup failure"; else ok; fi
    if grep -q "^systemctl" "$sandbox/calls.log" 2> /dev/null; then fail "services must not be restarted after a WirePlumber backup failure"; else ok; fi

    # non-root with legacy per-user configs: a failed deploy must leave them
    # untouched (no backup, no removal); a successful deploy removes them
    local mode
    for mode in install-fail backup-fail; do
        make_sandbox sandbox
        mkdir -p "$sandbox/wp-src" "$sandbox/wp-dst" "$sandbox/stub" "$sandbox/manifest" "$sandbox/backups" \
            "$sandbox/home/.config/wireplumber/wireplumber.conf.d"
        echo "AVS" > "$sandbox/wp-src/50-avs-chell.conf"
        echo "DISABLE" > "$sandbox/wp-src/50-disable-suspend.conf"
        echo "legacy rules" > "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf"
        echo "legacy chell" > "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-chell.conf"
        cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "install" ] && [ "${STUB_FAIL_INSTALL:-0}" = "1" ]; then
    exit 1
fi
exec "$@"
EOF
        chmod +x "$sandbox/stub/sudo"
        printf '#!/usr/bin/env bash\nprintf "systemctl %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\nexit 0\n' > "$sandbox/stub/systemctl"
        chmod +x "$sandbox/stub/systemctl"
        if [ "$mode" = "install-fail" ]; then
            export STUB_FAIL_INSTALL=1
        else
            unset STUB_FAIL_INSTALL
        fi
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log"
            repo="$1"
            sb="$2"
            set --
            source "$repo/audio/install-audio.sh"
            check_dmi_board() { return 0; }
            check_avs_modules_local() { return 0; }
            check_avs_firmware_local() { return 0; }
            fix_ucm_fallbacks() { return 0; }
            fix_ucm_pcm_index() { return 0; }
            fix_mixers() { echo MIXERS-CALLED > "$sb/mixers.marker"; }
            get_real_user() { echo testuser; }
            get_real_user_uid() { echo 1000; }
            getent() { case "$1" in passwd) printf "testuser:x:1000:1000::%s:/bin/bash\n" "$sb/home" ;; esac; }
            backup_file_manifest_aware() { return 1; }
            WP_SRC_AVS="$sb/wp-src/50-avs-chell.conf"
            WP_SRC_DISABLE="$sb/wp-src/50-disable-suspend.conf"
            WP_DST="$sb/wp-dst"
            install_audio
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "$mode: install_audio must fail (rc=$rc)"; fi
        if [ -e "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf" ] \
            && [ -e "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-chell.conf" ]; then
            ok
        else
            fail "$mode: legacy user configs must be left in place"
        fi
        assert_eq "0" "$(find "$sandbox/backups" -name '50-avs-*' 2> /dev/null | wc -l)" "$mode: legacy configs must not be backed up"
        if grep -q "Removed legacy" "$sandbox/out.txt"; then fail "$mode: legacy configs must not be reported removed"; else ok; fi
        if [ -e "$sandbox/mixers.marker" ]; then fail "$mode: mixers must not run"; else ok; fi
        if grep -q "^systemctl" "$sandbox/calls.log" 2> /dev/null; then fail "$mode: services must not restart"; else ok; fi
        if grep -q "AVS audio configuration complete" "$sandbox/out.txt"; then fail "$mode: no completion message"; else ok; fi
    done

    # success control (non-root): legacy configs are backed up and removed
    make_sandbox sandbox
    mkdir -p "$sandbox/wp-src" "$sandbox/wp-dst" "$sandbox/manifest" "$sandbox/backups" "$sandbox/stub" \
        "$sandbox/home/.config/wireplumber/wireplumber.conf.d"
    install_sudo_shim "$sandbox"
    printf '#!/usr/bin/env bash\nprintf "systemctl %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\nexit 0\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"
    echo "AVS" > "$sandbox/wp-src/50-avs-chell.conf"
    echo "DISABLE" > "$sandbox/wp-src/50-disable-suspend.conf"
    echo "legacy rules" > "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        repo="$1"
        sb="$2"
        set --
        source "$repo/audio/install-audio.sh"
        check_dmi_board() { return 0; }
        check_avs_modules_local() { return 0; }
        check_avs_firmware_local() { return 0; }
        fix_ucm_fallbacks() { return 0; }
        fix_ucm_pcm_index() { return 0; }
        fix_mixers() { return 0; }
        get_real_user() { echo testuser; }
        get_real_user_uid() { echo 1000; }
        getent() { case "$1" in passwd) printf "testuser:x:1000:1000::%s:/bin/bash\n" "$sb/home" ;; esac; }
        WP_SRC_AVS="$sb/wp-src/50-avs-chell.conf"
        WP_SRC_DISABLE="$sb/wp-src/50-disable-suspend.conf"
        WP_DST="$sb/wp-dst"
        install_audio
    ')"
    assert_eq "0" "$rc" "non-root success control rc0"
    if [ -e "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf" ]; then
        fail "legacy user config removed on success"
    else
        ok
    fi
    assert_contains "Removed legacy" "$(cat "$sandbox/out.txt")" "legacy removal is reported on success"

    # one missing WP source is an incomplete deployment: fail and leave the
    # legacy user configs untouched
    make_sandbox sandbox
    mkdir -p "$sandbox/wp-src" "$sandbox/wp-dst" "$sandbox/manifest" "$sandbox/backups" "$sandbox/stub" \
        "$sandbox/home/.config/wireplumber/wireplumber.conf.d"
    install_sudo_shim "$sandbox"
    echo "DISABLE" > "$sandbox/wp-src/50-disable-suspend.conf"
    echo "legacy rules" > "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        repo="$1"
        sb="$2"
        set --
        source "$repo/audio/install-audio.sh"
        check_dmi_board() { return 0; }
        check_avs_modules_local() { return 0; }
        check_avs_firmware_local() { return 0; }
        fix_ucm_fallbacks() { return 0; }
        fix_ucm_pcm_index() { return 0; }
        fix_mixers() { echo MIXERS-CALLED > "$sb/mixers.marker"; }
        get_real_user() { echo testuser; }
        get_real_user_uid() { echo 1000; }
        getent() { case "$1" in passwd) printf "testuser:x:1000:1000::%s:/bin/bash\n" "$sb/home" ;; esac; }
        WP_SRC_AVS="$sb/wp-src/does-not-exist.conf"
        WP_SRC_DISABLE="$sb/wp-src/50-disable-suspend.conf"
        WP_DST="$sb/wp-dst"
        install_audio
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "missing WP source must fail install_audio (rc=$rc)"; fi
    if [ -e "$sandbox/home/.config/wireplumber/wireplumber.conf.d/50-avs-rules.conf" ]; then ok; else fail "legacy configs must be left in place when a source is missing"; fi
    assert_eq "0" "$(find "$sandbox/backups" -name '50-avs-*' 2> /dev/null | wc -l)" "legacy configs must not be backed up when a source is missing"
    if grep -q "Removed legacy" "$sandbox/out.txt"; then fail "missing source must not report legacy removal"; else ok; fi
}

# ---------------------------------------------------------------------------
# 56. "nothing to rollback" warning: out-of-scope-only components still warn,
#     service-only components do not
# ---------------------------------------------------------------------------
test_rollback_match_warning() {
    local sandbox outside rc
    make_sandbox sandbox
    make_sandbox outside
    mkdir -p "$sandbox/manifest" "$outside/var/log"
    echo "OUT" > "$outside/var/log/foo.log"
    python3 - "$sandbox/manifest/install-manifest.json" "$outside/var/log/foo.log" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": True}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "out-of-scope-only rollback succeeds"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "out-of-scope record is skipped"
    assert_contains "no manifest records matched component demo" "$(cat "$sandbox/out.txt")" "out-of-scope-only component still warns"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "out-of-scope record remains in the manifest"

    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "service-only rollback succeeds"
    if grep -q "no manifest records matched" "$sandbox/out.txt"; then
        fail "service-only component must not warn nothing to rollback"
    else
        ok
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service-only record was actually removed"

    # attributable but malformed record: reported as a failure, and it is
    # not "nothing to rollback"
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": None}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed attributable record must fail the rollback (rc=$rc)"; fi
    if grep -q "no manifest records matched" "$sandbox/out.txt"; then
        fail "malformed attributable record must not warn nothing to rollback"
    else
        ok
    fi

    # non-dict record: a failure also suppresses the warning
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    printf '{"version":"2.0","records":[42],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "non-dict record must fail the rollback (rc=$rc)"; fi
    if grep -q "no manifest records matched" "$sandbox/out.txt"; then
        fail "failure must suppress the nothing-to-rollback warning"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 57. legacy glob fallback escapes glob metacharacters: a target named
#     foo[1] must not restore the decoy backup of foo1
# ---------------------------------------------------------------------------
test_rollback_glob_escape() {
    local variant sandbox target decoy_suffix rc
    # parent_bracket matters most: escaping only the basename would still let
    # the unescaped parent glob match the decoy.
    for variant in basename_bracket parent_bracket star question; do
        make_sandbox sandbox
        case "$variant" in
            basename_bracket)
                target="$sandbox/etc/foo[1]"
                decoy_suffix="etc/foo1"
                ;;
            parent_bracket)
                target="$sandbox/etc/pa[1]ren/foo.conf"
                decoy_suffix="etc/pa1ren/foo.conf"
                ;;
            star)
                target="$sandbox/etc/star*name.conf"
                decoy_suffix="etc/starXYZname.conf"
                ;;
            question)
                target="$sandbox/etc/q?.conf"
                decoy_suffix="etc/q1.conf"
                ;;
        esac
        mkdir -p "$(dirname "$target")" "$sandbox/manifest" \
            "$sandbox/backups/20260101000000000000000$sandbox/$(dirname "$decoy_suffix")"
        echo "CUSTOM" > "$target"
        echo "DECOY" > "$sandbox/backups/20260101000000000000000$sandbox/$decoy_suffix"
        python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
json.dump({"version": "1.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": True}]},
          open(sys.argv[1], "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "$variant: glob-char target with only a decoy backup must fail (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "$variant: decoy backup must not be restored over the real target"
        assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "$variant: record kept when no real backup exists"
    done
}

# ---------------------------------------------------------------------------
# 58. a recorded backup_path outside BACKUP_BASE_DIR is never trusted or
#     restored; the record is kept and the failure reported
# ---------------------------------------------------------------------------
test_rollback_backup_path_containment() {
    local sandbox rc mode_before outside
    # out-of-tree absolute path: rejected, target and manifest untouched
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/outside"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "EVIL" > "$sandbox/outside/evil.conf"
    cp "$sandbox/etc/demo.conf" "$sandbox/target.before"
    mode_before="$(stat -c '%a' "$sandbox/etc/demo.conf")"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/outside/evil.conf" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "out-of-tree backup_path must fail the rollback (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/etc/demo.conf" "$sandbox/target.before" "target byte-identical for an out-of-tree backup_path"
    assert_eq "$mode_before" "$(stat -c '%a' "$sandbox/etc/demo.conf")" "target mode unchanged for an out-of-tree backup_path"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "out-of-tree backup_path is reported"
    # The protective baseline write legitimately rewrites the manifest
    # before the refusal: assert semantically that the record is kept
    # with the initial canonical key as its _canonical_key baseline
    # (which is exactly the target key here), no quarantine marker.
    baseline_check="$(python3 -c 'import json,os,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r)==1 else {}; exp=os.path.normpath(os.path.join(os.path.realpath(os.path.dirname(sys.argv[2])), os.path.basename(sys.argv[2]))); print(len(r), rec.get("_canonical_key")==exp, "_rollback_quarantine" in rec, rec.get("was_existing"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf")"
    assert_eq "1 True False True" "$baseline_check" "out-of-tree backup_path: record kept with protective baseline only (no quarantine marker)"

    # relative-path escape out of the backup tree: still rejected
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups" "$sandbox/outside"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "EVIL" > "$sandbox/outside/evil.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": "backups/../outside/evil.conf"}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        cd "$2" || exit 1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "relative escape must fail the rollback (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "target untouched for a relative escape"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "relative escape is reported"

    # "<base>/.." names the base's parent: a ".." basename must be
    # rejected outright, not joined onto the resolved base (which a
    # naive startswith check would pass, restoring the parent tree
    # over a directory target). The target sits OUTSIDE the sandbox
    # (allowed via an explicit prefix override) so the parent tree
    # being restored does not contain the restore temp destination.
    make_sandbox sandbox
    outside="$(dirname "$sandbox")/$(basename "$sandbox")-outside"
    mkdir -p "$outside/appdir" "$sandbox/manifest" "$sandbox/backups"
    echo "CUSTOM" > "$outside/appdir/inner.conf"
    cp "$outside/appdir/inner.conf" "$sandbox/target.before"
    python3 - "$sandbox/manifest/install-manifest.json" "$outside/appdir" "$sandbox/backups/.." << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="$2/ $3/"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' "$outside")"
    if [ "$rc" -ne 0 ]; then ok; else fail "<base>/.. backup_path must fail the rollback (rc=$rc)"; fi
    assert_file_unchanged "$outside/appdir/inner.conf" "$sandbox/target.before" "directory target intact for a <base>/.. backup_path"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record kept for a <base>/.. backup_path"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "<base>/.. backup_path is reported"
    rm -rf -- "$outside"

    # "<base>/ts1/.." normpaths to the base itself: the base is not a
    # legitimate backup (a candidate must be strictly inside the tree),
    # so the same rejection applies
    make_sandbox sandbox
    mkdir -p "$sandbox/etc/appdir" "$sandbox/manifest" "$sandbox/backups/ts1"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    cp "$sandbox/etc/appdir/inner.conf" "$sandbox/target.before"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/appdir" "$sandbox/backups/ts1/.." << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "<base>/ts1/.. backup_path must fail the rollback (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/etc/appdir/inner.conf" "$sandbox/target.before" "directory target intact for a <base>/ts1/.. backup_path"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record kept for a <base>/ts1/.. backup_path"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "<base>/ts1/.. backup_path is reported"

    # a directory backup_path with a trailing slash names the same entry
    # and must still restore (round-1 behavior)
    make_sandbox sandbox
    mkdir -p "$sandbox/etc/appdir" "$sandbox/manifest" "$sandbox/backups/ts1/etc/appdir"
    echo "ORIGINAL" > "$sandbox/backups/ts1/etc/appdir/inner.conf"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/appdir" "$sandbox/backups/ts1/etc/appdir/" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "trailing-slash directory backup_path restores"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/appdir/inner.conf")" "trailing-slash backup content restored"

    # recorded final symlink to a DIRECTORY outside the backup tree, with a
    # trailing slash on the recorded path: containment resolves only the
    # parent, so the link itself is legitimate, but the slash must not make
    # restore dereference it and copy the outside tree into the target
    make_sandbox sandbox
    mkdir -p "$sandbox/etc/appdir" "$sandbox/manifest" "$sandbox/backups/ts1/etc" "$sandbox/outside-dir"
    echo "EVIL" > "$sandbox/outside-dir/marker.txt"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    ln -s "$sandbox/outside-dir" "$sandbox/backups/ts1/etc/appdir"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/appdir" "$sandbox/backups/ts1/etc/appdir/" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "trailing-slash recorded symlink-to-dir backup restores"
    if [ -L "$sandbox/etc/appdir" ] && [ "$(readlink "$sandbox/etc/appdir")" = "$sandbox/outside-dir" ]; then
        ok
    else
        fail "trailing-slash recorded symlink-to-dir restored as a link to the outside dir"
    fi
    if [ ! -L "$sandbox/etc/appdir" ] && [ -f "$sandbox/etc/appdir/marker.txt" ]; then
        fail "outside marker must not be copied into the target as a real file"
    else
        ok
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record consumed after trailing-slash symlink-to-dir restore"

    # recorded DANGLING symlink with a trailing slash: the recorded-reader
    # must hand the aware path the stripped path (a dangling link spelled
    # with a slash reads absent), and rollback must restore the link
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups/ts1/etc"
    echo "CUSTOM" > "$sandbox/etc/dangling-link"
    ln -s /nonexistent/dangling-target "$sandbox/backups/ts1/etc/dangling-link"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/dangling-link" "$sandbox/backups/ts1/etc/dangling-link/" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        recorded_out=""
        rrc=0
        recorded_out="$(manifest_recorded_backup "$2/etc/dangling-link")" || rrc=$?
        printf "%s\n" "$recorded_out" > "$2/recorded.txt"
        echo "$rrc" > "$2/recorded.rc"
    '
    assert_eq "0" "$(cat "$sandbox/recorded.rc")" "dangling trailing-slash recorded reader succeeds"
    assert_eq "$sandbox/backups/ts1/etc/dangling-link" "$(cat "$sandbox/recorded.txt")" "recorded reader returns the slash-stripped backup path"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "trailing-slash dangling recorded backup restores"
    if [ -L "$sandbox/etc/dangling-link" ] && [ "$(readlink "$sandbox/etc/dangling-link")" = "/nonexistent/dangling-target" ]; then
        ok
    else
        fail "dangling link restored with its original target"
    fi

    # recorded final symlink to a FILE with a trailing slash: must restore
    # the link, not fail the type validation on the slashed spelling
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups/ts1/etc"
    echo "OUTSIDE" > "$sandbox/outside-file.conf"
    echo "CUSTOM" > "$sandbox/etc/file-link"
    ln -s "$sandbox/outside-file.conf" "$sandbox/backups/ts1/etc/file-link"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/file-link" "$sandbox/backups/ts1/etc/file-link/" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo",
                        "was_existing": True, "backup_path": sys.argv[3]}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "trailing-slash recorded symlink-to-file backup restores"
    if [ -L "$sandbox/etc/file-link" ] && [ "$(readlink "$sandbox/etc/file-link")" = "$sandbox/outside-file.conf" ]; then
        ok
    else
        fail "symlink-to-file restored with its original target"
    fi

    # Legacy (no recorded path) with a trailing-slash TARGET: rollback
    # now normalizes the target (trailing slashes stripped) before any
    # filesystem operation, so the glob-found symlink backup restores as
    # a link onto the normalized target instead of failing EINVAL on a
    # rename onto the slash-terminated spelling. The no-slash control
    # below restores the same link.
    make_sandbox sandbox
    mkdir -p "$sandbox/etc/appdir" "$sandbox/manifest" "$sandbox/backups/ts1$sandbox/etc" "$sandbox/outside-dir"
    echo "EVIL" > "$sandbox/outside-dir/marker.txt"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    ln -s "$sandbox/outside-dir" "$sandbox/backups/ts1$sandbox/etc/appdir"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/appdir/" << 'EOF'
import json, sys
json.dump({"version": "1.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": True}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "legacy trailing-slash target restores (rc=0)"
    if [ -L "$sandbox/etc/appdir" ] && [ "$(readlink "$sandbox/etc/appdir")" = "$sandbox/outside-dir" ]; then
        ok
    else
        fail "legacy trailing-slash target restored as a link to the outside dir"
    fi
    assert_eq "EVIL" "$(cat "$sandbox/outside-dir/marker.txt")" "outside marker intact for a legacy trailing-slash target"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record consumed for a legacy trailing-slash target"

    # no-slash legacy control: the final-component symlink restores as a link
    make_sandbox sandbox
    mkdir -p "$sandbox/etc/appdir" "$sandbox/manifest" "$sandbox/backups/ts1$sandbox/etc" "$sandbox/outside-dir"
    echo "EVIL" > "$sandbox/outside-dir/marker.txt"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    ln -s "$sandbox/outside-dir" "$sandbox/backups/ts1$sandbox/etc/appdir"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/appdir" << 'EOF'
import json, sys
json.dump({"version": "1.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": True}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "no-slash legacy symlink-to-dir backup restores"
    if [ -L "$sandbox/etc/appdir" ] && [ "$(readlink "$sandbox/etc/appdir")" = "$sandbox/outside-dir" ]; then
        ok
    else
        fail "legacy symlink-to-dir restored as a link to the outside dir"
    fi

    # legitimate backup that IS an absolute symlink: must restore
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups"
    ln -s /usr/bin/true "$sandbox/etc/abs-link"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/abs-link" "demo"
    '
    rm "$sandbox/etc/abs-link"
    echo "replaced" > "$sandbox/etc/abs-link"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "absolute-symlink backup rollback succeeds"
    if [ -L "$sandbox/etc/abs-link" ] && [ "$(readlink "$sandbox/etc/abs-link")" = "/usr/bin/true" ]; then
        ok
    else
        fail "absolute symlink restored with its original target"
    fi

    # dangling absolute symlink: also legitimate and restorable
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups"
    ln -s /nonexistent/dangling-target "$sandbox/etc/dangling-link"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/dangling-link" "demo"
    '
    rm "$sandbox/etc/dangling-link"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dangling absolute-symlink backup rollback succeeds"
    if [ -L "$sandbox/etc/dangling-link" ] && [ "$(readlink "$sandbox/etc/dangling-link")" = "/nonexistent/dangling-target" ]; then
        ok
    else
        fail "dangling absolute symlink restored with its original target"
    fi
}

# ---------------------------------------------------------------------------
# 58a. legacy glob fallback containment: a symlinked timestamp dir or
#      subdirectory escaping BACKUP_BASE_DIR is skipped (record kept, rc!=0
#      when nothing contained remains); an escaping oldest match does not
#      hide a newer contained match, and a final-component absolute symlink
#      backup still restores its link text
# ---------------------------------------------------------------------------
test_rollback_legacy_glob_containment() {
    local sandbox rc
    write_legacy_manifest() {
        python3 - "$1" "$2" << 'EOF'
import json, sys
json.dump({"version": "1.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": True}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    }

    # symlinked timestamp directory pointing outside the backup tree
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups" "$sandbox/outside$sandbox/etc"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    cp "$sandbox/etc/demo.conf" "$sandbox/target.before"
    echo "EVIL" > "$sandbox/outside$sandbox/etc/demo.conf"
    ln -s "$sandbox/outside" "$sandbox/backups/202601010000000000000001"
    write_legacy_manifest "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "symlinked timestamp dir escape via legacy glob must fail (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/etc/demo.conf" "$sandbox/target.before" "target byte-identical for a symlinked timestamp dir escape"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record kept for a symlinked timestamp dir escape"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "symlinked timestamp dir escape is reported"

    # symlinked subdirectory under a real timestamp directory
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups/202601010000000000000001$sandbox" "$sandbox/outside$sandbox/etc"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    cp "$sandbox/etc/demo.conf" "$sandbox/target.before"
    echo "EVIL" > "$sandbox/outside$sandbox/etc/demo.conf"
    ln -s "$sandbox/outside$sandbox/etc" "$sandbox/backups/202601010000000000000001$sandbox/etc"
    write_legacy_manifest "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "symlinked subdirectory escape via legacy glob must fail (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/etc/demo.conf" "$sandbox/target.before" "target byte-identical for a symlinked subdirectory escape"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record kept for a symlinked subdirectory escape"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "symlinked subdirectory escape is reported"

    # oldest match escapes but a newer contained match exists: restore it
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups/202601020000000000000002$sandbox/etc" "$sandbox/outside$sandbox/etc"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "EVIL" > "$sandbox/outside$sandbox/etc/demo.conf"
    echo "ORIGINAL" > "$sandbox/backups/202601020000000000000002$sandbox/etc/demo.conf"
    ln -s "$sandbox/outside" "$sandbox/backups/202601010000000000000001"
    write_legacy_manifest "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "newer contained legacy match restores after the oldest escapes"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "contained newer legacy backup is restored, not the escaping oldest"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record dropped after contained legacy restore"
    assert_contains "outside the backup directory" "$(cat "$sandbox/out.txt")" "escaping oldest legacy match is reported"

    # final-component absolute symlink via the legacy glob: parent-only
    # resolution must still restore the link text
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/manifest" "$sandbox/backups/202601010000000000000001$sandbox/etc"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    ln -s /usr/bin/true "$sandbox/backups/202601010000000000000001$sandbox/etc/demo.conf"
    write_legacy_manifest "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "final-component absolute symlink via legacy glob succeeds"
    if [ -L "$sandbox/etc/demo.conf" ] && [ "$(readlink "$sandbox/etc/demo.conf")" = "/usr/bin/true" ]; then
        ok
    else
        fail "final-component absolute symlink restored with its original target via legacy glob"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "record dropped after final-component symlink legacy restore"
}

# ---------------------------------------------------------------------------
# 59. gpasswd failure: a stale record is dropped when the user is no longer
#     in the group, kept (with a warning) while the membership remains
# ---------------------------------------------------------------------------
test_group_remove_stale_record() {
    local sandbox rc
    write_group_manifest() {
        python3 - "$1" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    }

    # gpasswd fails but the user is not a member: drop the stale record
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_ec_stubs "$sandbox"
    cat > "$sandbox/stub/gpasswd" << 'EOF'
#!/usr/bin/env bash
printf 'gpasswd %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/gpasswd"
    write_group_manifest "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" STUB_USER_GROUPS="users"
        source "$1/lib/backup.sh"
        remove_group_membership "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "failed gpasswd with no membership returns success"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "stale group record removed when user is not a member"
    assert_contains "gpasswd -d testuser cros-testgrp" "$(cat "$sandbox/calls.log")" "gpasswd was attempted"

    # gpasswd fails and the user is still a member: keep the record
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_ec_stubs "$sandbox"
    cat > "$sandbox/stub/gpasswd" << 'EOF'
#!/usr/bin/env bash
printf 'gpasswd %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/gpasswd"
    write_group_manifest "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" STUB_USER_GROUPS="cros-testgrp"
        source "$1/lib/backup.sh"
        remove_group_membership "cros-testgrp" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "failed gpasswd while still a member must return nonzero"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "group record kept while user is still a member"
    assert_contains "still a member" "$(cat "$sandbox/out.txt")" "still-a-member failure is reported"

    # gpasswd fails and the membership lookup itself fails: keep, say so,
    # and never claim the user is gone
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_ec_stubs "$sandbox"
    cat > "$sandbox/stub/gpasswd" << 'EOF'
#!/usr/bin/env bash
printf 'gpasswd %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/gpasswd"
    printf '#!/usr/bin/env bash\nprintf "users\\n"\nexit 1\n' > "$sandbox/stub/id"
    chmod +x "$sandbox/stub/id"
    write_group_manifest "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log"
        source "$1/lib/backup.sh"
        remove_group_membership "cros-testgrp" "testuser" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "membership lookup failure must return nonzero"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$sandbox/manifest/install-manifest.json")" "group record kept on lookup failure"
    if grep -q "no longer in group" "$sandbox/out.txt"; then
        fail "lookup failure must not claim the user is no longer in the group"
    else
        ok
    fi
    assert_contains "Could not determine membership" "$(cat "$sandbox/out.txt")" "lookup failure is reported"

    # no matching record: neutral message, not "was already in group"
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        remove_group_membership "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "no group record is a no-op success"
    assert_contains "No group record for testuser@cros-testgrp" "$(cat "$sandbox/out.txt")" "no-record message is neutral"
    if grep -q "already in group" "$sandbox/out.txt"; then
        fail "no-record case must not claim the user was already a member"
    else
        ok
    fi

    # was_member true keeps the membership with the original message
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    printf '{"version":"2.0","records":[],"services":[],"groups":[{"group":"cros-testgrp","user":"testuser","component":"demo","was_member":true}]}\n' \
        > "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        remove_group_membership "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "was-member case is a no-op success"
    assert_contains "was already in group" "$(cat "$sandbox/out.txt")" "was-member message retained"
}

# ---------------------------------------------------------------------------
# 60. matching malformed group/service records make the writers FAIL CLOSED
#     (manifest byte-identical, record preserved), manifest_group_recorded
#     reports them untrusted (2), duplicates refuse, valid-only is a no-op,
#     and unrelated malformed entries survive a writer untouched.
# ---------------------------------------------------------------------------
test_manifest_matching_malformed_refused() {
    local sandbox manifest rc variant

    # matching malformed group records are refused, never replaced by live
    # state
    for variant in member_zero member_missing; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/manifest"
        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
rec = {"group": "plugdev", "user": "testuser", "component": "ec", "was_member": True}
if variant == "member_zero":
    rec["was_member"] = 0
else:
    del rec["was_member"]
json.dump({"version": "2.0", "records": [], "services": [], "groups": [rec]}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rc=0
            manifest_group_recorded "plugdev" "testuser" "ec" || rc=$?
            echo "$rc" > "$2/group.rc"
            manifest_add_group "plugdev" "testuser" "ec" "1" || echo refused > "$2/add.out"
        '
        assert_eq "2" "$(cat "$sandbox/group.rc")" "group $variant stays untrusted (rc=2)"
        assert_eq "refused" "$(cat "$sandbox/add.out" 2> /dev/null || true)" "group $variant write is refused"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "group $variant refusal preserves the manifest"
    done

    # matching malformed service records are refused even when the live
    # state would produce a "nice" replacement
    for variant in enabled_null enabled_zero; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        install_systemctl_state_stub "$sandbox"
        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
rec = {"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}
rec["was_enabled"] = None if variant == "enabled_null" else 0
json.dump({"version": "2.0", "records": [], "services": [rec], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_IS_ENABLED_RC=0 STUB_IS_ACTIVE_RC=0
            source "$1/lib/backup.sh"
            manifest_add_service "demo.service" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "service $variant write must be refused (rc=$rc)"; fi
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "service $variant refusal preserves the manifest"
    done

    # duplicate valid+invalid: refuse, preserve both
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "ec", "was_member": True},
                      {"group": "plugdev", "user": "testuser", "component": "ec", "was_member": 0}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "ec" "0"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "duplicate valid+invalid group write must be refused (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "duplicate valid+invalid group records both preserved"

    # valid-only matching record: first wins, no write at all
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "ec", "was_member": True}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "ec" "0"
    ')"
    assert_eq "0" "$rc" "valid-only matching group write succeeds as a no-op"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "valid-only matching group manifest byte-identical"
    assert_eq "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$manifest")" "valid matching group record not overwritten"

    # unrelated malformed entries are preserved by a writer
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": 123, "component": "other", "was_existing": True}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/new.conf" "demo" "0" ""
    '
    assert_eq "2" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "unrelated malformed record preserved by a writer"
    assert_eq "123" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["target"])' "$manifest")" "unrelated malformed record kept as-is"

    # manifest_add_entry: matching malformed record refused
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/etc"
    python3 - "$manifest" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": None}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "add_entry over a matching malformed record must be refused (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_entry refusal preserves the manifest"

    # manifest_add_entry: minting the contradictory record is refused
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/etc"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/new.conf" "demo" "0" "/var/backups/original"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "minting was_existing=false with a backup_path must be refused (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "contradiction refusal preserves the manifest"
}

# ---------------------------------------------------------------------------
# 61. backup-restore.sh --list shows every record of a populated manifest
# ---------------------------------------------------------------------------
test_list_populated() {
    local sandbox
    make_sandbox sandbox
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
            skip "--list pre-3.12 interpreter checks (python3.10/python3.11) not exercised; not required for ordinary runs"
        fi
    fi
}

# ---------------------------------------------------------------------------
# 62. backup-restore.sh --list with an empty manifest reports zero entries
# ---------------------------------------------------------------------------
test_list_empty() {
    local sandbox
    make_sandbox sandbox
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
# 63. backup-restore.sh --list with no manifest keeps its current behavior:
#     informational message, success exit, and nothing is created
# ---------------------------------------------------------------------------
test_list_no_manifest() {
    local sandbox
    make_sandbox sandbox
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
# 64. backup-restore.sh --list with a corrupt manifest fails cleanly:
#     nonzero exit, clear error on stderr, no traceback, manifest untouched
# ---------------------------------------------------------------------------
test_list_corrupt_manifest() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{ not json\n\n\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 65. backup-restore.sh --list with a 0-byte manifest: invalid JSON, so it
#     fails cleanly like any other corrupt manifest and stays untouched
# ---------------------------------------------------------------------------
test_list_zero_byte_manifest() {
    local sandbox
    make_sandbox sandbox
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
# 66. backup-restore.sh --list with a valid-JSON but wrong-shape manifest
#     (records is an object, not a list) fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_records_not_list() {
    local sandbox
    make_sandbox sandbox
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
# 67. backup-restore.sh --list with a top-level JSON array (not an object)
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_top_level_array() {
    local sandbox
    make_sandbox sandbox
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
# 68. backup-restore.sh --list with a manifest missing "records" fails
#     cleanly as corrupt (contrast case 14: "records":[] succeeds)
# ---------------------------------------------------------------------------
test_list_missing_records() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '%s\n' '{"version":"2.0","services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "records is missing"
}

# ---------------------------------------------------------------------------
# 69. backup-restore.sh --list with a non-object record after a valid one
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_mixed_valid_then_nonobject_record() {
    local sandbox
    make_sandbox sandbox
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
# 70. backup-restore.sh --list with a record whose component/target/
#     installed_at fields have wrong types (or are missing) fails cleanly
#     as corrupt
# ---------------------------------------------------------------------------
test_list_bad_field_types() {
    local sandbox
    make_sandbox sandbox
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
# 71. backup-restore.sh --list with a legacy (1.0) record lacking the
#     optional fields plus unknown extra keys still lists successfully
# ---------------------------------------------------------------------------
test_list_legacy_record_without_optional_fields() {
    local sandbox
    make_sandbox sandbox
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
# 72. backup-restore.sh --list escapes surrogates and control characters
#     in record fields instead of emitting raw bytes that could forge
#     extra listing rows. Sub-fixtures also cover a literal backslash
#     versus a newline, C1/Zl/Zp/bidi and astral-tag escapes, and
#     printable Unicode preservation.
# ---------------------------------------------------------------------------
test_list_surrogate_and_controls_escaped() {
    local sandbox
    make_sandbox sandbox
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
# 73. backup-restore.sh --list with services/groups of the wrong type
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_services_groups_wrong_type() {
    local sandbox
    make_sandbox sandbox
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
# 74. backup-restore.sh --list with invalid UTF-8 bytes in the manifest
#     fails cleanly as corrupt
# ---------------------------------------------------------------------------
test_list_invalid_utf8_manifest() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[{"target":"/etc/\xff.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 75. backup-restore.sh --list with a non-regular manifest path (a
#     directory, a dangling symlink, then a FIFO) fails without
#     claiming the manifest may be corrupt
# ---------------------------------------------------------------------------
test_list_nonregular_manifest() {
    local sandbox
    make_sandbox sandbox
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
# 76. backup-restore.sh --list without python3 fails closed
# ---------------------------------------------------------------------------
test_list_no_python_fallback() {
    local sandbox
    make_sandbox sandbox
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
# 77. backup-restore.sh --list reports the manifest listing before a
#     backup-directory ls failure, then fails with a clear error
# ---------------------------------------------------------------------------
test_list_backup_ls_failure() {
    local sandbox
    make_sandbox sandbox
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
# 78. backup-restore.sh --list with raw UTF-8 bytes in a target still
#     lists under the C locale with coercion/UTF-8 mode disabled
# ---------------------------------------------------------------------------
test_list_raw_utf8_ascii_locale() {
    local sandbox
    make_sandbox sandbox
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
# 79. backup-restore.sh --list write failures (/dev/full, closed stdout,
#     broken pipe) fail cleanly without a traceback or a corrupt claim
# ---------------------------------------------------------------------------
test_list_write_failures() {
    local sandbox
    make_sandbox sandbox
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
# 80. backup-restore.sh --list with a BOM-prefixed valid manifest
#     fails cleanly as corrupt (plain utf-8 matches lib/backup.sh readers)
# ---------------------------------------------------------------------------
test_list_bom_manifest() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    printf '\357\273\277%s\n' '{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"demo","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before.json"

    local rc=0
    run_list "$sandbox" || rc=$?
    assert_corrupt_list_result "$sandbox" "$rc" "$sandbox/before.json" "could not read manifest"
}

# ---------------------------------------------------------------------------
# 61. manifest_add_service classifies unit state only from documented
#     rc+stdout token pairs: bus-down/timeout/exec-missing are unknown
#     (rc1, no record), absent and known states record exact booleans,
#     and `cat` is never consulted
# ---------------------------------------------------------------------------
test_service_capture_classification() {
    local case_name envs expected_rc expected_record sandbox rc record tool
    while IFS='|' read -r case_name envs expected_rc expected_record; do
        [ -n "$case_name" ] || continue
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        install_systemctl_state_stub "$sandbox"
        export STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT=disabled \
            STUB_IS_ACTIVE_RC=3 STUB_IS_ACTIVE_OUT=inactive \
            STUB_CAT_RC=0 STUB_IS_ENABLED_ERR="" STUB_IS_ACTIVE_ERR=""
        eval "$envs"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            manifest_add_service "demo.service" "demo"
        ')"
        assert_eq "$expected_rc" "$rc" "$case_name: capture rc"
        if [ -f "$sandbox/manifest/install-manifest.json" ]; then
            record="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get("services", []); print("none" if not s else "%s %s" % (s[0]["was_enabled"], s[0]["was_active"]))' "$sandbox/manifest/install-manifest.json")"
        else
            record="none"
        fi
        assert_eq "$expected_record" "$record" "$case_name: recorded state"
        if [ "$expected_record" = "none" ] && [ "$expected_rc" -ne 0 ]; then
            assert_contains "Cannot determine" "$(cat "$sandbox/out.txt")" "$case_name: unknown state is reported"
        fi
    done << 'CASES'
bus_down|STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT= STUB_IS_ENABLED_ERR="無法連線到系統匯流排" STUB_IS_ACTIVE_RC=1 STUB_IS_ACTIVE_OUT=|1|none
absent|STUB_IS_ENABLED_RC=4 STUB_IS_ENABLED_OUT=not-found STUB_IS_ACTIVE_RC=4 STUB_IS_ACTIVE_OUT=inactive|0|False False
enabled_active|STUB_IS_ENABLED_RC=0 STUB_IS_ENABLED_OUT=enabled STUB_IS_ACTIVE_RC=0 STUB_IS_ACTIVE_OUT=active|0|True True
disabled_inactive||0|False False
masked|STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT=masked|0|False False
static|STUB_IS_ENABLED_RC=0 STUB_IS_ENABLED_OUT=static|0|False False
cat_fail_known|STUB_CAT_RC=1 STUB_IS_ENABLED_RC=0 STUB_IS_ENABLED_OUT=enabled STUB_IS_ACTIVE_RC=0 STUB_IS_ACTIVE_OUT=active|0|True True
whitespace_token|STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT=" disabled " STUB_IS_ACTIVE_RC=3 STUB_IS_ACTIVE_OUT=" inactive "|0|False False
CASES
    unset STUB_IS_ENABLED_RC STUB_IS_ENABLED_OUT STUB_IS_ACTIVE_RC STUB_IS_ACTIVE_OUT \
        STUB_CAT_RC STUB_IS_ENABLED_ERR STUB_IS_ACTIVE_ERR

    # systemctl missing entirely: unknown, rc1, nothing recorded
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/farm"
    install_sudo_shim "$sandbox"
    for tool in bash cat chmod cp date dirname env id ls mkdir mv python3 rm timeout; do
        ln -s "$(command -v "$tool")" "$sandbox/farm/$tool" 2> /dev/null || true
    done
    cp "$sandbox/stub/sudo" "$sandbox/farm/sudo"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/farm"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "missing systemctl must fail the capture (rc=$rc)"; fi
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then fail "missing systemctl must not record"; else ok; fi

    # query timeout is bounded by CROS_SYSTEMCTL_QUERY_TIMEOUT
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    printf '#!/usr/bin/env bash\nsleep 5\nexit 0\n' > "$sandbox/stub/systemctl"
    chmod +x "$sandbox/stub/systemctl"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" CROS_SYSTEMCTL_QUERY_TIMEOUT=1
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "query timeout must fail the capture (rc=$rc)"; fi
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then fail "query timeout must not record"; else ok; fi

    # no timeout binary: fail closed as unknown, never query unbounded
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/farm"
    install_sudo_shim "$sandbox"
    printf '#!/usr/bin/env bash\necho disabled\nexit 1\n' > "$sandbox/farm/systemctl"
    chmod +x "$sandbox/farm/systemctl"
    for tool in bash cat chmod cp date dirname env id ls mkdir mv python3 rm; do
        ln -s "$(command -v "$tool")" "$sandbox/farm/$tool" 2> /dev/null || true
    done
    cp "$sandbox/stub/sudo" "$sandbox/farm/sudo"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/farm"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "missing timeout must fail the capture (rc=$rc)"; fi
    if [ -f "$sandbox/manifest/install-manifest.json" ]; then fail "missing timeout must not record"; else ok; fi
    assert_contains "Cannot determine" "$(cat "$sandbox/out.txt")" "missing timeout is reported as unknown"

    # an existing VALID record short-circuits BEFORE any live query
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT= STUB_IS_ACTIVE_RC=1 STUB_IS_ACTIVE_OUT=
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "0" "$rc" "existing valid record short-circuits (rc=0)"
    assert_eq "False False" "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"][0]; print(s["was_enabled"], s["was_active"])' "$sandbox/manifest/install-manifest.json")" "existing valid record unchanged"
    if [ -s "$sandbox/systemctl.log" ]; then fail "no live query for an existing valid record"; else ok; fi

    # R54-17: manifest_service_record_state must use the shared
    # load_or_exit protocol: plain python exits 3 on an unreadable manifest,
    # manifest_python retries via sudo -n, and the wrapper then normalizes
    # (0/1 pass through, everything else becomes the documented 2). This
    # shim fixture runs even as root (root bypasses DAC, so a chmod-based
    # fixture would have to skip): the python3 stub raises PermissionError
    # for the manifest path unless FAKE_SUDO=1, which the sudo stub sets
    # after dropping -n (test35's shim pattern); all other paths run the
    # real interpreter under the open guard.
    local real_python
    real_python="$(command -v python3)"
    setup_service_reader_shims() {
        install_systemctl_state_stub "$sandbox"
        cat > "$sandbox/stub/python3" << EOF
#!/usr/bin/env bash
if [ "\${FAKE_SUDO:-0}" = "1" ]; then
    exec "$real_python" "\$@"
fi
export FAKE_GUARD_MANIFEST="$sandbox/manifest/install-manifest.json"
exec "$real_python" "$sandbox/stub/python-guard.py" "\$@"
EOF
        cat > "$sandbox/stub/python-guard.py" << 'PYEOF'
import builtins
import json
import os
import stat
import sys

manifest_path = os.environ.get("FAKE_GUARD_MANIFEST", "")
_real_open = builtins.open


def _guarded_open(file, *args, **kwargs):
    if manifest_path and isinstance(file, (str, bytes, os.PathLike)):
        try:
            candidate = os.fsdecode(file)
        except Exception:
            candidate = ""
        if candidate == manifest_path:
            raise PermissionError(13, "Permission denied", candidate)
    return _real_open(file, *args, **kwargs)


builtins.open = _guarded_open
_args = sys.argv[1:]
if _args and _args[0] == "-c":
    sys.argv = ["-c"] + _args[2:]
    exec(compile(_args[1], "<reader>", "exec"), {"__name__": "__main__"})
else:
    import runpy

    sys.argv = _args
    runpy.run_path(_args[0], run_name="__main__")
PYEOF
        cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
while [ "${1:-}" = "-n" ]; do
    shift
done
FAKE_SUDO=1 exec "$@"
EOF
        chmod +x "$sandbox/stub/python3" "$sandbox/stub/sudo"
    }

    # matching record behind the unreadable plain read: sudo retry finds
    # it, so the reader is 0 and capture adds nothing and queries nothing
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    setup_service_reader_shims
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rrc=0
        manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
        echo "$rrc" > "$2/reader.rc"
        arc=0
        manifest_add_service "demo.service" "demo" 2> "$2/add.err" || arc=$?
        echo "$arc" > "$2/add.rc"
    '
    assert_eq "0" "$(cat "$sandbox/reader.rc")" "unreadable matching manifest: reader retries via sudo and finds the record"
    assert_eq "0" "$(cat "$sandbox/add.rc")" "unreadable matching manifest: capture keeps the first record"
    if [ -s "$sandbox/systemctl.log" ]; then fail "no live query for a sudo-readable existing record"; else ok; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "sudo-readable matching manifest unchanged"

    # no matching record behind the unreadable plain read: reader is 1, so
    # capture queries live state and appends exactly one record
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    setup_service_reader_shims
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rrc=0
        manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
        echo "$rrc" > "$2/reader.rc"
        arc=0
        manifest_add_service "demo.service" "demo" 2> "$2/add.err" || arc=$?
        echo "$arc" > "$2/add.rc"
    '
    assert_eq "1" "$(cat "$sandbox/reader.rc")" "unreadable no-match manifest: reader retries via sudo and reports 1"
    assert_eq "0" "$(cat "$sandbox/add.rc")" "unreadable no-match manifest: capture records live state"
    assert_contains "is-enabled demo.service" "$(cat "$sandbox/systemctl.log")" "live is-enabled query runs for a no-match record"
    assert_contains "is-active demo.service" "$(cat "$sandbox/systemctl.log")" "live is-active query runs for a no-match record"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "one service record appended after the sudo retry"
    assert_eq "False False" "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"][0]; print(s["was_enabled"], s["was_active"])' "$sandbox/manifest/install-manifest.json")" "appended record holds the queried state"

    # corrupt manifest: the sudo retry reports it corrupt (rc2), capture
    # refuses without querying, and the file stays byte-identical
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    setup_service_reader_shims
    printf 'not json\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rrc=0
        manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
        echo "$rrc" > "$2/reader.rc"
        arc=0
        manifest_add_service "demo.service" "demo" 2> "$2/add.err" || arc=$?
        echo "$arc" > "$2/add.rc"
    '
    assert_eq "2" "$(cat "$sandbox/reader.rc")" "corrupt manifest: reader is 2 after the sudo retry"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/reader.err")" "corrupt manifest is reported as corrupt, not unreadable"
    assert_eq "1" "$(cat "$sandbox/add.rc")" "corrupt manifest: capture refuses to record"
    if [ -s "$sandbox/systemctl.log" ]; then fail "no live query for a corrupt manifest"; else ok; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "corrupt manifest byte-identical after a refused capture"

    # absent manifest: reader is 1 (no retry needed, nothing to read)
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    setup_service_reader_shims
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rrc=0
        manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
        echo "$rrc" > "$2/reader.rc"
    '
    assert_eq "1" "$(cat "$sandbox/reader.rc")" "absent manifest: reader is 1"

    # sudo unavailable: the plain read is unreadable (rc3 inside
    # manifest_python) and the wrapper must normalize it to the documented
    # 2 - never leak a bare 3 to callers - and capture must refuse
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest"
    setup_service_reader_shims
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
    chmod +x "$sandbox/stub/sudo"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rrc=0
        manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
        echo "$rrc" > "$2/reader.rc"
        arc=0
        manifest_add_service "demo.service" "demo" 2> "$2/add.err" || arc=$?
        echo "$arc" > "$2/add.rc"
    '
    assert_eq "2" "$(cat "$sandbox/reader.rc")" "sudo unavailable: reader reports 2, not 3"
    assert_eq "1" "$(cat "$sandbox/add.rc")" "sudo unavailable: capture refuses to record"
    if [ -s "$sandbox/systemctl.log" ]; then fail "no live query when the manifest cannot be read even via sudo"; else ok; fi

    # Complementary real-DAC variant (root bypasses DAC, so it only runs
    # unprivileged): a real 0600 root-owned manifest read through the real
    # sudo -n retry, with only systemctl stubbed.
    if [ "$(id -u)" -eq 0 ]; then
        skip "real-DAC root-owned manifest service reader cases (root bypasses DAC)"
    else
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_systemctl_state_stub "$sandbox"
        python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": False, "was_active": False}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
        as_root chown root:root "$sandbox/manifest/install-manifest.json"
        as_root chmod 600 "$sandbox/manifest/install-manifest.json"
        as_root cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
        run_sandboxed "$sandbox" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rrc=0
            manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
            echo "$rrc" > "$2/reader.rc"
            arc=0
            manifest_add_service "demo.service" "demo" 2> "$2/add.err" || arc=$?
            echo "$arc" > "$2/add.rc"
        '
        assert_eq "0" "$(cat "$sandbox/reader.rc")" "0600 root-owned matching manifest: reader finds the record via sudo"
        assert_eq "0" "$(cat "$sandbox/add.rc")" "0600 root-owned matching manifest: capture keeps the first record"
        if [ -s "$sandbox/systemctl.log" ]; then fail "no live query for a root-owned matching record"; else ok; fi
        if as_root cmp -s "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"; then ok; else fail "root-owned 0600 matching manifest unchanged"; fi

        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_systemctl_state_stub "$sandbox"
        printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
        as_root chown root:root "$sandbox/manifest/install-manifest.json"
        as_root chmod 600 "$sandbox/manifest/install-manifest.json"
        run_sandboxed "$sandbox" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rrc=0
            manifest_service_record_state "demo.service" "demo" 2> "$2/reader.err" || rrc=$?
            echo "$rrc" > "$2/reader.rc"
            arc=0
            manifest_add_service "demo.service" "demo" 2> "$2/add.err" || arc=$?
            echo "$arc" > "$2/add.rc"
        '
        assert_eq "1" "$(cat "$sandbox/reader.rc")" "0600 root-owned no-match manifest: reader reports 1 via sudo"
        assert_eq "0" "$(cat "$sandbox/add.rc")" "0600 root-owned no-match manifest: capture records live state"
        assert_contains "is-enabled demo.service" "$(cat "$sandbox/systemctl.log")" "live query runs for a root-owned no-match record"
        assert_eq "1" "$(as_root python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "one service record appended to the root-owned manifest"
    fi
}

# ---------------------------------------------------------------------------
# 61b. bash query timeout is validated as a positive integer: 0/negative/
#      fractional/garbage fall back to 10 and can never disable the limit
# ---------------------------------------------------------------------------
test_capture_timeout_validation() {
    local case_name envs expected_arg sandbox
    while IFS='|' read -r case_name envs expected_arg; do
        [ -n "$case_name" ] || continue
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        install_systemctl_state_stub "$sandbox"
        cat > "$sandbox/stub/timeout" << 'EOF'
#!/usr/bin/env bash
printf 'timeout-arg=%s\n' "$1" >> "${STUB_CALL_LOG:-/dev/null}"
shift
exec "$@"
EOF
        chmod +x "$sandbox/stub/timeout"
        export STUB_CALL_LOG="$sandbox/calls.log" STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT=disabled \
            STUB_IS_ACTIVE_RC=3 STUB_IS_ACTIVE_OUT=inactive
        eval "$envs"
        run_sandboxed "$sandbox" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            manifest_add_service "demo.service" "demo"
        ' > "$sandbox/out.txt" 2>&1
        assert_eq "timeout-arg=$expected_arg" "$(sort -u "$sandbox/calls.log")" "$case_name: timeout argument"
        unset CROS_SYSTEMCTL_QUERY_TIMEOUT
    done << 'CASES'
default||10
zero|export CROS_SYSTEMCTL_QUERY_TIMEOUT=0|10
negative|export CROS_SYSTEMCTL_QUERY_TIMEOUT=-1|10
fractional|export CROS_SYSTEMCTL_QUERY_TIMEOUT=1.5|10
garbage|export CROS_SYSTEMCTL_QUERY_TIMEOUT=abc|10
explicit|export CROS_SYSTEMCTL_QUERY_TIMEOUT=5|5
CASES
    unset STUB_CALL_LOG STUB_IS_ENABLED_RC STUB_IS_ENABLED_OUT STUB_IS_ACTIVE_RC STUB_IS_ACTIVE_OUT
}

# ---------------------------------------------------------------------------
# 62. deferred restore is gated: no enable/start after a file failure or a
#     failed daemon-reload; records are kept and the manifest is still
#     written. A retry after repairing the backup succeeds.
# ---------------------------------------------------------------------------
test_service_deferred_gating() {
    local sandbox rc bp_demo tool
    # 1. a file-record failure gates the deferred phase, then a retry works
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    echo "SIBLING-ORIGINAL" > "$sandbox/etc/sibling.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        backup_file_manifest_aware "$2/etc/sibling.conf" "demo"
    '
    bp_demo="$(python3 -c 'import json,sys
for r in json.load(open(sys.argv[1]))["records"]:
    if r["target"].endswith("/demo.conf"):
        print(r["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    cp "$bp_demo" "$sandbox/demo-backup.saved"
    as_root rm "$bp_demo"
    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True})
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "file failure must fail the rollback (rc=$rc)"; fi
    if grep -qE "^(daemon-reload|enable|start) " "$sandbox/systemctl.log" 2> /dev/null; then
        fail "no deferred actions after a file failure"
    else
        ok
    fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service record kept when file restore failed"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "failed file record kept"
    assert_eq "False" "$(python3 -c 'import json,sys; print(any(r.get("target", "").endswith("/sibling.conf") for r in json.load(open(sys.argv[1])).get("records", []) if isinstance(r, dict)))' "$sandbox/manifest/install-manifest.json")" "successful sibling persisted despite the gated deferred phase"

    # retry after repairing the backup: deferred actions run, record dropped
    as_root cp "$sandbox/demo-backup.saved" "$bp_demo"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "retry after repairing the backup succeeds"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service record dropped after a successful retry"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "file restored on retry"
    assert_contains "enable demo.service" "$(cat "$sandbox/systemctl.log")" "enable runs on the successful retry"

    # 2. systemctl missing during the deferred phase: no traceback, the file
    #    success is persisted and the service record is kept
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/farm"
    install_sudo_shim "$sandbox"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True})
json.dump(d, open(mp, "w"), indent=2)
EOF
    for tool in bash cat chmod cp date dirname env id ls mkdir mv python3 rm timeout; do
        ln -s "$(command -v "$tool")" "$sandbox/farm/$tool" 2> /dev/null || true
    done
    cp "$sandbox/stub/sudo" "$sandbox/farm/sudo"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/farm"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "missing systemctl must fail the rollback (rc=$rc)"; fi
    if grep -q "Traceback" "$sandbox/out.txt"; then fail "missing systemctl must not raise a traceback"; else ok; fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "file success persisted despite the deferred failure"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service record kept when systemctl is missing"

    # 3. enable timeout keeps the record but start is still attempted
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
if [ "${1:-}" = "enable" ]; then
    sleep 3
fi
exit 0
EOF
    chmod +x "$sandbox/stub/systemctl"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": []}, open(sys.argv[1], "w"))
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" CROS_SYSTEMCTL_ACTION_TIMEOUT=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "enable timeout must fail the rollback (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "enable timeout keeps the record"
    assert_contains "start demo.service" "$(cat "$sandbox/systemctl.log")" "start still attempted after an enable timeout"

    # 4. daemon-reload failure gates enable/start but file success persists
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    as_root python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d.setdefault("services", []).append({"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True})
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" STUB_DAEMON_RELOAD_RC=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "reload failure must fail the rollback (rc=$rc)"; fi
    if grep -qE "^(enable|start) " "$sandbox/systemctl.log"; then
        fail "no enable/start after a failed daemon-reload"
    else
        ok
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "file success persisted despite the reload failure"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "reload failure keeps the service record"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "file record restored before the reload failure"

    # 5. invalid UTF-8 from systemctl must not raise: the sentinel keeps the
    #    record and start is still attempted
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:-/dev/null}"
if [ "${1:-}" = "enable" ]; then
    printf '\xff\xfe' >&2
    exit 1
fi
exit 0
EOF
    chmod +x "$sandbox/stub/systemctl"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": []}, open(sys.argv[1], "w"))
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "invalid UTF-8 enable failure must fail the rollback (rc=$rc)"; fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "invalid UTF-8 keeps the record"
    assert_contains "start demo.service" "$(cat "$sandbox/systemctl.log")" "start still attempted after a decode-hostile enable"
    if grep -q "Traceback" "$sandbox/out.txt"; then fail "invalid UTF-8 must not raise a traceback"; else ok; fi
}

# ---------------------------------------------------------------------------
# 63. EC enable_battery_service caller: a failed state capture aborts BEFORE
#     daemon-reload/enable; a known state enables normally
# ---------------------------------------------------------------------------
test_ec_battery_capture_gates_enable() {
    local sandbox

    run_ec_battery_case() {
        run_sandboxed_capture "$1" "$1/out.txt" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" STUB_CALL_LOG="$2/calls.log" \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" CROS_EC_ETOOL_BIN="$2/ectool" \
                CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules" \
                CROS_EC_BATTERY_SERVICE="$2/etc/c640-battery-limit.service" \
                CROS_EC_SLEEP_HOOK="$2/sleep/c640-ec-sleep.sh" \
                CROS_EC_BATTERY_DEFAULT="$2/default/c640-battery-limit"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            enable_battery_service 90 || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }

    setup_ec_battery_sandbox() {
        make_sandbox sandbox
        mkdir -p "$sandbox/stub" "$sandbox/etc" "$sandbox/sleep" "$sandbox/default" "$sandbox/manifest"
        install_sudo_shim "$sandbox"
        install_systemctl_state_stub "$sandbox"
        printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
        chmod +x "$sandbox/ec-control"
    }

    # bus-down: capture unknown -> abort before enable
    setup_ec_battery_sandbox
    export STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT="" STUB_IS_ACTIVE_RC=1 STUB_IS_ACTIVE_OUT=""
    run_ec_battery_case "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "bus-down capture must abort battery enable"; fi
    if grep -q "daemon-reload\|enable --now" "$sandbox/systemctl.log" 2> /dev/null; then
        fail "no daemon-reload/enable after a failed capture"
    else
        ok
    fi
    assert_contains "will NOT be enabled" "$(cat "$sandbox/out.txt")" "failed capture is reported"

    # known state: capture ok -> enable runs
    setup_ec_battery_sandbox
    export STUB_IS_ENABLED_RC=0 STUB_IS_ENABLED_OUT=enabled STUB_IS_ACTIVE_RC=0 STUB_IS_ACTIVE_OUT=active
    run_ec_battery_case "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "known state enables the battery service"
    assert_contains "daemon-reload" "$(cat "$sandbox/systemctl.log")" "daemon-reload runs after a successful capture"
    assert_contains "enable --now c640-battery-limit.service" "$(cat "$sandbox/systemctl.log")" "enable runs after a successful capture"
    assert_contains "ec-control battery-eval 90" "$(cat "$sandbox/calls.log")" "injected EC binary is used"
    unset STUB_IS_ENABLED_RC STUB_IS_ENABLED_OUT STUB_IS_ACTIVE_RC STUB_IS_ACTIVE_OUT
}

# ---------------------------------------------------------------------------
# 64. power install_power caller: both captures must succeed before either
#     unit is enabled; a failed capture aborts with rc!=0
# ---------------------------------------------------------------------------
test_power_capture_gates_enable() {
    local sandbox

    run_power_case() {
        run_sandboxed_capture "$1" "$1/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            repo="$1"
            sb="$2"
            set --
            source "$repo/power/install-power.sh"
            install_packages() { return 0; }
            check_dmi_board() { return 0; }
            rc=0
            install_power || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }

    setup_power_sandbox() {
        make_sandbox sandbox
        mkdir -p "$sandbox/stub" "$sandbox/manifest"
        install_systemctl_state_stub "$sandbox"
        # sudo that never mutates real system paths but still logs them
        cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    install | tee | sed | systemctl) exit 0 ;;
    rm | mkdir)
        case "$*" in
            *"/etc/"*) exit 0 ;;
        esac
        exec "$@"
        ;;
    *) exec "$@" ;;
esac
EOF
        chmod +x "$sandbox/stub/sudo"
    }

    # bus-down: both captures fail -> nothing enabled
    setup_power_sandbox
    export STUB_IS_ENABLED_RC=1 STUB_IS_ENABLED_OUT="" STUB_IS_ACTIVE_RC=1 STUB_IS_ACTIVE_OUT=""
    run_power_case "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "bus-down capture must abort power install"; fi
    if grep -q "enable --now" "$sandbox/calls.log" 2> /dev/null; then fail "no systemctl enable after a failed capture"; else ok; fi
    assert_contains "will NOT be enabled" "$(cat "$sandbox/out.txt")" "power capture failure is reported"

    # known state: both captures ok -> enables
    setup_power_sandbox
    export STUB_IS_ENABLED_RC=0 STUB_IS_ENABLED_OUT=enabled STUB_IS_ACTIVE_RC=0 STUB_IS_ACTIVE_OUT=active
    run_power_case "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "known state completes power install"
    assert_contains "enable --now thermald" "$(cat "$sandbox/calls.log")" "thermald enabled after successful captures"
    assert_contains "enable --now tlp" "$(cat "$sandbox/calls.log")" "tlp enabled after successful captures"

    # enable failure: both systemctl enables are attempted, but the
    # failure propagates (rc!=0) and no success section is printed
    setup_power_sandbox
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
case "${1:-}" in
    systemctl)
        if [ "${2:-}" = "enable" ]; then
            exit 1
        fi
        exit 0
        ;;
    install | tee | sed) exit 0 ;;
    rm | mkdir)
        case "$*" in
            *"/etc/"*) exit 0 ;;
        esac
        exec "$@"
        ;;
    *) exec "$@" ;;
esac
EOF
    chmod +x "$sandbox/stub/sudo"
    run_power_case "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "failed systemctl enable must make install_power return nonzero"; fi
    if grep -q "Power optimizations installed successfully" "$sandbox/out.txt"; then fail "failed enable must not print the success section"; else ok; fi
    assert_contains "enable --now thermald" "$(cat "$sandbox/calls.log")" "thermald enable attempted before the failure is reported"
    assert_contains "enable --now tlp" "$(cat "$sandbox/calls.log")" "tlp enable still attempted after a thermald enable failure"
    assert_contains "Failed to enable" "$(cat "$sandbox/out.txt")" "power enable failure is reported"
    unset STUB_IS_ENABLED_RC STUB_IS_ENABLED_OUT STUB_IS_ACTIVE_RC STUB_IS_ACTIVE_OUT
}

# ---------------------------------------------------------------------------
# 81. uninstall_audio tri-state manifest handling: a directory/FIFO manifest
#     is not "absent" (rollback fails, no prune/restart success), a truly
#     absent one is an idempotent no-op, and a permission-hidden one fails
#     for real but only previews in dry-run.
# ---------------------------------------------------------------------------
test_audio_uninstall_tristate() {
    local sandbox rc

    run_audio_uninstall() {
        run_sandboxed_capture "$1" "$1/out.txt" '
            export PATH="$2/stub:$PATH"
            repo="$1"
            sb="$2"
            set --
            source "$repo/audio/install-audio.sh"
            mkdir -p "$sb/ucm/conf.d/avs_ssm4567"
            UCM_DST="$sb/ucm"
            get_real_user() { echo root; }
            get_real_user_uid() { echo 0; }
            rc=0
            uninstall_audio || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }

    # absent manifest: warn, rc0, no rollback/prune/restart
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    run_audio_uninstall "$sandbox"
    assert_eq "0" "$(cat "$sandbox/rc")" "absent manifest is a no-op"
    assert_contains "No install manifest found" "$(cat "$sandbox/out.txt")" "absent manifest warns"
    if grep -q "Rollback complete\|Restarting" "$sandbox/out.txt"; then fail "absent manifest must not roll back or restart"; else ok; fi

    # directory manifest: rollback classifies it, rc!=0, no success
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest/install-manifest.json" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    run_audio_uninstall "$sandbox"
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "directory manifest must fail uninstall_audio"; fi
    if grep -q "Rollback complete" "$sandbox/out.txt"; then fail "directory manifest must not report rollback complete"; else ok; fi
    if [ -d "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "directory manifest preserved"; fi

    # FIFO manifest: bounded failure (never opened)
    make_sandbox sandbox
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    mkfifo "$sandbox/manifest/install-manifest.json"
    rc="$(run_sandboxed_timeout "$sandbox" 10 '
        export PATH="$2/stub:$PATH"
        repo="$1"
        sb="$2"
        set --
        source "$repo/audio/install-audio.sh"
        UCM_DST="$sb/ucm"
        rc=0
        uninstall_audio || rc=$?
        echo "$rc" > "$sb/rc"
    ')"
    if [ "$rc" -ne 124 ]; then ok; else fail "FIFO manifest must not hang uninstall_audio"; fi
    if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "FIFO manifest must fail uninstall_audio"; fi
    if grep -q "Rollback complete" "$sandbox/out.txt"; then fail "FIFO manifest must not report rollback complete"; else ok; fi

    # permission-hidden manifest: real run aborts, dry-run previews only.
    # Root bypasses DAC, so this is only meaningful unprivileged.
    if [ "$(id -u)" -eq 0 ]; then
        skip "permission-hidden manifest uninstall cases (root bypasses DAC)"
    else
        make_sandbox sandbox
        mkdir -p "$sandbox/manifest" "$sandbox/stub"
        printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$sandbox/manifest/install-manifest.json"
        as_root chown root:root "$sandbox/manifest"
        as_root chmod 700 "$sandbox/manifest"
        as_root cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
        install_sudo_shim "$sandbox"
        printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
        chmod +x "$sandbox/stub/sudo"
        run_audio_uninstall "$sandbox"
        if [ "$(cat "$sandbox/rc")" -ne 0 ]; then ok; else fail "hidden manifest must fail uninstall_audio"; fi
        if grep -q "Rollback complete" "$sandbox/out.txt"; then fail "hidden manifest must not report rollback complete"; else ok; fi
        as_root cmp -s "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" && ok || fail "hidden manifest preserved"

        rc="$(DRY_RUN=1 run_audio_uninstall "$sandbox")"
        assert_eq "0" "$(cat "$sandbox/rc")" "dry-run previews a hidden manifest (rc0)"
        as_root cmp -s "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" && ok || fail "dry-run leaves the hidden manifest untouched"
    fi
}

# ---------------------------------------------------------------------------
# 82. deferred gate: a matching-component out-of-scope (or protected-dir)
#     file record that was not restored gates daemon-reload/enable/start
#     and fails the run (records kept); an out-of-scope record of ANOTHER
#     component does not gate, and deferred actions run normally
# ---------------------------------------------------------------------------
test_deferred_gate_scope_skips() {
    local sandbox outside rc

    # matching-component out-of-scope unit-file record + deferred service
    make_sandbox sandbox
    make_sandbox outside
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub" "$outside/share"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "UNIT" > "$outside/share/demo.service"
    python3 - "$sandbox/manifest/install-manifest.json" "$outside/share/demo.service" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": True}],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "matching out-of-scope record must gate deferred actions and fail the rollback (rc=$rc)"; fi
    if grep -qE "^(daemon-reload|enable|start) " "$sandbox/systemctl.log" 2> /dev/null; then
        fail "no daemon-reload/enable/start when the matching unit-file record was skipped out-of-scope"
    else
        ok
    fi
    assert_contains "skipped out-of-scope" "$(cat "$sandbox/out.txt")" "scope-skip gating of deferred actions is reported"
    assert_contains "not applying deferred service actions" "$(cat "$sandbox/out.txt")" "deferred actions are explicitly not applied after a scope skip"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "out-of-scope file record kept when deferred actions are gated"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service record kept when deferred actions are gated by a scope skip"
    assert_eq "UNIT" "$(cat "$outside/share/demo.service")" "out-of-scope unit file left untouched"

    # control: out-of-scope record of ANOTHER component + deferred service
    make_sandbox sandbox
    make_sandbox outside
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub" "$outside/share"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "UNIT" > "$outside/share/demo.service"
    python3 - "$sandbox/manifest/install-manifest.json" "$outside/share/demo.service" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "other", "was_existing": True}],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "another component's out-of-scope record does not gate deferred actions"
    assert_contains "daemon-reload" "$(cat "$sandbox/systemctl.log")" "daemon-reload runs when only another component was skipped"
    assert_contains "enable demo.service" "$(cat "$sandbox/systemctl.log")" "enable runs when only another component was skipped"
    assert_contains "start demo.service" "$(cat "$sandbox/systemctl.log")" "start runs when only another component was skipped"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service record dropped after ungated deferred actions"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "other-component out-of-scope record kept"

    # protected-dir variant: matching record for a protected directory
    make_sandbox sandbox
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": "/etc", "component": "demo", "was_existing": True}],
           "services": [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "protected-dir matching record must gate deferred actions and fail the rollback (rc=$rc)"; fi
    if grep -qE "^(daemon-reload|enable|start) " "$sandbox/systemctl.log" 2> /dev/null; then
        fail "no daemon-reload/enable/start when the matching record is a protected directory"
    else
        ok
    fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$sandbox/manifest/install-manifest.json")" "protected-dir record kept when deferred actions are gated"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$sandbox/manifest/install-manifest.json")" "service record kept when a protected-dir record gates deferred actions"
}

# ---------------------------------------------------------------------------
# 83. duplicate matching file records: readers scan ALL matches - any
#     malformed (incl. contradictory) match or more than one valid match
#     is rc2 for both readers and the aware path fails closed (real) with
#     manifest/target untouched; a single valid record is unchanged. A
#     recorded backup outside BACKUP_BASE_DIR is untrusted (rc2) too:
#     aware fails closed for real and only previews in dry-run.
# ---------------------------------------------------------------------------
test_duplicate_file_records_readers() {
    local sandbox manifest target variant rc

    for variant in valid_contra contra_valid valid_valid; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        mkdir -p "$sandbox/backups/ts$sandbox/etc"
        echo "ORIGINAL" > "$sandbox/backups/ts$sandbox/etc/demo.conf"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
tgt = f"{sb}/etc/demo.conf"
bp = f"{sb}/backups/ts{sb}/etc/demo.conf"
valid = {"target": tgt, "component": "demo", "was_existing": True, "backup_path": bp}
contra = {"target": tgt, "component": "demo", "was_existing": False, "backup_path": bp}
if variant == "valid_contra":
    records = [valid, contra]
elif variant == "contra_valid":
    records = [contra, valid]
else:
    records = [valid, dict(valid)]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            r=0; manifest_has_target "$2/etc/demo.conf" 2> /dev/null || r=$?
            echo "$r" > "$2/has.rc"
        ')"
        assert_eq "2" "$(cat "$sandbox/has.rc")" "duplicate $variant: manifest_has_target is rc2"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            r=0; manifest_recorded_backup "$2/etc/demo.conf" > /dev/null 2>&1 || r=$?
            echo "$r" > "$2/recorded.rc"
        ')"
        assert_eq "2" "$(cat "$sandbox/recorded.rc")" "duplicate $variant: manifest_recorded_backup is rc2"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/demo.conf" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "duplicate $variant: aware must fail closed (rc=$rc)"; fi
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "duplicate $variant: aware leaves the manifest untouched"
        assert_eq "CUSTOM" "$(cat "$target")" "duplicate $variant: aware leaves the target untouched"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "duplicate $variant: manifest_validate is rc2"
    done

    # single valid record: readers and aware keep the original backup
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    mkdir -p "$sandbox/backups/ts$sandbox/etc"
    echo "ORIGINAL" > "$sandbox/backups/ts$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
json.dump({"version": "2.0",
           "records": [{"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
                        "backup_path": f"{sb}/backups/ts{sb}/etc/demo.conf"}],
           "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/etc/demo.conf" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_recorded_backup "$2/etc/demo.conf" > "$2/recorded.out" || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "0" "$(cat "$sandbox/has.rc")" "single valid record: manifest_has_target is rc0"
    assert_eq "0" "$(cat "$sandbox/recorded.rc")" "single valid record inside the backup dir: manifest_recorded_backup is rc0"
    assert_eq "$sandbox/backups/ts$sandbox/etc/demo.conf" "$(cat "$sandbox/recorded.out")" "single valid record: recorded backup path is printed"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    assert_eq "0" "$rc" "single valid record: aware keeps the original backup"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "single valid record: aware leaves the manifest untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "single valid record: manifest_validate is rc0"

    # recorded backup outside BACKUP_BASE_DIR (but existing): untrusted
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-OUTSIDE" > "$sandbox/outside-backup.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
json.dump({"version": "2.0",
           "records": [{"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
                        "backup_path": f"{sb}/outside-backup.conf"}],
           "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_recorded_backup "$2/etc/demo.conf" > /dev/null 2>&1 || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "2" "$(cat "$sandbox/recorded.rc")" "recorded backup outside the backup dir is untrusted (rc2)"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "aware must fail closed for an outside recorded backup (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "outside recorded backup: aware leaves the manifest untouched"
    assert_eq "CUSTOM" "$(cat "$target")" "outside recorded backup: aware does not overwrite the target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    ')"
    assert_eq "0" "$rc" "outside recorded backup: dry-run aware previews (rc0)"
    assert_contains "cannot be trusted" "$(cat "$sandbox/out.txt")" "outside recorded backup: dry-run warns it would abort"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "outside recorded backup: dry-run leaves the manifest untouched"
}

# ---------------------------------------------------------------------------
# 84. reader rc protocol: python rc3 (unreadable) is mapped to the
#     documented 2 by manifest_recorded_backup/manifest_group_recorded
#     (rc1 stays 1); dry-run rollback also validates entries, so a
#     structurally valid manifest with a malformed record warns in the
#     preview (rc0, no mutation)
# ---------------------------------------------------------------------------
test_reader_rc_protocol_and_dryrun_entries() {
    local sandbox manifest target rc

    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        manifest_python() { return 3; }
        r=0; manifest_recorded_backup "$2/etc/demo.conf" || r=$?
        echo "$r" > "$2/recorded3.rc"
        r=0; manifest_group_recorded "plugdev" "testuser" "demo" || r=$?
        echo "$r" > "$2/group3.rc"
        manifest_python() { return 1; }
        r=0; manifest_recorded_backup "$2/etc/demo.conf" || r=$?
        echo "$r" > "$2/recorded1.rc"
        r=0; manifest_group_recorded "plugdev" "testuser" "demo" || r=$?
        echo "$r" > "$2/group1.rc"
    '
    assert_eq "2" "$(cat "$sandbox/recorded3.rc")" "manifest_recorded_backup maps python rc3 to documented 2"
    assert_eq "2" "$(cat "$sandbox/group3.rc")" "manifest_group_recorded maps python rc3 to documented 2"
    assert_eq "1" "$(cat "$sandbox/recorded1.rc")" "manifest_recorded_backup keeps rc1 for absent/no path"
    assert_eq "1" "$(cat "$sandbox/group1.rc")" "manifest_group_recorded keeps rc1 for no record"

    # dry-run rollback: structurally valid manifest, one malformed record
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
json.dump({"version": "2.0",
           "records": [{"target": sys.argv[2], "component": "demo", "was_existing": None}],
           "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run rollback preview succeeds despite a malformed record"
    assert_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "dry-run rollback warns on a malformed record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "dry-run rollback with a malformed record leaves the manifest untouched"
    assert_eq "CUSTOM" "$(cat "$target")" "dry-run rollback with a malformed record does not touch the target"
}

# ---------------------------------------------------------------------------
# 85. manifest_add_group probes the recorded state before any live query:
#     with a valid existing record it returns 0 without querying (an id
#     failure cannot break it, the record is preserved); EC reinstall
#     with a valid record likewise skips the query, still re-asserts
#     membership via usermod and succeeds
# ---------------------------------------------------------------------------
test_group_existing_record_skips_query() {
    local sandbox manifest rc

    # manifest_add_group with a valid record + failing/logging id stub
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "demo", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cat > "$sandbox/stub/id" << 'EOF'
#!/usr/bin/env bash
printf 'id %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/id"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "add_group with a valid existing record succeeds despite an id failure"
    if [ -s "$sandbox/calls.log" ]; then
        fail "add_group with a valid existing record must not query live membership"
    else
        ok
    fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_group with a valid existing record leaves the manifest untouched"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["groups"][0]["was_member"])' "$manifest")" "add_group with a valid existing record preserves was_member"

    # EC reinstall with a valid record + id -nG failure
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_ec_stubs "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "plugdev", "user": "testuser", "component": "ec", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cat > "$sandbox/stub/id" << 'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -u) exit 0 ;;
    -nG)
        printf 'id %s\n' "$*" >> "${STUB_QUERY_LOG:-/dev/null}"
        exit 1
        ;;
esac
exit 0
EOF
    chmod +x "$sandbox/stub/id"
    run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" STUB_QUERY_LOG="$2/query.log" SUDO_USER=testuser \
            STUB_USER_GROUPS="users" STUB_MANIFEST="$2/manifest/install-manifest.json" \
            CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
            CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
            CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
            CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
        repo="$1"
        sb="$2"
        set --
        source "$repo/ec/install-ec.sh"
        r=0
        install_ec_tools || r=$?
        echo "$r" > "$sb/rc"
    ' > /dev/null 2>&1
    assert_eq "0" "$(cat "$sandbox/rc")" "EC reinstall with a valid group record succeeds despite an id -nG failure"
    assert_contains "usermod -aG plugdev testuser" "$(cat "$sandbox/calls.log")" "EC reinstall still runs usermod to re-assert membership"
    if [ -s "$sandbox/query.log" ]; then
        fail "EC reinstall with a valid group record must not query live membership"
    else
        ok
    fi
    assert_eq "1 False" "$(python3 -c 'import json,sys; g=json.load(open(sys.argv[1]))["groups"]; print(len(g), g[0].get("was_member"))' "$manifest")" "EC reinstall preserves the original group record"
    assert_contains "installed successfully" "$(cat "$sandbox/out.txt")" "EC reinstall prints the success section"
    assert_contains "Configured udev access" "$(cat "$sandbox/out.txt")" "EC reinstall on the success path announces configured udev access"
}

# ---------------------------------------------------------------------------
# 86. duplicate file records (individually valid, same target): rollback
#     refuses every copy in both orders - contradictory was_existing,
#     two different backups, identical copies - leaving the target
#     untouched and both records kept with a persisted duplicate
#     quarantine marker while a valid sibling still rolls back;
#     cross-component duplicates are caught whichever component rolls
#     back first (the file key is the target alone)
# ---------------------------------------------------------------------------
test_duplicate_file_rollback() {
    local sandbox manifest target variant rc first_comp second_comp counts

    for variant in true_then_false false_then_true two_backups_ab two_backups_ba identical; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsB$sandbox/etc" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
        echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/etc/demo.conf"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
tgt = f"{sb}/etc/demo.conf"
bp_a = f"{sb}/backups/tsA{sb}/etc/demo.conf"
bp_b = f"{sb}/backups/tsB{sb}/etc/demo.conf"
valid_a = {"target": tgt, "component": "demo", "was_existing": True, "backup_path": bp_a}
valid_b = {"target": tgt, "component": "demo", "was_existing": True, "backup_path": bp_b}
created = {"target": tgt, "component": "demo", "was_existing": False, "backup_path": ""}
if variant == "true_then_false":
    records = [valid_a, created]
elif variant == "false_then_true":
    records = [created, valid_a]
elif variant == "two_backups_ab":
    records = [valid_a, valid_b]
elif variant == "two_backups_ba":
    records = [valid_b, valid_a]
else:
    records = [valid_a, dict(valid_a)]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "duplicate file $variant: rollback must fail (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "duplicate file $variant: target untouched"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]))' "$manifest" "$target")"
        assert_eq "2 2 2" "$counts" "duplicate file $variant: both records kept and quarantined as duplicates"
        assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "duplicate file $variant: duplicate is reported"
        assert_contains "record quarantined for manual review" "$(cat "$sandbox/out.txt")" "duplicate file $variant: quarantine is reported"
    done

    # sibling isolation: the duplicate target is refused, the valid
    # sibling record still restores and is consumed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "duplicate file sibling: rollback must fail overall (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$target")" "duplicate file sibling: duplicate target untouched"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "duplicate file sibling: valid sibling restored"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(sum(1 for x in r if x.get("target") == sys.argv[2]), sum(1 for x in r if x.get("target") == sys.argv[3]), sum(1 for x in r if "_rollback_quarantine" in x))' "$manifest" "$target" "$sandbox/etc/other.conf")"
    assert_eq "2 0 2" "$counts" "duplicate file sibling: duplicates kept quarantined, sibling consumed"
    assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "duplicate file sibling: duplicate is reported"

    # cross-component: same target under demo and other. Whichever
    # component rolls back first (and then the second) must refuse.
    for variant in cross_demo_true cross_other_true; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
        case "$variant" in
            cross_demo_true)
                first_comp="demo"
                second_comp="other"
                ;;
            *)
                first_comp="other"
                second_comp="demo"
                ;;
        esac
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
tgt = f"{sb}/etc/demo.conf"
bp_a = f"{sb}/backups/tsA{sb}/etc/demo.conf"
if variant == "cross_demo_true":
    records = [
        {"target": tgt, "component": "demo", "was_existing": True, "backup_path": bp_a},
        {"target": tgt, "component": "other", "was_existing": False, "backup_path": ""},
    ]
else:
    records = [
        {"target": tgt, "component": "other", "was_existing": True, "backup_path": bp_a},
        {"target": tgt, "component": "demo", "was_existing": False, "backup_path": ""},
    ]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "$3"
        ' "$first_comp")"
        if [ "$rc" -ne 0 ]; then ok; else fail "cross-component $variant: first rollback ($first_comp) must fail (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "cross-component $variant: target untouched by $first_comp rollback"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x))' "$manifest")"
        assert_eq "2 1" "$counts" "cross-component $variant: both records kept after $first_comp rollback, selected copy quarantined"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "$3"
        ' "$second_comp")"
        if [ "$rc" -ne 0 ]; then ok; else fail "cross-component $variant: second rollback ($second_comp) must fail (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "cross-component $variant: target untouched by $second_comp rollback"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"))' "$manifest")"
        assert_eq "2 2" "$counts" "cross-component $variant: both records kept quarantined after $second_comp rollback"
    done
}

# ---------------------------------------------------------------------------
# 87. duplicate service/group records: rollback calls no systemctl for
#     the duplicated unit (in either state order) while a valid sibling
#     service is still torn down and consumed; remove_group_membership
#     makes no gpasswd call for duplicated group records in either
#     order, and manifest_remove_group_record refuses to delete them
# ---------------------------------------------------------------------------
test_duplicate_service_group_rollback() {
    local sandbox manifest rc variant counts

    for variant in off_on on_off; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        install_systemctl_state_stub "$sandbox"
        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
off = {"name": "dup.service", "component": "demo", "was_enabled": False, "was_active": False}
on = {"name": "dup.service", "component": "demo", "was_enabled": True, "was_active": True}
sibling = {"name": "sibling.service", "component": "demo", "was_enabled": False, "was_active": False}
services = [off, on, sibling] if variant == "off_on" else [on, off, sibling]
json.dump({"version": "2.0", "records": [], "services": services, "groups": []}, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "duplicate service $variant: rollback must fail (rc=$rc)"; fi
        assert_contains "duplicate service record" "$(cat "$sandbox/out.txt")" "duplicate service $variant: duplicate is reported"
        if grep -q "dup.service" "$sandbox/systemctl.log"; then
            fail "duplicate service $variant: no systemctl call for the duplicated unit"
        else
            ok
        fi
        assert_eq "$(printf 'disable sibling.service\nstop sibling.service' | sort)" \
            "$(sort "$sandbox/systemctl.log")" "duplicate service $variant: systemctl log holds only the valid sibling teardown"
        counts="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"]; print(sum(1 for x in s if x.get("name") == "dup.service"), sum(1 for x in s if x.get("name") == "sibling.service"))' "$manifest")"
        assert_eq "2 0" "$counts" "duplicate service $variant: duplicates kept, sibling consumed"
    done

    for variant in member_first nonmember_first; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        install_gpasswd_stub "$sandbox" 0
        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
member = {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": True}
nonmember = {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}
groups = [member, nonmember] if variant == "member_first" else [nonmember, member]
json.dump({"version": "2.0", "records": [], "services": [], "groups": groups}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_GPASSWD_LOG="$2/gpasswd.log"
            source "$1/lib/backup.sh"
            remove_group_membership "cros-testgrp" "testuser" "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "duplicate group $variant: remove must fail (rc=$rc)"; fi
        assert_eq "" "$(cat "$sandbox/gpasswd.log" 2> /dev/null || true)" "duplicate group $variant: gpasswd log stays empty"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "duplicate group $variant: both records kept byte-identical"
        assert_contains "duplicate group record" "$(cat "$sandbox/out.txt")" "duplicate group $variant: duplicate is reported"
    done

    # direct manifest_remove_group_record: refuse instead of deleting all
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False},
                      {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": True}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_remove_group_record "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "1" "$rc" "duplicate group record removal refuses (rc=1)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "duplicate group record removal leaves the manifest untouched"
    assert_contains "duplicate group records" "$(cat "$sandbox/out.txt")" "duplicate group record removal reports the duplicate"
}

# ---------------------------------------------------------------------------
# 88. duplicate writers/readers consistency: manifest_add_entry,
#     manifest_add_service and manifest_add_group refuse duplicate valid
#     records (rc1, manifest byte-identical, no live systemctl/id query);
#     manifest_service_record_state and manifest_group_recorded report
#     duplicates as rc2 while a single valid record stays rc0
# ---------------------------------------------------------------------------
test_duplicate_writers_and_readers() {
    local sandbox manifest rc target

    # readers: duplicates are rc2, singles are rc0 (service and group)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "dup.service", "component": "demo", "was_enabled": False, "was_active": False},
                        {"name": "dup.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False},
                      {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": True}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_service_record_state "dup.service" "demo" || r=$?
        echo "$r" > "$2/service.rc"
        r=0; manifest_group_recorded "cros-testgrp" "testuser" "demo" || r=$?
        echo "$r" > "$2/group.rc"
    '
    assert_eq "2" "$(cat "$sandbox/service.rc")" "duplicate valid services: manifest_service_record_state is rc2"
    assert_eq "2" "$(cat "$sandbox/group.rc")" "duplicate valid groups: manifest_group_recorded is rc2"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "dup.service", "component": "demo", "was_enabled": False, "was_active": False}],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_service_record_state "dup.service" "demo" || r=$?
        echo "$r" > "$2/service.rc"
        r=0; manifest_group_recorded "cros-testgrp" "testuser" "demo" || r=$?
        echo "$r" > "$2/group.rc"
    '
    assert_eq "0" "$(cat "$sandbox/service.rc")" "single valid service: manifest_service_record_state is rc0"
    assert_eq "0" "$(cat "$sandbox/group.rc")" "single valid group: manifest_group_recorded is rc0"

    # manifest_add_entry over two valid duplicates: rc1, byte-identical
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsB$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsB{sb}/etc/demo.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$2/backups/tsA$2/etc/demo.conf"
    ')"
    assert_eq "1" "$rc" "add_entry over duplicate valid records refuses (rc=1)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_entry duplicate refusal preserves the manifest"
    assert_contains "duplicate valid records" "$(cat "$sandbox/out.txt")" "add_entry duplicate refusal is reported"

    # manifest_add_service over duplicate valid records: rc1, no live query
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [],
           "services": [{"name": "dup.service", "component": "demo", "was_enabled": False, "was_active": False},
                        {"name": "dup.service", "component": "demo", "was_enabled": True, "was_active": True}],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        manifest_add_service "dup.service" "demo"
    ')"
    assert_eq "1" "$rc" "add_service over duplicate valid records refuses (rc=1)"
    assert_eq "" "$(cat "$sandbox/systemctl.log" 2> /dev/null || true)" "add_service duplicate refusal makes no live systemctl query"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_service duplicate refusal preserves the manifest"

    # manifest_add_group over duplicate valid records: rc1, no live query
    # (no was_member override, so a live id query would happen if the
    # recorded-state probe did not refuse first)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    cat > "$sandbox/stub/id" << 'EOF'
#!/usr/bin/env bash
printf 'id %s\n' "$*" >> "${STUB_CALL_LOG:-/dev/null}"
exit 1
EOF
    chmod +x "$sandbox/stub/id"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False},
                      {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": True}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log"
        source "$1/lib/backup.sh"
        manifest_add_group "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "1" "$rc" "add_group over duplicate valid records refuses (rc=1)"
    assert_eq "" "$(cat "$sandbox/calls.log" 2> /dev/null || true)" "add_group duplicate refusal makes no live id query"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_group duplicate refusal preserves the manifest"
}

# ---------------------------------------------------------------------------
# 89. duplicate whole-manifest policy: manifest_validate rejects
#     duplicate file/service/group keys (rc2) without over-rejecting
#     same-name/different-component services or groups; the EC
#     uninstall preflight aborts on a duplicate-valid manifest before
#     any side effect (dry-run only warns); dry-run rollback warns and
#     mutates nothing; a single record carrying extra fields (the #61
#     owners shape) is valid and rolls back normally
# ---------------------------------------------------------------------------
test_duplicate_validate_preflight_and_controls() {
    local sandbox manifest target variant needle rc

    for variant in file service group; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsB$sandbox/etc" "$sandbox/manifest"
        echo "CUSTOM" > "$sandbox/etc/demo.conf"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
        echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/etc/demo.conf"
        case "$variant" in
            file) needle="duplicate record for target" ;;
            service) needle="duplicate service record" ;;
            *) needle="duplicate group record" ;;
        esac
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
tgt = f"{sb}/etc/demo.conf"
d = {"version": "2.0", "records": [], "services": [], "groups": []}
if variant == "file":
    d["records"] = [
        {"target": tgt, "component": "demo", "was_existing": True,
         "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
        {"target": tgt, "component": "demo", "was_existing": True,
         "backup_path": f"{sb}/backups/tsB{sb}/etc/demo.conf"},
    ]
elif variant == "service":
    d["services"] = [
        {"name": "dup.service", "component": "demo", "was_enabled": False, "was_active": False},
        {"name": "dup.service", "component": "demo", "was_enabled": True, "was_active": True},
    ]
else:
    d["groups"] = [
        {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False},
        {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": True},
    ]
json.dump(d, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "manifest_validate rejects duplicate $variant records (rc=2)"
        assert_contains "$needle" "$(cat "$sandbox/out.txt")" "manifest_validate names the duplicate $variant key"
    done

    # over-broad guard: keys are scoped as documented - the same service
    # name under two components and the same (group, user) under two
    # components are NOT duplicates, but the same target under two
    # components IS (file key is the target alone)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
d = {"version": "2.0", "records": [],
     "services": [{"name": "shared.service", "component": "demo", "was_enabled": False, "was_active": False},
                  {"name": "shared.service", "component": "other", "was_enabled": True, "was_active": True}],
     "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False},
                {"group": "cros-testgrp", "user": "testuser", "component": "other", "was_member": True}]}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "same service/group key under two components validates (rc=0)"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
d = {"version": "2.0",
     "records": [{"target": tgt, "component": "demo", "was_existing": True,
                  "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
                 {"target": tgt, "component": "other", "was_existing": False, "backup_path": ""}],
     "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "same target under two components is a duplicate (rc=2)"

    # #61 control: one record with extra fields (owners list) counts
    # once - validates rc0 and rolls back normally
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
            "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf", "owners": ["a", "b"]}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "single record with owners extra field validates (rc=0)"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "single record with owners extra field rolls back (rc=0)"
    assert_eq "ORIGINAL-A" "$(cat "$target")" "owners control restores the original"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "owners control record is consumed"

    # dry-run rollback on a duplicate-valid manifest: rc0, warns,
    # mutates neither target nor manifest
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run rollback preview succeeds on a duplicate manifest (rc=0)"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "dry-run rollback warns about the duplicate"
    assert_contains "Dry-run rollback" "$(cat "$sandbox/out.txt")" "dry-run rollback warns it is a preview of a failing real run"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "dry-run rollback leaves the duplicate manifest untouched"
    assert_eq "CUSTOM" "$(cat "$target")" "dry-run rollback leaves the duplicate target untouched"

    # EC preflight: a duplicate-valid manifest aborts before any
    # hardware/service side effect; dry-run warns and previews
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsB$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/etc/demo.conf"
    install_ec_stubs "$sandbox"
    printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
    chmod +x "$sandbox/ec-control"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsB{sb}/etc/demo.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_ec_uninstall_dup() {
        run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
                CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            uninstall_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }
    : > "$sandbox/calls.log"
    run_ec_uninstall_dup > /dev/null
    assert_eq "1" "$(cat "$sandbox/rc")" "duplicate-valid manifest aborts EC uninstall"
    assert_eq "" "$(cat "$sandbox/calls.log")" "no side-effect command runs before the duplicate-manifest preflight"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "duplicate manifest is reported by the EC preflight"
    assert_contains "not trustworthy" "$(cat "$sandbox/out.txt")" "duplicate manifest is reported as untrusted"
    DRY_RUN=1 run_ec_uninstall_dup > /dev/null
    assert_eq "0" "$(cat "$sandbox/rc")" "dry-run EC uninstall previews on a duplicate manifest (rc=0)"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "dry-run EC uninstall reports the duplicate"
    assert_contains "Preview only" "$(cat "$sandbox/out.txt")" "dry-run EC uninstall warns instead of aborting"
}

# ---------------------------------------------------------------------------
# 90. tolerant duplicate counting regressions: a malformed partner
#     (non-boolean was_existing, or contradictory false+backup_path)
#     still makes the valid copy's target a duplicate - the valid copy
#     is refused, both are kept, and a valid sibling still rolls back;
#     non-dict and empty-target entries fail per-entry without a
#     traceback or a false duplicate report; a duplicate file failure
#     gates deferred service actions; manifest_add_entry refuses a
#     malformed+valid pair for one target
# ---------------------------------------------------------------------------
test_duplicate_tolerant_counting() {
    local sandbox manifest target variant rc counts

    for variant in int_first int_second contra_second; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
        echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
tgt = f"{sb}/etc/demo.conf"
bp_a = f"{sb}/backups/tsA{sb}/etc/demo.conf"
valid = {"target": tgt, "component": "demo", "was_existing": True, "backup_path": bp_a}
malformed_int = {"target": tgt, "component": "demo", "was_existing": 1, "backup_path": bp_a}
contra = {"target": tgt, "component": "demo", "was_existing": False, "backup_path": bp_a}
sibling = {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
           "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"}
if variant == "int_first":
    records = [malformed_int, valid, sibling]
elif variant == "int_second":
    records = [valid, malformed_int, sibling]
else:
    records = [valid, contra, sibling]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "malformed+valid $variant: rollback must fail (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target")" "malformed+valid $variant: target untouched"
        assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "malformed+valid $variant: valid sibling restored"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[3]))' "$manifest" "$target" "$sandbox/etc/other.conf")"
        assert_eq "2 0" "$counts" "malformed+valid $variant: both same-target records kept, sibling consumed"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(sum(1 for x in r if "_rollback_quarantine" in x))' "$manifest")"
        assert_eq "1" "$counts" "malformed+valid $variant: only the valid copy is quarantined, malformed partner unmarked"
        assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "malformed+valid $variant: valid copy is duplicate-refused"
    done

    # non-dict record entry: per-entry failure, no traceback, sibling processed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = ["junk",
           {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
            "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "non-dict record: rollback must fail (rc=$rc)"; fi
    assert_no_match_in_files 'Traceback|SyntaxError' "non-dict record: no traceback in rollback output" "$sandbox/out.txt"
    assert_contains "malformed record (not an object)" "$(cat "$sandbox/out.txt")" "non-dict record: malformed entry is reported"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "non-dict record: valid sibling restored"
    assert_eq "junk" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(r[0] if len(r) == 1 else "count=%d" % len(r))' "$manifest")" "non-dict record: junk entry kept as the only remaining record"

    # two empty-string targets: malformed per-entry failures, never a
    # false duplicate report, sibling still processed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": "", "component": "demo", "was_existing": True, "backup_path": ""},
    {"target": "", "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "empty targets: rollback must fail (rc=$rc)"; fi
    assert_contains "target is not a non-empty string" "$(cat "$sandbox/out.txt")" "empty targets: per-entry malformed failure is reported"
    assert_no_match_in_files 'duplicate record' "empty targets: no false duplicate report for empty targets" "$sandbox/out.txt"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "empty targets: valid sibling restored"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(sum(1 for x in r if isinstance(x, dict) and x.get("target") == ""), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]))' "$manifest" "$sandbox/etc/other.conf")"
    assert_eq "2 0" "$counts" "empty targets: both empty-target records kept, sibling consumed"

    # duplicate file failure gates a valid deferred service action in
    # the same component: no daemon-reload/enable/start, record kept
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": False, "backup_path": ""},
]
services = [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}]
json.dump({"version": "2.0", "records": records, "services": services, "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "duplicate file + deferred service: rollback must fail (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$target")" "duplicate file + deferred service: target untouched"
    assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "duplicate file + deferred service: duplicate is reported"
    assert_contains "not applying deferred service actions" "$(cat "$sandbox/out.txt")" "duplicate file + deferred service: deferred actions are gated"
    assert_eq "" "$(cat "$sandbox/systemctl.log" 2> /dev/null || true)" "duplicate file + deferred service: no daemon-reload/enable/start (or any systemctl) call"
    assert_eq "demo.service" "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"]; print(s[0]["name"] if len(s) == 1 else "count=%d" % len(s))' "$manifest")" "duplicate file + deferred service: service record kept"
    assert_eq "2" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "duplicate file + deferred service: both file records kept"

    # manifest_add_entry over a malformed+valid pair for one target:
    # refused (rc1) with the manifest byte-identical
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsB$sandbox/etc" "$sandbox/manifest"
    install_sudo_shim "$sandbox"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": 1,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsB{sb}/etc/demo.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$2/backups/tsA$2/etc/demo.conf"
    ')"
    assert_eq "1" "$rc" "add_entry over a malformed+valid pair refuses (rc=1)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_entry malformed+valid refusal preserves the manifest byte-identical"
    assert_contains "is malformed; refusing to overwrite" "$(cat "$sandbox/out.txt")" "add_entry malformed+valid refusal reports the malformed match"
}

# ---------------------------------------------------------------------------
# 91. alias duplicate targets: records whose target spellings differ only
#     by /./, //, /../, a trailing slash (dir), or a symlinked parent dir
#     name the SAME file, so they are duplicates by canonical key - in
#     both orders rollback refuses every copy (target intact, both
#     records kept quarantined when no sibling is consumed), manifest_validate and
#     both file readers are rc2 for either spelling, a valid sibling
#     still restores, and the EC uninstall preflight aborts before any
#     side effect
# ---------------------------------------------------------------------------
test_alias_duplicate_targets() {
    local sandbox manifest target alias_target variant order rc counts

    for variant in dot dblslash dotdot symparent; do
        for order in canonical_first alias_first; do
            make_sandbox sandbox
            manifest="$sandbox/manifest/install-manifest.json"
            target="$sandbox/etc/demo.conf"
            mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
            echo "CUSTOM" > "$target"
            echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
            case "$variant" in
                dot)
                    alias_target="$sandbox/etc/./demo.conf"
                    ;;
                dblslash)
                    alias_target="$sandbox//etc/demo.conf"
                    ;;
                dotdot)
                    alias_target="$sandbox/etc/../etc/demo.conf"
                    ;;
                *)
                    ln -s "$sandbox/etc" "$sandbox/linkdir"
                    alias_target="$sandbox/linkdir/demo.conf"
                    ;;
            esac
            python3 - "$manifest" "$sandbox" "$alias_target" "$order" << 'EOF'
import json, sys
mp, sb, alias, order = sys.argv[1:5]
canonical = {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
             "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"}
alias_rec = {"target": alias, "component": "demo", "was_existing": False, "backup_path": ""}
records = [canonical, alias_rec] if order == "canonical_first" else [alias_rec, canonical]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
            cp "$manifest" "$sandbox/manifest.before"
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                r=0; manifest_validate 2> "$2/validate.err" || r=$?
                echo "$r" > "$2/validate.rc"
                r=0; manifest_has_target "$3" 2> /dev/null || r=$?
                echo "$r" > "$2/has-canonical.rc"
                r=0; manifest_has_target "$4" 2> /dev/null || r=$?
                echo "$r" > "$2/has-alias.rc"
                r=0; manifest_recorded_backup "$3" > /dev/null 2>&1 || r=$?
                echo "$r" > "$2/recorded-canonical.rc"
                r=0; manifest_recorded_backup "$4" > /dev/null 2>&1 || r=$?
                echo "$r" > "$2/recorded-alias.rc"
            ' "$target" "$alias_target"
            assert_eq "2" "$(cat "$sandbox/validate.rc")" "alias $variant $order: manifest_validate is rc2"
            assert_contains "duplicate record for target" "$(cat "$sandbox/validate.err")" "alias $variant $order: validate names the duplicate"
            assert_eq "2" "$(cat "$sandbox/has-canonical.rc")" "alias $variant $order: has_target canonical spelling is rc2"
            assert_eq "2" "$(cat "$sandbox/has-alias.rc")" "alias $variant $order: has_target alias spelling is rc2"
            assert_eq "2" "$(cat "$sandbox/recorded-canonical.rc")" "alias $variant $order: recorded_backup canonical spelling is rc2"
            assert_eq "2" "$(cat "$sandbox/recorded-alias.rc")" "alias $variant $order: recorded_backup alias spelling is rc2"
            rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
                source "$1/lib/backup.sh"
                rollback_component "demo"
            ')"
            if [ "$rc" -ne 0 ]; then ok; else fail "alias $variant $order: rollback must fail (rc=$rc)"; fi
            assert_eq "CUSTOM" "$(cat "$target")" "alias $variant $order: target untouched"
            counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"))' "$manifest")"
            assert_eq "2 2" "$counts" "alias $variant $order: both records kept quarantined as duplicates"
            assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "alias $variant $order: duplicate is reported"
        done
    done

    # trailing-slash dir pair: "<dir>" (restore) vs "<dir>/" (created)
    for order in canonical_first alias_first; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/appdir"
        alias_target="$sandbox/etc/appdir/"
        mkdir -p "$target" "$sandbox/backups/tsA$sandbox/etc/appdir" "$sandbox/manifest"
        echo "CUSTOM" > "$target/inner.conf"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/appdir/inner.conf"
        python3 - "$manifest" "$sandbox" "$order" << 'EOF'
import json, sys
mp, sb, order = sys.argv[1:4]
canonical = {"target": f"{sb}/etc/appdir", "component": "demo", "was_existing": True,
             "backup_path": f"{sb}/backups/tsA{sb}/etc/appdir"}
alias_rec = {"target": f"{sb}/etc/appdir/", "component": "demo", "was_existing": False, "backup_path": ""}
records = [canonical, alias_rec] if order == "canonical_first" else [alias_rec, canonical]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            r=0; manifest_validate 2> "$2/validate.err" || r=$?
            echo "$r" > "$2/validate.rc"
            r=0; manifest_has_target "$3" 2> /dev/null || r=$?
            echo "$r" > "$2/has-canonical.rc"
            r=0; manifest_has_target "$4" 2> /dev/null || r=$?
            echo "$r" > "$2/has-alias.rc"
            r=0; manifest_recorded_backup "$3" > /dev/null 2>&1 || r=$?
            echo "$r" > "$2/recorded-canonical.rc"
            r=0; manifest_recorded_backup "$4" > /dev/null 2>&1 || r=$?
            echo "$r" > "$2/recorded-alias.rc"
        ' "$target" "$alias_target"
        assert_eq "2" "$(cat "$sandbox/validate.rc")" "alias slashdir $order: manifest_validate is rc2"
        assert_contains "duplicate record for target" "$(cat "$sandbox/validate.err")" "alias slashdir $order: validate names the duplicate"
        assert_eq "2" "$(cat "$sandbox/has-canonical.rc")" "alias slashdir $order: has_target canonical spelling is rc2"
        assert_eq "2" "$(cat "$sandbox/has-alias.rc")" "alias slashdir $order: has_target slashed spelling is rc2"
        assert_eq "2" "$(cat "$sandbox/recorded-canonical.rc")" "alias slashdir $order: recorded_backup canonical spelling is rc2"
        assert_eq "2" "$(cat "$sandbox/recorded-alias.rc")" "alias slashdir $order: recorded_backup slashed spelling is rc2"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "alias slashdir $order: rollback must fail (rc=$rc)"; fi
        assert_eq "CUSTOM" "$(cat "$target/inner.conf")" "alias slashdir $order: directory target untouched"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"))' "$manifest")"
        assert_eq "2 2" "$counts" "alias slashdir $order: both records kept quarantined as duplicates"
        assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "alias slashdir $order: duplicate is reported"
    done

    # sibling isolation: the alias-duplicate target is refused, the valid
    # sibling record still restores and is consumed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    alias_target="$sandbox/etc/./demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": f"{sb}/etc/./demo.conf", "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "alias duplicate sibling: rollback must fail overall (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$target")" "alias duplicate sibling: duplicate target untouched"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "alias duplicate sibling: valid sibling restored"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(sum(1 for x in r if isinstance(x, dict) and x.get("target") in sys.argv[3:5]), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]))' "$manifest" "$sandbox/etc/other.conf" "$target" "$alias_target")"
    assert_eq "2 0" "$counts" "alias duplicate sibling: duplicates kept, sibling consumed"
    assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "alias duplicate sibling: duplicate is reported"

    # EC preflight (the #89 harness): an alias-duplicate manifest aborts
    # the EC uninstall before any side-effect command runs
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    install_ec_stubs "$sandbox"
    printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
    chmod +x "$sandbox/ec-control"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": f"{sb}/etc/./demo.conf", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_ec_uninstall_alias() {
        run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
                CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            uninstall_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }
    : > "$sandbox/calls.log"
    run_ec_uninstall_alias > /dev/null
    assert_eq "1" "$(cat "$sandbox/rc")" "EC preflight alias-duplicate aborts EC uninstall (rc=1)"
    assert_eq "" "$(cat "$sandbox/calls.log")" "EC preflight alias-duplicate runs no side-effect command"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "EC preflight alias-duplicate is reported"
    assert_contains "not trustworthy" "$(cat "$sandbox/out.txt")" "EC preflight alias-duplicate is reported as untrusted"
}

# ---------------------------------------------------------------------------
# 92. alias writer key matching + slashed-target operations: adding an
#     entry over an alias pair refuses (rc1, byte-identical) while a
#     single slashed record is replaced by the unslashed spelling (rc0,
#     exactly one record); a slashed symlink-to-dir delete removes only
#     the link (referent marker intact), and slashed real dirs delete
#     and restore normally
# ---------------------------------------------------------------------------
test_alias_writer_and_slashed_targets() {
    local sandbox manifest target rc state

    # manifest_add_entry over an alias pair: rc1, byte-identical
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": f"{sb}/etc/./demo.conf", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$2/backups/tsA$2/etc/demo.conf"
    ')"
    assert_eq "1" "$rc" "add_entry over an alias pair refuses (rc=1)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "add_entry alias-pair refusal preserves the manifest"
    assert_contains "duplicate" "$(cat "$sandbox/out.txt")" "add_entry alias-pair refusal is reported"

    # single slashed existing record + unslashed new entry: replaces it
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    install_sudo_shim "$sandbox"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/demo.conf/", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$2/backups/tsA$2/etc/demo.conf"
    ')"
    assert_eq "0" "$rc" "add_entry unslashed over a single slashed record succeeds (rc=0)"
    state="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), r[0]["target"] if len(r) == 1 else "count=%d" % len(r))' "$manifest")"
    assert_eq "1 $target" "$state" "add_entry replaces the slashed record with exactly one unslashed record"

    # distinct final-component symlinks sharing one referent are NOT
    # duplicates (the key resolves only the parent): both created links
    # are removed and the referent, which has no record, survives
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "BODY" > "$sandbox/etc/real.conf"
    ln -s "$sandbox/etc/real.conf" "$sandbox/etc/link-a.conf"
    ln -s "$sandbox/etc/real.conf" "$sandbox/etc/link-b.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/link-a.conf", "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/link-b.conf", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "distinct symlinks sharing a referent are not duplicates (rc=0)"
    if [ ! -e "$sandbox/etc/link-a.conf" ] && [ ! -L "$sandbox/etc/link-a.conf" ] && [ ! -e "$sandbox/etc/link-b.conf" ] && [ ! -L "$sandbox/etc/link-b.conf" ]; then
        ok
    else
        fail "both distinct created symlinks are removed"
    fi
    assert_eq "BODY" "$(cat "$sandbox/etc/real.conf")" "shared referent survives distinct-symlink rollback"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "distinct-symlink records consumed"

    # slashed symlink-to-dir, was_existing=false: only the link is
    # removed; the referent outside the target dir stays intact
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/outside-dir" "$sandbox/backups" "$sandbox/manifest"
    echo "MARKER" > "$sandbox/outside-dir/marker.txt"
    ln -s "$sandbox/outside-dir" "$sandbox/etc/linkdir"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/linkdir/", "component": "demo", "was_existing": False, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "slashed symlink-to-dir delete succeeds (rc=0)"
    if [ ! -e "$sandbox/etc/linkdir" ] && [ ! -L "$sandbox/etc/linkdir" ]; then
        ok
    else
        fail "slashed symlink-to-dir delete removes the link itself"
    fi
    assert_eq "MARKER" "$(cat "$sandbox/outside-dir/marker.txt")" "slashed symlink-to-dir delete leaves the referent marker intact"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "slashed symlink-to-dir record consumed after delete"

    # slashed real dir, was_existing=false: the directory is removed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc/appdir" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/appdir/", "component": "demo", "was_existing": False, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "slashed real-dir delete succeeds (rc=0)"
    if [ ! -e "$sandbox/etc/appdir" ] && [ ! -L "$sandbox/etc/appdir" ]; then
        ok
    else
        fail "slashed real-dir delete removes the directory"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "slashed real-dir delete record consumed"

    # slashed real dir, was_existing=true with a dir backup: restored
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc/appdir" "$sandbox/backups/ts1$sandbox/etc/appdir" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/appdir/inner.conf"
    echo "ORIGINAL" > "$sandbox/backups/ts1$sandbox/etc/appdir/inner.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/appdir/", "component": "demo", "was_existing": True,
            "backup_path": f"{sb}/backups/ts1{sb}/etc/appdir"}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "slashed real-dir restore succeeds (rc=0)"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/appdir/inner.conf")" "slashed real-dir restore brings back the original content"
    if [ -d "$sandbox/etc/appdir" ] && [ ! -L "$sandbox/etc/appdir" ]; then
        ok
    else
        fail "slashed real-dir restore recreates a real directory"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "slashed real-dir restore record consumed"

    # final-component "." / ".." targets denote the parent dir itself:
    # refuse before ops so the referent/parent is never emptied through
    # the spelling (record kept, rc!=0)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/outside-dir" "$sandbox/manifest" "$sandbox/backups" "$sandbox/etc"
    echo "MARKER" > "$sandbox/outside-dir/marker.txt"
    ln -s "$sandbox/outside-dir" "$sandbox/etc/linkdir"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/linkdir/.", "component": "demo", "was_existing": False, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "final-dot target delete must fail closed (rc=0)"; fi
    assert_eq "MARKER" "$(cat "$sandbox/outside-dir/marker.txt")" "final-dot target leaves referent contents intact"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "final-dot record kept"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc/appdir" "$sandbox/manifest" "$sandbox/backups"
    echo "KEEP" > "$sandbox/etc/keep.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/appdir/..", "component": "demo", "was_existing": False, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "final-dotdot target delete must fail closed (rc=0)"; fi
    assert_eq "KEEP" "$(cat "$sandbox/etc/keep.conf")" "final-dotdot target leaves parent contents intact"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "final-dotdot record kept"
}

# ---------------------------------------------------------------------------
# 93. manifest_remove_group_record alignment: a single MATCHING but
#     malformed group record is refused (rc1, manifest unchanged) like
#     the writers, while a single valid record is still removed (the EC
#     undo path for a just-written valid record is unaffected)
# ---------------------------------------------------------------------------
test_remove_group_malformed_record() {
    local sandbox manifest rc

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": "false"}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_remove_group_record "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "1" "$rc" "remove_group_record over a malformed matching record refuses (rc=1)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "remove_group_record malformed refusal preserves the manifest"
    assert_contains "malformed" "$(cat "$sandbox/out.txt")" "remove_group_record malformed refusal is reported"

    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [], "services": [],
           "groups": [{"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_remove_group_record "cros-testgrp" "testuser" "demo"
    ')"
    assert_eq "0" "$rc" "remove_group_record over a valid record still succeeds (rc=0)"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$manifest")" "valid group record removed by manifest_remove_group_record"
}

# ---------------------------------------------------------------------------
# 94. rollback parent-symlink drift: canonical keys are frozen before any
#     mutation. An initially-duplicate alias record stays refused after an
#     earlier record restores the parent symlink (S1), initially-distinct
#     records that would collide after the restore are drift-refused
#     (S2) and gate deferred services, and legitimate cases whose
#     resolved referent does not change (same-referent spelling, parent
#     created by an earlier resurrect) still roll back. Deleting the
#     parent link is strict drift for a later child record. Duplicate
#     and drift refusals persist a _rollback_quarantine marker, so a
#     second rollback run refuses the kept records unchanged instead of
#     executing the drifted/duplicated referent; removing the marker
#     and the _canonical_key baseline (and any duplicate partner) by
#     manual repair makes it executable.
# ---------------------------------------------------------------------------
test_rollback_parent_symlink_drift() {
    local sandbox manifest rc remaining dup_count services quarantined

    # S1 initial duplicate: alias -> A now, its backup is a symlink to B,
    # rec2 A/f and rec3 alias/f initially share the A/f key. Restoring
    # rec1 must not let rec3 escape the duplicate set and delete B/f.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/etc" \
        "$sandbox/backups/tsAlias$sandbox" "$sandbox/backups/tsA$sandbox/A" \
        "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "drift S1 initial-duplicate: rollback fails (rc=1)"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "drift S1 initial-duplicate: alias restored to its backup symlink to B"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "drift S1 initial-duplicate: A/f untouched"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "drift S1 initial-duplicate: B/f sentinel intact"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "drift S1 initial-duplicate: valid sibling restored"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "2 $sandbox/A/f $sandbox/alias/f" "$remaining" "drift S1 initial-duplicate: exactly the two duplicate records remain"
    dup_count="$(grep -c 'duplicate record for target' "$sandbox/out.txt" || true)"
    assert_eq "2" "$dup_count" "drift S1 initial-duplicate: both A/f and alias/f are duplicate-refused"
    assert_no_match_in_files 'changed during rollback' "drift S1 initial-duplicate: duplicate refusal preempts drift for rec3" "$sandbox/out.txt"
    assert_no_match_in_files 'Traceback' "drift S1 initial-duplicate: no traceback" "$sandbox/out.txt"
    # Both duplicate refusals persist a duplicate quarantine marker keyed
    # by the frozen initial key, and the quarantined manifest is rc2 to
    # validate and to the matching file readers.
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x), sorted(x["_rollback_quarantine"]["reason"] for x in r), sorted(x["_rollback_quarantine"]["key"] for x in r))' "$manifest")"
    assert_eq "2 2 ['duplicate', 'duplicate'] ['$sandbox/A/f', '$sandbox/A/f']" "$quarantined" "drift S1 initial-duplicate: both records quarantined as duplicates in the persisted manifest"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_validate 2> "$2/validate.err" || r=$?
        echo "$r" > "$2/validate.rc"
        r=0; manifest_has_target "$3" 2> "$2/has.err" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_recorded_backup "$3" > /dev/null 2> "$2/recorded.err" || r=$?
        echo "$r" > "$2/recorded.rc"
    ' "$sandbox/A/f"
    assert_eq "2" "$(cat "$sandbox/validate.rc")" "drift S1 quarantine: manifest_validate is rc2 on the quarantined manifest"
    assert_eq "2" "$(cat "$sandbox/has.rc")" "drift S1 quarantine: manifest_has_target matching a quarantined record is rc2"
    assert_eq "2" "$(cat "$sandbox/recorded.rc")" "drift S1 quarantine: manifest_recorded_backup matching a quarantined record is rc2"
    assert_no_match_in_files 'Traceback' "drift S1 quarantine: no traceback in validate/reader output" "$sandbox/validate.err" "$sandbox/has.err" "$sandbox/recorded.err"
    # Second run: quarantined records are refused unchanged - they must
    # not execute against the flipped alias referent on the rerun.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "drift S1 rerun: second rollback fails (rc=1)"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "drift S1 rerun: alias still restored to B"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "drift S1 rerun: A/f still untouched"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "drift S1 rerun: B/f sentinel still intact"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "2 $sandbox/A/f $sandbox/alias/f" "$remaining" "drift S1 rerun: exactly the two quarantined records remain"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x), sorted(x["_rollback_quarantine"]["reason"] for x in r))' "$manifest")"
    assert_eq "2 2 ['duplicate', 'duplicate']" "$quarantined" "drift S1 rerun: records still exactly the two quarantined, marker not duplicated"
    assert_contains "quarantined record for target" "$(cat "$sandbox/out.txt")" "drift S1 rerun: quarantine refusal is reported"
    dup_count="$(grep -c 'duplicate record for target' "$sandbox/out.txt" || true)"
    assert_eq "0" "$dup_count" "drift S1 rerun: quarantine check preempts the duplicate refusal"
    assert_no_match_in_files 'Traceback' "drift S1 rerun: no traceback" "$sandbox/out.txt"
    # Manual repair control (S1): remove the duplicate partner record
    # and strip the marker from the survivor, then a rerun executes it.
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
d = json.load(open(mp))
d["records"] = [r for r in d["records"] if r.get("target") == f"{sb}/A/f"]
for r in d["records"]:
    r.pop("_rollback_quarantine", None)
    r.pop("_canonical_key", None)
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "drift S1 manual repair: rerun succeeds after partner removal and marker strip (rc=0)"
    assert_eq "ORIGINAL-A" "$(cat "$sandbox/A/f")" "drift S1 manual repair: surviving record restores A/f"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "drift S1 manual repair: B/f sentinel intact"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "drift S1 manual repair: repaired record is consumed"

    # S2 initial distinct: rec2 is B/f (restored after rec1 flips alias
    # to B) and rec3 alias/f initially keys to A/f. After the flip rec3
    # would resolve to B/f; it must be drift-refused, not delete the
    # just-restored B original, and A/f stays untouched.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" \
        "$sandbox/backups/tsAlias$sandbox" "$sandbox/backups/tsB$sandbox/B" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "CUSTOM-B" > "$sandbox/B/f"
    echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/B/f"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/B/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsB{sb}/B/f"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "drift S2 initial-distinct: rollback must fail (rc=$rc)"; fi
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "drift S2 initial-distinct: alias restored to B"
    fi
    assert_eq "ORIGINAL-B" "$(cat "$sandbox/B/f")" "drift S2 initial-distinct: B/f restored, not deleted"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "drift S2 initial-distinct: A/f untouched"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "1 $sandbox/alias/f" "$remaining" "drift S2 initial-distinct: exactly the drifted record remains"
    assert_contains "$sandbox/alias/f changed during rollback" "$(cat "$sandbox/out.txt")" "drift S2 initial-distinct: drift is reported for alias/f"
    assert_no_match_in_files 'Traceback' "drift S2 initial-distinct: no traceback" "$sandbox/out.txt"
    # The drift refusal persists a drift quarantine marker (keyed by the
    # frozen initial A/f key) on the sole remaining record.
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x), r[0]["_rollback_quarantine"]["reason"] if len(r) == 1 else "count=%d" % len(r), r[0]["_rollback_quarantine"]["key"] if len(r) == 1 and "_rollback_quarantine" in r[0] else "nokey")' "$manifest")"
    assert_eq "1 1 drift $sandbox/A/f" "$quarantined" "drift S2 initial-distinct: rec3 quarantined as drift in the persisted manifest"
    # Second run: the quarantined record must not execute (on 5b3e412 it
    # re-snapshotted to B/f and deleted ORIGINAL-B); B/f stays intact.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "drift S2 rerun: second rollback fails (rc=1)"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "drift S2 rerun: alias still restored to B"
    fi
    assert_eq "ORIGINAL-B" "$(cat "$sandbox/B/f")" "drift S2 rerun: B/f is still ORIGINAL-B (not deleted)"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "drift S2 rerun: A/f still untouched"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "1 $sandbox/alias/f" "$remaining" "drift S2 rerun: drifted record still kept as the only remaining record"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x), r[0]["_rollback_quarantine"]["reason"] if len(r) == 1 else "count=%d" % len(r))' "$manifest")"
    assert_eq "1 1 drift" "$quarantined" "drift S2 rerun: rec3 still kept quarantined, marker not duplicated"
    assert_contains "quarantined record for target" "$(cat "$sandbox/out.txt")" "drift S2 rerun: quarantine refusal is reported"
    assert_no_match_in_files 'changed during rollback|Traceback' "drift S2 rerun: no drift re-report and no traceback" "$sandbox/out.txt"
    # Manual repair control (S2): strip the marker (the duplicate
    # partner rec2 was already consumed in run1, so no partner remains
    # to remove) and a rerun executes the remaining record normally.
    python3 - "$manifest" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
for r in d["records"]:
    r.pop("_rollback_quarantine", None)
    r.pop("_canonical_key", None)
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "drift S2 manual repair: rerun succeeds after marker strip (rc=0)"
    if [ ! -e "$sandbox/B/f" ] && [ ! -L "$sandbox/B/f" ]; then
        ok
    else
        fail "drift S2 manual repair: repaired created record executes and removes B/f through the alias"
    fi
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "drift S2 manual repair: repaired record is consumed"

    # Legitimate control: the restored symlink text spells the same
    # referent ($sb/./A vs current $sb/A), so the resolved key does not
    # change and the created file under it is still deleted.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsAlias$sandbox" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    ln -s "$sandbox/./A" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "drift same-referent flip: rollback succeeds (rc=0)"
    if [ ! -e "$sandbox/A/f" ] && [ ! -L "$sandbox/A/f" ]; then
        ok
    else
        fail "drift same-referent flip: created A/f is deleted through the alias"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "drift same-referent flip: B/f intact"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "drift same-referent flip: both records consumed"

    # Legitimate control: an earlier record resurrects a missing file
    # and creates its parent directory; a later created-file record in
    # that new directory keeps the same resolved key and is consumed.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups/tsN$sandbox/newdir" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/tsN$sandbox/newdir/f"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/newdir/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsN{sb}/newdir/f"},
    {"target": f"{sb}/newdir/g", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "drift parent-created: rollback succeeds (rc=0)"
    assert_eq "ORIGINAL" "$(cat "$sandbox/newdir/f")" "drift parent-created: missing original resurrected"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "drift parent-created: both records consumed"

    # Deleted-parent cascade (strict semantics): deleting the alias
    # itself changes how alias/f resolves, so the child record is kept
    # as drifted instead of being silently dropped as already-gone.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "drift deleted-parent: rollback must fail (rc=$rc)"; fi
    if [ ! -e "$sandbox/alias" ] && [ ! -L "$sandbox/alias" ]; then
        ok
    else
        fail "drift deleted-parent: alias link itself is deleted"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "drift deleted-parent: A/f still present and untouched"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "1 $sandbox/alias/f" "$remaining" "drift deleted-parent: child record kept as the only remaining record"
    assert_contains "$sandbox/alias/f changed during rollback" "$(cat "$sandbox/out.txt")" "drift deleted-parent: drift is reported"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "drift"))' "$manifest")"
    assert_eq "1 1" "$quarantined" "drift deleted-parent: child record quarantined as drift"

    # Deferred gating: S2 plus a valid true/true service - the drift
    # failure must gate daemon-reload/enable/start and keep the service.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" \
        "$sandbox/backups/tsAlias$sandbox" "$sandbox/backups/tsB$sandbox/B" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "CUSTOM-B" > "$sandbox/B/f"
    echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/B/f"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/B/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsB{sb}/B/f"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False, "backup_path": ""},
]
services = [{"name": "demo.service", "component": "demo", "was_enabled": True, "was_active": True}]
json.dump({"version": "2.0", "records": records, "services": services, "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "drift deferred gating: rollback must fail (rc=$rc)"; fi
    assert_eq "ORIGINAL-B" "$(cat "$sandbox/B/f")" "drift deferred gating: B/f restored"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "drift deferred gating: A/f untouched"
    assert_contains "changed during rollback" "$(cat "$sandbox/out.txt")" "drift deferred gating: drift is reported"
    assert_contains "not applying deferred service actions" "$(cat "$sandbox/out.txt")" "drift deferred gating: deferred actions are gated"
    assert_eq "" "$(cat "$sandbox/systemctl.log" 2> /dev/null || true)" "drift deferred gating: no systemctl call for the gated service"
    services="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"]; print(len(s), s[0]["name"] if len(s) == 1 else "count=%d" % len(s))' "$manifest")"
    assert_eq "1 demo.service" "$services" "drift deferred gating: service record kept"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "1 $sandbox/alias/f" "$remaining" "drift deferred gating: drifted record kept"
}

# ---------------------------------------------------------------------------
# 95. NUL / unencodable path records: a path containing an embedded NUL
#     or characters os.fsencode cannot encode is malformed per record -
#     rollback keeps it, fails rc!=0 without a traceback, and still
#     restores a valid sibling in either order; validate and both file
#     readers report it rc2, the writer preserves it while touching
#     unrelated/valid records, and the EC preflight aborts before side
#     effects. Any lone surrogate (incl. surrogateescape bytes such as
#     \udc80) is likewise unusable: validate/readers rc2 and rollback
#     isolates it per record. Other controls (LF) stay usable and
#     validate rc0.
# ---------------------------------------------------------------------------
test_nul_and_unencodable_path_records() {
    local sandbox manifest rc counts variant order

    # NUL in the target parent: rollback per-record isolation, both orders
    for order in bad_first sibling_first; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
        echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
        echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
        python3 - "$manifest" "$sandbox" "$order" << 'EOF'
import json, sys
mp, sb, order = sys.argv[1:4]
bad = {"target": f"{sb}/etc/bad" + chr(0) + "parent/f.conf", "component": "demo",
       "was_existing": True, "backup_path": ""}
sibling = {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
           "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"}
records = [bad, sibling] if order == "bad_first" else [sibling, bad]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "NUL parent $order: rollback must fail (rc=$rc)"; fi
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "NUL parent $order: no traceback in rollback output" "$sandbox/out.txt"
        # grep the file directly: the rollback failure line names the raw
        # target, so the output may contain a literal NUL byte that a
        # bash command substitution would warn about and drop.
        if grep -qF -- "path contains NUL or unencodable" "$sandbox/out.txt"; then
            ok
        else
            fail "NUL parent $order: malformed NUL record is reported"
        fi
        assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "NUL parent $order: valid sibling restored"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("target"), str) and chr(0) in x["target"]), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]))' "$manifest" "$sandbox/etc/other.conf")"
        assert_eq "1 1 0" "$counts" "NUL parent $order: bad record is the sole remaining record, sibling consumed"
    done

    # NUL in backup_path (parent and basename): validate/readers rc2,
    # rollback keeps the record and leaves its target untouched
    for variant in parent basename; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
        echo "CUSTOM" > "$sandbox/etc/demo.conf"
        echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
        echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
if variant == "parent":
    bad_bp = f"{sb}/backups/bad" + chr(0) + f"ts{sb}/etc/demo.conf"
else:
    bad_bp = f"{sb}/backups/tsA{sb}/etc/demo" + chr(0) + ".conf"
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True, "backup_path": bad_bp},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "NUL backup_path $variant: manifest_validate is rc2"
        assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "NUL backup_path $variant: validate names the malformed record"
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "NUL backup_path $variant: no traceback in validate output" "$sandbox/out.txt"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        if [ "$rc" -ne 0 ]; then ok; else fail "NUL backup_path $variant: rollback must fail (rc=$rc)"; fi
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "NUL backup_path $variant: no traceback in rollback output" "$sandbox/out.txt"
        assert_contains "path contains NUL or unencodable" "$(cat "$sandbox/out.txt")" "NUL backup_path $variant: malformed record is reported in rollback"
        assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "NUL backup_path $variant: target untouched"
        assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "NUL backup_path $variant: valid sibling restored"
        counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[3]))' "$manifest" "$sandbox/etc/demo.conf" "$sandbox/etc/other.conf")"
        assert_eq "1 1 0" "$counts" "NUL backup_path $variant: bad record kept, sibling consumed"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            r=0; manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || r=$?
            echo "$r" > "$2/has.rc"
            r=0; manifest_recorded_backup "$2/etc/demo.conf" > /dev/null 2> "$2/recorded.err" || r=$?
            echo "$r" > "$2/recorded.rc"
        '
        assert_eq "2" "$(cat "$sandbox/has.rc")" "NUL backup_path $variant: manifest_has_target is rc2"
        assert_eq "2" "$(cat "$sandbox/recorded.rc")" "NUL backup_path $variant: manifest_recorded_backup is rc2 (not rc1)"
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "NUL backup_path $variant: no traceback in reader output" "$sandbox/has.err" "$sandbox/recorded.err"
    done

    # NUL basename, unencodable-surrogate basename and parent: validate rc2
    for variant in nul_basename surrogate_basename surrogate_parent; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
if variant == "nul_basename":
    tgt = f"{sb}/etc/bad" + chr(0) + ".conf"
elif variant == "surrogate_basename":
    tgt = f"{sb}/etc/bad" + chr(0xD800) + ".conf"
else:
    tgt = f"{sb}/etc/bad" + chr(0xD800) + "parent/f.conf"
records = [{"target": tgt, "component": "demo", "was_existing": True, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "unusable target $variant: manifest_validate is rc2"
        assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "unusable target $variant: validate names the malformed record"
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "unusable target $variant: no traceback in validate output" "$sandbox/out.txt"
    done

    # Reader/writer isolation on [S valid, BAD NUL-parent]: readers for
    # S and for an absent target are unaffected by the unrelated bad
    # record; the writer adds unrelated records and replaces only S,
    # preserving BAD either way.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsNew$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "ORIGINAL" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "ORIGINAL-NEW" > "$sandbox/backups/tsNew$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": f"{sb}/etc/bad" + chr(0) + "parent/f.conf", "component": "demo",
     "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_has_target "$2/etc/absent.conf" 2> "$2/absent.err" || r=$?
        echo "$r" > "$2/absent.rc"
        r=0; manifest_recorded_backup "$2/etc/demo.conf" > "$2/recorded.out" 2> "$2/recorded.err" || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "0" "$(cat "$sandbox/has.rc")" "reader isolation: has_target for the valid record is rc0 despite BAD"
    assert_eq "1" "$(cat "$sandbox/absent.rc")" "reader isolation: has_target for an absent target is rc1 despite BAD"
    assert_eq "0" "$(cat "$sandbox/recorded.rc")" "reader isolation: recorded_backup for the valid record is rc0 despite BAD"
    assert_eq "$sandbox/backups/tsA$sandbox/etc/demo.conf" "$(cat "$sandbox/recorded.out")" "reader isolation: recorded backup path for the valid record is printed"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "reader isolation: no traceback in reader output" "$sandbox/has.err" "$sandbox/absent.err" "$sandbox/recorded.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "reader isolation: manifest_validate is still rc2 for the whole manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/unrelated.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "writer isolation: add_entry for an unrelated target succeeds despite BAD"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("target"), str) and chr(0) in x["target"]), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[3]))' "$manifest" "$sandbox/etc/demo.conf" "$sandbox/etc/unrelated.conf")"
    assert_eq "3 1 1 1" "$counts" "writer isolation: unrelated add preserves BAD and the valid record"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$2/backups/tsNew$2/etc/demo.conf"
    ')"
    assert_eq "0" "$rc" "writer isolation: add_entry for the valid target succeeds despite BAD"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; d=[x for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("target"), str) and chr(0) in x["target"]), len(d), d[0].get("backup_path") if len(d) == 1 else "count=%d" % len(d))' "$manifest" "$sandbox/etc/demo.conf")"
    assert_eq "3 1 1 $sandbox/backups/tsNew$sandbox/etc/demo.conf" "$counts" "writer isolation: replacing the valid record preserves BAD and adds no duplicate"

    # EC preflight: NUL-parent-target and NUL-backup_path manifests abort
    # the real uninstall before side effects (dry-run previews rc0)
    run_ec_uninstall_nul() {
        run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
                CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            uninstall_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }
    for variant in nul_target nul_backup; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
        echo "CUSTOM" > "$sandbox/etc/demo.conf"
        install_ec_stubs "$sandbox"
        printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
        chmod +x "$sandbox/ec-control"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
if variant == "nul_target":
    rec = {"target": f"{sb}/etc/bad" + chr(0) + "parent/f.conf", "component": "demo",
           "was_existing": True, "backup_path": ""}
else:
    rec = {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
           "backup_path": f"{sb}/backups/bad" + chr(0) + f"ts{sb}/etc/demo.conf"}
json.dump({"version": "2.0", "records": [rec], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        : > "$sandbox/calls.log"
        run_ec_uninstall_nul > /dev/null
        assert_eq "1" "$(cat "$sandbox/rc")" "EC preflight $variant: uninstall aborts (rc=1)"
        assert_eq "" "$(cat "$sandbox/calls.log")" "EC preflight $variant: no side-effect command runs"
        assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "EC preflight $variant: malformed record is reported"
        assert_contains "not trustworthy" "$(cat "$sandbox/out.txt")" "EC preflight $variant: manifest is reported as untrusted"
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "EC preflight $variant: no traceback in uninstall output" "$sandbox/out.txt"
        : > "$sandbox/calls.log"
        DRY_RUN=1 run_ec_uninstall_nul > /dev/null
        assert_eq "0" "$(cat "$sandbox/rc")" "EC preflight $variant: dry-run uninstall previews (rc=0)"
        assert_contains "Preview only" "$(cat "$sandbox/out.txt")" "EC preflight $variant: dry-run warns instead of aborting"
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "EC preflight $variant: no traceback in dry-run output" "$sandbox/out.txt"
    done

    # DC80 target: rollback isolates it per record (malformed, no marker,
    # no traceback) while the valid sibling is still restored
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
bad = {"target": f"{sb}/etc/bad" + chr(0xDC80) + ".conf", "component": "demo",
       "was_existing": True, "backup_path": ""}
sibling = {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
           "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"}
json.dump({"version": "2.0", "records": [bad, sibling], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "dc80 target: rollback must fail (rc=$rc)"; fi
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "dc80 target: no traceback in rollback output" "$sandbox/out.txt"
    assert_contains "path contains NUL or unencodable" "$(cat "$sandbox/out.txt")" "dc80 target: malformed record is reported in rollback"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "dc80 target: valid sibling restored"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("target"), str) and any(0xD800 <= ord(c) <= 0xDFFF for c in x["target"])), sum(1 for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]))' "$manifest" "$sandbox/etc/other.conf")"
    assert_eq "1 0 1 0" "$counts" "dc80 target: bad record kept unmarked as sole remaining record, sibling consumed"

    # DC80 in backup_path: validate and both matching readers are rc2
    # (recorded_backup must be rc2, not the rc1 a stdout traceback gave)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
bad_bp = f"{sb}/backups/tsA{sb}/etc/demo" + chr(0xDC80) + ".conf"
records = [{"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True, "backup_path": bad_bp}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "dc80 backup_path: manifest_validate is rc2"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "dc80 backup_path: no traceback in validate output" "$sandbox/out.txt"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_recorded_backup "$2/etc/demo.conf" > /dev/null 2> "$2/recorded.err" || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has.rc")" "dc80 backup_path: manifest_has_target matching the record is rc2"
    assert_eq "2" "$(cat "$sandbox/recorded.rc")" "dc80 backup_path: manifest_recorded_backup is rc2 (not rc1-traceback)"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "dc80 backup_path: no traceback in reader output" "$sandbox/has.err" "$sandbox/recorded.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "dc80 backup_path: rollback must fail (rc=$rc)"; fi
    assert_eq "CUSTOM" "$(cat "$sandbox/etc/demo.conf")" "dc80 backup_path: target untouched"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "dc80 backup_path: no traceback in rollback output" "$sandbox/out.txt"

    # Policy controls: an LF in the target stays a valid singleton, but
    # a surrogateescape byte (\udc80) is unusable end-to-end (stdout/log
    # printing raises) and is now malformed everywhere
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/lf\nname.conf", "component": "demo", "was_existing": True, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "policy control: LF-in-target singleton validates (rc=0)"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [{"target": f"{sb}/etc/bad" + chr(0xDC80) + ".conf", "component": "demo", "was_existing": True, "backup_path": ""}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "policy control: surrogateescape \\udc80 target is malformed (rc=2)"
    assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "policy control: \\udc80 validate names the malformed record"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "policy control: \\udc80 validate has no traceback" "$sandbox/out.txt"
    # has_target with a dc80 query matching the dc80 record is rc2 (the
    # query byte 0x80 arrives as U+DC80 via surrogateescape argv decoding).
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        dc80_target="$(printf "%s/etc/bad\200.conf" "$2")"
        r=0; manifest_has_target "$dc80_target" 2> "$2/has-dc80.err" || r=$?
        echo "$r" > "$2/has-dc80.rc"
        r=0; manifest_recorded_backup "$dc80_target" > /dev/null 2> "$2/recorded-dc80.err" || r=$?
        echo "$r" > "$2/recorded-dc80.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has-dc80.rc")" "policy control: has_target matching a \\udc80 record is rc2"
    assert_eq "2" "$(cat "$sandbox/recorded-dc80.rc")" "policy control: recorded_backup matching a \\udc80 record is rc2"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "policy control: \\udc80 readers have no traceback" "$sandbox/has-dc80.err" "$sandbox/recorded-dc80.err"
}

# ---------------------------------------------------------------------------
# 96. unusable service/group names: valid_service/valid_group apply the
#     _path_unusable rule to name/component/group/user strings, so a NUL
#     unit name or a surrogate group name is malformed (validate rc2),
#     and rollback isolates a NUL-named service per record - sibling
#     service processed, bad record kept, no systemctl call, no traceback
# ---------------------------------------------------------------------------
test_unusable_service_group_names() {
    local sandbox manifest rc counts variant needle

    for variant in nul_service_name surrogate_service_component nul_service_component nul_group_name surrogate_group_name nul_group_user surrogate_group_user surrogate_group_component; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/backups" "$sandbox/manifest"
        case "$variant" in
            nul_service_name | surrogate_service_component | nul_service_component) needle="malformed service record" ;;
            *) needle="malformed group record" ;;
        esac
        python3 - "$manifest" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
d = {"version": "2.0", "records": [], "services": [], "groups": []}
if variant == "nul_service_name":
    d["services"] = [{"name": "bad" + chr(0) + ".service", "component": "demo", "was_enabled": False, "was_active": False}]
elif variant == "surrogate_service_component":
    d["services"] = [{"name": "demo.service", "component": "de" + chr(0xDC80) + "mo", "was_enabled": False, "was_active": False}]
elif variant == "nul_service_component":
    d["services"] = [{"name": "demo.service", "component": "de" + chr(0) + "mo", "was_enabled": False, "was_active": False}]
elif variant == "nul_group_name":
    d["groups"] = [{"group": "bad" + chr(0) + "grp", "user": "testuser", "component": "demo", "was_member": False}]
elif variant == "surrogate_group_name":
    d["groups"] = [{"group": "bad" + chr(0xDC80) + "grp", "user": "testuser", "component": "demo", "was_member": False}]
elif variant == "nul_group_user":
    d["groups"] = [{"group": "plugdev", "user": "bad" + chr(0) + "user", "component": "demo", "was_member": False}]
elif variant == "surrogate_group_user":
    d["groups"] = [{"group": "plugdev", "user": "bad" + chr(0xDC80) + "user", "component": "demo", "was_member": False}]
else:
    d["groups"] = [{"group": "plugdev", "user": "testuser", "component": "de" + chr(0xDC80) + "mo", "was_member": False}]
json.dump(d, open(mp, "w"), indent=2)
EOF
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "unusable name $variant: manifest_validate is rc2"
        assert_contains "$needle" "$(cat "$sandbox/out.txt")" "unusable name $variant: validate names the malformed record"
        assert_no_match_in_files 'Traceback|UnicodeEncodeError' "unusable name $variant: no traceback in validate output" "$sandbox/out.txt"
    done

    # Rollback isolation: a NUL-named service is refused before any
    # systemctl call, kept, and fails the run while its sibling tears down.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
mp = sys.argv[1]
services = [
    {"name": "bad" + chr(0) + ".service", "component": "demo", "was_enabled": False, "was_active": False},
    {"name": "sibling.service", "component": "demo", "was_enabled": False, "was_active": False},
]
json.dump({"version": "2.0", "records": [], "services": services, "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "NUL service name: rollback must fail (rc=$rc)"; fi
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "NUL service name: no traceback in rollback output" "$sandbox/out.txt"
    assert_contains "malformed service record" "$(cat "$sandbox/out.txt")" "NUL service name: malformed service is reported"
    assert_eq "$(printf 'disable sibling.service\nstop sibling.service' | sort)" "$(sort "$sandbox/systemctl.log")" "NUL service name: only the sibling service reaches systemctl"
    counts="$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"]; print(len(s), sum(1 for x in s if x.get("name") == "sibling.service"), sum(1 for x in s if isinstance(x.get("name"), str) and chr(0) in x["name"]))' "$manifest")"
    assert_eq "1 0 1" "$counts" "NUL service name: bad record kept, sibling consumed"
}

# ---------------------------------------------------------------------------
# 97. durable canonical baseline ("_canonical_key"): a rollback that
#     selects any record persists every canonicalizing record's initial
#     key as its baseline BEFORE mutating anything, so a later
#     invocation for another component still drift/duplicate-refuses
#     against the pre-flip referent instead of re-snapshotting the
#     flipped one: (a) sequential parent->child components, (b) an
#     initially-duplicate alias pair spanning components, (c) the
#     same-referent control that must still execute, (d) a
#     scope-skipped sibling that is baselined but never marked, and
#     (e) a NUL-basename record whose unusable initial key gets no
#     baseline while a valid sibling is baselined normally.
# ---------------------------------------------------------------------------
test_rollback_baseline_cross_component() {
    local sandbox outside manifest rc remaining counts quarantined baseline_check

    # (a) Sequential parent then child: the parent run flips alias
    # A->B; the unselected child alias/f record must be KEPT with its
    # pre-flip A/f baseline (and no quarantine marker), so the child
    # run drift-refuses it instead of deleting the unrelated B/f
    # sentinel. Unrelated parent/child siblings execute in their runs.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/etc" \
        "$sandbox/backups/tsAlias$sandbox" "$sandbox/backups/tsO$sandbox/etc" \
        "$sandbox/backups/tsC$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    echo "CHILD-CUSTOM" > "$sandbox/etc/child.conf"
    echo "CHILD-ORIGINAL" > "$sandbox/backups/tsC$sandbox/etc/child.conf"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/alias/f", "component": "child", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
    {"target": f"{sb}/etc/child.conf", "component": "child", "was_existing": True,
     "backup_path": f"{sb}/backups/tsC{sb}/etc/child.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "parent"
    ')"
    assert_eq "0" "$rc" "baseline (a) parent run: rollback succeeds (rc=0)"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "baseline (a) parent run: alias restored to its backup symlink to B"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline (a) parent run: A/f untouched"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline (a) parent run: B/f sentinel intact"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "baseline (a) parent run: unrelated parent sibling restored"
    assert_eq "CHILD-CUSTOM" "$(cat "$sandbox/etc/child.conf")" "baseline (a) parent run: unrelated child sibling untouched"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "2 $sandbox/alias/f $sandbox/etc/child.conf" "$remaining" "baseline (a) parent run: exactly the two child records remain"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec={x["target"]: x for x in r if isinstance(x, dict)}.get(sys.argv[2], {}); print(rec.get("_canonical_key"), "_rollback_quarantine" in rec, len(r))' "$manifest" "$sandbox/alias/f")"
    assert_eq "$sandbox/A/f False 2" "$counts" "baseline (a) parent run: child record kept with pre-flip baseline and no quarantine marker"
    assert_no_match_in_files 'changed during rollback|Traceback' "baseline (a) parent run: no drift refusal against the unselected child record, no traceback" "$sandbox/out.txt"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "child"
    ')"
    assert_eq "1" "$rc" "baseline (a) child run: drift-refused rollback fails (rc=1)"
    assert_contains "$sandbox/alias/f changed during rollback" "$(cat "$sandbox/out.txt")" "baseline (a) child run: drift against the pre-flip baseline is reported"
    assert_contains "remove _rollback_quarantine and _canonical_key" "$(cat "$sandbox/out.txt")" "baseline (a) child run: repair instruction names both removals"
    assert_no_match_in_files 'Traceback' "baseline (a) child run: no traceback" "$sandbox/out.txt"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "baseline (a) child run: alias still restored to B"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline (a) child run: A/f still intact"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline (a) child run: B/f sentinel still intact"
    assert_eq "CHILD-ORIGINAL" "$(cat "$sandbox/etc/child.conf")" "baseline (a) child run: unrelated child sibling restored despite the drift refusal"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "1 $sandbox/alias/f" "$remaining" "baseline (a) child run: exactly the drifted record remains"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), q.get("reason"), q.get("key"), rec.get("_canonical_key"))' "$manifest")"
    assert_eq "1 drift $sandbox/A/f $sandbox/A/f" "$quarantined" "baseline (a) child run: record quarantined as drift keyed by the pre-flip baseline"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "baseline (a) child run: quarantined manifest validates rc2"

    # (b) Cross-component initial duplicate: parent owns the alias
    # record and an A/f record; child owns alias/f. Both A/f-spelled
    # records initially share the A/f key. The parent run quarantines
    # only its selected duplicate and baselines the child record; the
    # child run must then refuse it (its effective key still collides
    # with the parent record's baseline) instead of deleting B/f.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" \
        "$sandbox/backups/tsAlias$sandbox" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/A/f", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f"},
    {"target": f"{sb}/alias/f", "component": "child", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "parent"
    ')"
    assert_eq "1" "$rc" "baseline (b) parent run: duplicate-refused rollback fails (rc=1)"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "baseline (b) parent run: alias restored to its backup symlink to B"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline (b) parent run: A/f untouched"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline (b) parent run: B/f sentinel intact"
    assert_contains "duplicate record for target $sandbox/A/f" "$(cat "$sandbox/out.txt")" "baseline (b) parent run: the selected duplicate is reported"
    assert_no_match_in_files 'Traceback' "baseline (b) parent run: no traceback" "$sandbox/out.txt"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "2 $sandbox/A/f $sandbox/alias/f" "$remaining" "baseline (b) parent run: exactly the duplicate pair remains"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; parent=by.get(sys.argv[2], {}); child=by.get(sys.argv[3], {}); pq=parent.get("_rollback_quarantine") if isinstance(parent.get("_rollback_quarantine"), dict) else {}; print(len(r), pq.get("reason"), child.get("_canonical_key"), "_rollback_quarantine" in child)' "$manifest" "$sandbox/A/f" "$sandbox/alias/f")"
    assert_eq "2 duplicate $sandbox/A/f False" "$counts" "baseline (b) parent run: selected duplicate quarantined, child kept baselined but unmarked"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "child"
    ')"
    assert_eq "1" "$rc" "baseline (b) child run: refused rollback fails (rc=1)"
    assert_no_match_in_files 'Traceback' "baseline (b) child run: no traceback" "$sandbox/out.txt"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline (b) child run: A/f still intact"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline (b) child run: B/f sentinel still intact"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; child=by.get(sys.argv[2], {}); q=child.get("_rollback_quarantine") if isinstance(child.get("_rollback_quarantine"), dict) else {}; print(q.get("reason"), q.get("key"), child.get("_canonical_key"))' "$manifest" "$sandbox/alias/f")"
    assert_eq "duplicate $sandbox/A/f $sandbox/A/f" "$quarantined" "baseline (b) child run: child record quarantined as duplicate against the baselines after the flip"

    # (c) Same-referent cross-component control: the alias backup
    # symlink spells the same referent ($sb/./A vs current $sb/A), so
    # the child's baseline still equals its live key in run 2 and the
    # created file is removed through the alias with no false drift.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsAlias$sandbox" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    ln -s "$sandbox/./A" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/alias/f", "component": "child", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "parent"
    ')"
    assert_eq "0" "$rc" "baseline (c) parent run: rollback succeeds (rc=0)"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec={x["target"]: x for x in r if isinstance(x, dict)}.get(sys.argv[2], {}); print(len(r), rec.get("_canonical_key"), "_rollback_quarantine" in rec)' "$manifest" "$sandbox/alias/f")"
    assert_eq "1 $sandbox/A/f False" "$counts" "baseline (c) parent run: child kept with the normalized same-referent baseline"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "child"
    ')"
    assert_eq "0" "$rc" "baseline (c) child run: rollback succeeds without false drift (rc=0)"
    assert_no_match_in_files 'changed during rollback|Traceback' "baseline (c) child run: no drift refusal, no traceback" "$sandbox/out.txt"
    if [ ! -e "$sandbox/A/f" ] && [ ! -L "$sandbox/A/f" ]; then
        ok
    else
        fail "baseline (c) child run: created A/f is deleted through the alias"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline (c) child run: B/f intact"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "baseline (c) child run: both records consumed"

    # (d) Scope-skip baselined: a selected demo flipper restores while
    # an out-of-scope sibling (target outside the allowed prefixes,
    # valid backup inside the backup tree) is kept, baselined and
    # unmarked, with its target untouched and the run still rc0.
    make_sandbox sandbox
    make_sandbox outside
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsAlias$sandbox" \
        "$sandbox/backups/tsOut$outside/var/log" "$sandbox/manifest" "$outside/var/log"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "CUSTOM-OUT" > "$outside/var/log/foo.log"
    echo "ORIGINAL-OUT" > "$sandbox/backups/tsOut$outside/var/log/foo.log"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" "$outside" << 'EOF'
import json, sys
mp, sb, out = sys.argv[1:4]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{out}/var/log/foo.log", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsOut{out}/var/log/foo.log"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "baseline (d) scope-skip: rollback succeeds (rc=0)"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "baseline (d) scope-skip: out-of-scope record is skipped"
    assert_no_match_in_files 'Traceback' "baseline (d) scope-skip: no traceback" "$sandbox/out.txt"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "baseline (d) scope-skip: selected flipper restored to B"
    fi
    assert_eq "CUSTOM-OUT" "$(cat "$outside/var/log/foo.log")" "baseline (d) scope-skip: out-of-scope target untouched"
    baseline_check="$(python3 -c 'import json,os,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r)==1 else {}; exp=os.path.normpath(os.path.join(os.path.realpath(os.path.dirname(sys.argv[2])), os.path.basename(sys.argv[2]))); print(len(r), rec.get("target")==sys.argv[2], rec.get("_canonical_key")==exp, "_rollback_quarantine" in rec)' "$manifest" "$outside/var/log/foo.log")"
    assert_eq "1 True True False" "$baseline_check" "baseline (d) scope-skip: scope record kept with baseline filled and no quarantine marker"

    # (e) Unusable initial key: a NUL-basename record is selected by the
    # demo run (the valid sibling belongs to another component), but its
    # initial key contains the NUL, so the protective fill must skip it
    # exactly like the effective-key fallback excludes unusable
    # baselines. The sibling is still baselined by the same write.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/bad" + chr(0) + ".conf", "component": "demo",
     "was_existing": True, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "other",
     "was_existing": True, "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "baseline (e) unusable key: rollback fails on the invalid NUL record (rc=1)"
    assert_no_match_in_files 'Traceback' "baseline (e) unusable key: no traceback" "$sandbox/out.txt"
    assert_eq "OTHER-CUSTOM" "$(cat "$sandbox/etc/other.conf")" "baseline (e) unusable key: sibling target untouched"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; bad=[x for x in r if isinstance(x, dict) and isinstance(x.get("target"), str) and chr(0) in x["target"]]; sib=[x for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]]; print(len(r), len(bad), ("_canonical_key" in bad[0]) if len(bad) == 1 else "badcount", sib[0].get("_canonical_key") if len(sib) == 1 else "sibcount")' "$manifest" "$sandbox/etc/other.conf")"
    assert_eq "2 1 False $sandbox/etc/other.conf" "$counts" "baseline (e) unusable key: NUL record has no baseline, sibling baselined normally"
}

# ---------------------------------------------------------------------------
# 98. manifest write failure durability (R54-21B): deterministic
#     os.replace fault injection on the rollback python3. B1 fails the
#     protective write: nothing mutates and the manifest is byte-identical.
#     B2 fails only the final write: the durably baselined manifest keeps
#     every record with no quarantine yet, and the retry then
#     drift-quarantines alias/f instead of deleting the flipped referent.
# ---------------------------------------------------------------------------
test_rollback_manifest_replace_failure() {
    local sandbox manifest rc attempts disk quarantined

    setup_replace_guard_fixture() {
        mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/etc" \
            "$sandbox/backups/tsAlias$sandbox" "$sandbox/backups/tsO$sandbox/etc" \
            "$sandbox/manifest"
        echo "CUSTOM-A" > "$sandbox/A/f"
        echo "SENTINEL-B" > "$sandbox/B/f"
        echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
        echo "ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
        ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
        ln -s "$sandbox/A" "$sandbox/alias"
        install_systemctl_state_stub "$sandbox"
        install_manifest_replace_guard "$sandbox"
        : > "$sandbox/systemctl.log"
        : > "$sandbox/replace-guard.log"
        python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False,
     "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
services = [{"name": "sibling.service", "component": "demo",
             "was_enabled": False, "was_active": False}]
json.dump({"version": "2.0", "records": records, "services": services,
           "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    }

    # B1: the protective (first) manifest replace fails.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    setup_replace_guard_fixture
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "replace-failure B1 protective: rollback fails (rc=1)"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "replace-failure B1 protective: write failure is reported"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "replace-failure B1 protective: replace guard engaged in the rollback python"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "replace-failure B1 protective: guard injected the failure"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "1" "$attempts" "replace-failure B1 protective: exactly one manifest replace attempted"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/A" ]; then
        ok
    else
        fail "replace-failure B1 protective: alias still points to A"
    fi
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "replace-failure B1 protective: A/f untouched"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "replace-failure B1 protective: B/f untouched"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other.conf")" "replace-failure B1 protective: sibling target untouched"
    assert_eq "" "$(cat "$sandbox/systemctl.log")" "replace-failure B1 protective: no systemctl call (service loop never reached)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "replace-failure B1 protective: manifest byte-identical to initial"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "replace-failure B1 protective: no manifest .tmp leftover"
    fi
    assert_no_match_in_files 'Traceback' "replace-failure B1 protective: no traceback" "$sandbox/out.txt"

    # B2 run 1: the protective replace passes, the final one fails.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    setup_replace_guard_fixture
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=2
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "replace-failure B2 run1 final: rollback fails (rc=1)"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "replace-failure B2 run1 final: write failure is reported"
    assert_contains "$sandbox/alias/f changed during rollback" "$(cat "$sandbox/out.txt")" "replace-failure B2 run1 final: drift reported for alias/f"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "replace-failure B2 run1 final: replace guard engaged in the rollback python"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "replace-failure B2 run1 final: guard injected the failure"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "2" "$attempts" "replace-failure B2 run1 final: two manifest replaces attempted"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "replace-failure B2 run1 final: alias restored to B"
    fi
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "replace-failure B2 run1 final: sibling restored to ORIGINAL"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "replace-failure B2 run1 final: B/f sentinel intact"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "replace-failure B2 run1 final: A/f intact"
    disk="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; rec=by.get(sys.argv[2], {}); print(len(r), len(d.get("services", [])), sum(1 for x in r if isinstance(x, dict) and "_canonical_key" in x), rec.get("_canonical_key"), "_rollback_quarantine" in rec, sys.argv[3] in by)' "$manifest" "$sandbox/alias/f" "$sandbox/alias")"
    assert_eq "3 1 3 $sandbox/A/f False True" "$disk" "replace-failure B2 run1 final: disk manifest keeps all records baselined, alias/f unquarantined"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "replace-failure B2 run1 final: no manifest .tmp leftover"
    fi
    assert_no_match_in_files 'Traceback' "replace-failure B2 run1 final: no traceback" "$sandbox/out.txt"

    # B2 run 2: no injection. Baselines are already durable, so the retry
    # drift-refuses alias/f against A/f and persists only that quarantine.
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=0
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "replace-failure B2 run2 retry: rollback fails (rc=1)"
    assert_contains "$sandbox/alias/f changed during rollback" "$(cat "$sandbox/out.txt")" "replace-failure B2 run2 retry: drift reported for alias/f"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "replace-failure B2 run2 retry: replace guard engaged in the rollback python"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "1" "$attempts" "replace-failure B2 run2 retry: only the final manifest replace attempted"
    assert_contains "result=pass-through" "$(cat "$sandbox/replace-guard.log")" "replace-failure B2 run2 retry: no failure injected"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "replace-failure B2 run2 retry: alias still restored to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "replace-failure B2 run2 retry: B/f sentinel still intact"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "replace-failure B2 run2 retry: A/f still intact"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "replace-failure B2 run2 retry: sibling still ORIGINAL"
    quarantined="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"), len(d.get("services", [])))' "$manifest" "$sandbox/alias/f")"
    assert_eq "1 True drift $sandbox/A/f $sandbox/A/f 0" "$quarantined" "replace-failure B2 run2 retry: exactly alias/f remains, drift-quarantined against its baseline"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "replace-failure B2 run2 retry: no manifest .tmp leftover"
    fi
    assert_no_match_in_files 'Traceback' "replace-failure B2 run2 retry: no traceback" "$sandbox/out.txt"
}

# ---------------------------------------------------------------------------
# 99. baseline ("_canonical_key") consumers, union semantics: validate
#     dup-checks canonicalized baselines (a post-flip baselined dup pair
#     with distinct live keys is rc2, a single drifted record is rc0),
#     readers/writer discover records by live OR canonicalized baseline
#     and refuse drifted matches (rc2/rc1, byte-identical for the
#     writer) while unrelated targets stay usable, the writer mints
#     the live canonical key as the baseline of a replaced record,
#     rollback dual-drift refuses an in-run flip even when the stored
#     baseline equals the post-flip live key, the EC preflight aborts
#     on a baselined dup pair, malformed baselines are rc2/refused
#     end to end, --list ignores the baseline field, and the aware
#     path fails closed on a drifted tracked target
# ---------------------------------------------------------------------------
test_baseline_consumers() {
    local sandbox manifest rc counts variant

    # validate: baselined dup pair whose live keys are distinct after
    # the flip (alias -> B) is a duplicate by baseline; a single
    # drifted baselined record still validates (structural, rc0); a
    # live dup without baselines is still rc2
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/B" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False,
     "backup_path": "", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "baseline validate: baselined dup pair with distinct live keys is rc2"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "baseline validate: dup pair is reported as a duplicate"
    assert_contains "$sandbox/A/f" "$(cat "$sandbox/out.txt")" "baseline validate: dup message names the baseline target key"
    assert_no_match_in_files 'Traceback' "baseline validate: no traceback on the dup pair" "$sandbox/out.txt"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False,
     "backup_path": "", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "baseline validate: single drifted baselined record validates (rc=0)"
    assert_no_match_in_files 'Traceback' "baseline validate: no traceback on the single drifted record" "$sandbox/out.txt"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f"},
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "baseline validate: live dup without baselines is still rc2"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "baseline validate: live dup is still reported"

    # readers: a drifted alias/f record (baseline/sb/A/f, alias -> B)
    # is rc2 by either spelling for both readers, while an unrelated
    # valid target and an absent target are unaffected (isolation)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/etc" \
        "$sandbox/backups/tsA$sandbox/A" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-OTHER" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    ln -s "$sandbox/B" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf", "_canonical_key": f"{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/alias/f" 2> "$2/has-alias.err" || r=$?
        echo "$r" > "$2/has-alias.rc"
        r=0; manifest_has_target "$2/A/f" 2> "$2/has-a.err" || r=$?
        echo "$r" > "$2/has-a.rc"
        r=0; manifest_has_target "$2/etc/other.conf" 2> "$2/has-other.err" || r=$?
        echo "$r" > "$2/has-other.rc"
        r=0; manifest_has_target "$2/etc/absent.conf" 2> "$2/has-absent.err" || r=$?
        echo "$r" > "$2/has-absent.rc"
        r=0; manifest_recorded_backup "$2/alias/f" > "$2/recorded-alias.out" 2> "$2/recorded-alias.err" || r=$?
        echo "$r" > "$2/recorded-alias.rc"
        r=0; manifest_recorded_backup "$2/A/f" > "$2/recorded-a.out" 2> "$2/recorded-a.err" || r=$?
        echo "$r" > "$2/recorded-a.rc"
        r=0; manifest_recorded_backup "$2/etc/other.conf" > "$2/recorded-other.out" 2> "$2/recorded-other.err" || r=$?
        echo "$r" > "$2/recorded-other.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has-alias.rc")" "baseline readers: has_target by alias spelling on a drifted record is rc2"
    assert_eq "2" "$(cat "$sandbox/has-a.rc")" "baseline readers: has_target by baseline spelling on a drifted record is rc2"
    assert_eq "2" "$(cat "$sandbox/recorded-alias.rc")" "baseline readers: recorded_backup by alias spelling is rc2"
    assert_eq "2" "$(cat "$sandbox/recorded-a.rc")" "baseline readers: recorded_backup by baseline spelling is rc2"
    assert_eq "" "$(cat "$sandbox/recorded-alias.out")" "baseline readers: drifted recorded_backup prints nothing (drift check before containment output)"
    assert_eq "" "$(cat "$sandbox/recorded-a.out")" "baseline readers: drifted recorded_backup by baseline prints nothing"
    assert_eq "0" "$(cat "$sandbox/has-other.rc")" "baseline readers: unrelated valid target is rc0 while a drifted record is present"
    assert_eq "0" "$(cat "$sandbox/recorded-other.rc")" "baseline readers: unrelated recorded_backup is rc0 while a drifted record is present"
    assert_eq "$sandbox/backups/tsO$sandbox/etc/other.conf" "$(cat "$sandbox/recorded-other.out")" "baseline readers: unrelated recorded backup path is printed"
    assert_eq "1" "$(cat "$sandbox/has-absent.rc")" "baseline readers: absent target is rc1 while a drifted record is present"
    assert_no_match_in_files 'Traceback' "baseline readers: no traceback on drifted/unrelated queries" "$sandbox/has-alias.err" "$sandbox/has-a.err" "$sandbox/has-other.err" "$sandbox/recorded-alias.err" "$sandbox/recorded-a.err" "$sandbox/recorded-other.err"

    # readers: a valid non-drifted baselined record (alias -> A, the
    # live key still equals the baseline) is tracked by either
    # spelling and its recorded backup is returned
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/alias/f" 2> "$2/has-alias.err" || r=$?
        echo "$r" > "$2/has-alias.rc"
        r=0; manifest_has_target "$2/A/f" 2> "$2/has-a.err" || r=$?
        echo "$r" > "$2/has-a.rc"
        r=0; manifest_recorded_backup "$2/alias/f" > "$2/recorded-alias.out" 2> "$2/recorded-alias.err" || r=$?
        echo "$r" > "$2/recorded-alias.rc"
        r=0; manifest_recorded_backup "$2/A/f" > "$2/recorded-a.out" 2> "$2/recorded-a.err" || r=$?
        echo "$r" > "$2/recorded-a.rc"
    '
    assert_eq "0" "$(cat "$sandbox/has-alias.rc")" "baseline readers: non-drifted baselined record has_target by alias is rc0"
    assert_eq "0" "$(cat "$sandbox/has-a.rc")" "baseline readers: non-drifted baselined record has_target by baseline spelling is rc0"
    assert_eq "0" "$(cat "$sandbox/recorded-alias.rc")" "baseline readers: non-drifted recorded_backup by alias is rc0"
    assert_eq "0" "$(cat "$sandbox/recorded-a.rc")" "baseline readers: non-drifted recorded_backup by baseline spelling is rc0"
    assert_eq "$sandbox/backups/tsA$sandbox/A/f" "$(cat "$sandbox/recorded-a.out")" "baseline readers: non-drifted recorded backup path is printed"
    assert_no_match_in_files 'Traceback' "baseline readers: no traceback on non-drifted queries" "$sandbox/has-alias.err" "$sandbox/has-a.err" "$sandbox/recorded-alias.err" "$sandbox/recorded-a.err"

    # writer: adding by either spelling over a drifted record refuses
    # rc1 byte-identical; an unrelated add succeeds and preserves the
    # drifted (and other baselined) records verbatim
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/etc" \
        "$sandbox/backups/tsA$sandbox/A" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-OTHER" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    ln -s "$sandbox/B" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf", "_canonical_key": f"{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/alias/f" "demo" "1" "$2/backups/tsA$2/A/f"
    ')"
    assert_eq "1" "$rc" "baseline writer: add_entry by alias spelling over a drifted record refuses (rc=1)"
    assert_contains "drifted" "$(cat "$sandbox/out.txt")" "baseline writer: alias-spelling refusal names the drift"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline writer: alias-spelling refusal leaves the manifest byte-identical"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/A/f" "demo" "1" "$2/backups/tsA$2/A/f"
    ')"
    assert_eq "1" "$rc" "baseline writer: add_entry by baseline spelling over a drifted record refuses (rc=1)"
    assert_contains "drifted" "$(cat "$sandbox/out.txt")" "baseline writer: baseline-spelling refusal names the drift"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline writer: baseline-spelling refusal leaves the manifest byte-identical"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/unrelated.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "baseline writer: unrelated add succeeds beside a drifted record (rc=0)"
    counts="$(python3 -c 'import json,sys; mp,sb=sys.argv[1:3]; r=json.load(open(mp))["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; exp={"target": f"{sb}/alias/f", "component": "demo", "was_existing": True, "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"}; print(len(r), by.get(f"{sb}/alias/f") == exp, by.get(f"{sb}/etc/other.conf", {}).get("_canonical_key"), by.get(f"{sb}/etc/unrelated.conf", {}).get("_canonical_key"))' "$manifest" "$sandbox")"
    assert_eq "3 True $sandbox/etc/other.conf $sandbox/etc/unrelated.conf" "$counts" "baseline writer: unrelated add preserves drifted+other baselines verbatim and mints the live key for the new record"
    assert_no_match_in_files 'Traceback' "baseline writer: no traceback on drift refusals/add" "$sandbox/out.txt"

    # writer replace: a non-drifted baselined record addressed by its
    # baseline spelling is replaced (not duplicated) and the new
    # record mints the live canonical key, never the old baseline
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/backups/tsOld$sandbox/A" "$sandbox/backups/tsNew$sandbox/A" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "ORIGINAL-OLD" > "$sandbox/backups/tsOld$sandbox/A/f"
    echo "ORIGINAL-NEW" > "$sandbox/backups/tsNew$sandbox/A/f"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsOld{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/A/f" "demo" "1" "$2/backups/tsNew$2/A/f"
    ')"
    assert_eq "0" "$rc" "baseline writer replace: replacing a non-drifted baselined record succeeds (rc=0)"
    counts="$(python3 -c 'import json,sys; mp,sb=sys.argv[1:3]; r=json.load(open(mp))["records"]; d=[x for x in r if isinstance(x, dict) and x.get("_canonical_key") == f"{sb}/A/f"]; print(len(r), len(d), d[0].get("target") == f"{sb}/A/f" if len(d) == 1 else "count", d[0].get("backup_path") if len(d) == 1 else "count", sum(1 for x in r if isinstance(x, dict) and x.get("target") == f"{sb}/alias/f"))' "$manifest" "$sandbox")"
    assert_eq "1 1 True $sandbox/backups/tsNew$sandbox/A/f 0" "$counts" "baseline writer replace: exactly one record, new backup, minted baseline is the live canonical key"

    # unusable final-component query: _target_key appends the basename
    # verbatim, so a surrogateescape byte in the final component does
    # not make the query key None. A dc80-final-component query on a
    # manifest WITHOUT such a record must still be rc2 for both
    # readers (not rc1 "absent"), and the writer must refuse rc1
    # byte-identical instead of minting a poisoned record that
    # valid_record would reject. The 0x80 byte arrives as U+DC80 via
    # surrogateescape argv decoding, as in the #95 dc80 reader case.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-OTHER" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf", "_canonical_key": f"{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        dc80_target="$(printf "%s/etc/bad\200.conf" "$2")"
        r=0; manifest_has_target "$dc80_target" > "$2/has-dc80.out" 2> "$2/has-dc80.err" || r=$?
        echo "$r" > "$2/has-dc80.rc"
        r=0; manifest_recorded_backup "$dc80_target" > "$2/recorded-dc80.out" 2> "$2/recorded-dc80.err" || r=$?
        echo "$r" > "$2/recorded-dc80.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has-dc80.rc")" "baseline unusable query: has_target with a \\udc80 final component and no such record is rc2 (not rc1 absent)"
    assert_eq "2" "$(cat "$sandbox/recorded-dc80.rc")" "baseline unusable query: recorded_backup with a \\udc80 final component and no such record is rc2 (not rc1 absent)"
    assert_eq "" "$(cat "$sandbox/recorded-dc80.out")" "baseline unusable query: recorded_backup prints nothing on the unusable query"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "baseline unusable query: no traceback in reader output" "$sandbox/has-dc80.err" "$sandbox/recorded-dc80.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        dc80_target="$(printf "%s/etc/bad\200.conf" "$2")"
        manifest_add_entry "$dc80_target" "demo" "1" ""
    ')"
    assert_eq "1" "$rc" "baseline unusable writer: add_entry with a \\udc80 final-component target refuses (rc=1)"
    assert_contains "target path unusable" "$(cat "$sandbox/out.txt")" "baseline unusable writer: refusal names the unusable target path"
    assert_contains "refusing to record" "$(cat "$sandbox/out.txt")" "baseline unusable writer: refusal says it refuses to record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline unusable writer: refusal leaves the manifest byte-identical"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r))' "$manifest")"
    assert_eq "1" "$counts" "baseline unusable writer: record count unchanged (no poisoned record minted)"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "baseline unusable writer: no traceback in writer output" "$sandbox/out.txt"

    # rollback dual drift: the stored baseline of the child record
    # equals the post-flip live key (B/f), so the effective-key arm
    # alone would pass after the flipper restores alias -> B in-run;
    # the frozen-snapshot arm must still drift-refuse, keep the
    # record quarantined by the effective key, and leave B/f intact
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsAlias$sandbox" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    ln -s "$sandbox/B" "$sandbox/backups/tsAlias$sandbox/alias"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsAlias{sb}/alias"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False,
     "backup_path": "", "_canonical_key": f"{sb}/B/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "baseline rollback dual: in-run flip drift-refuses even though the baseline equals the post-flip live key (rc=1)"
    assert_contains "$sandbox/alias/f changed during rollback" "$(cat "$sandbox/out.txt")" "baseline rollback dual: drift is reported"
    assert_contains "in-run snapshot" "$(cat "$sandbox/out.txt")" "baseline rollback dual: drift message names the in-run snapshot when only the frozen arm fires"
    assert_contains "in-run snapshot was $sandbox/A/f" "$(cat "$sandbox/out.txt")" "baseline rollback dual: drift message shows the frozen A/f snapshot key"
    assert_no_match_in_files 'Traceback' "baseline rollback dual: no traceback" "$sandbox/out.txt"
    if [ -L "$sandbox/alias" ] && [ "$(readlink "$sandbox/alias")" = "$sandbox/B" ]; then
        ok
    else
        fail "baseline rollback dual: flipper still restores alias to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline rollback dual: post-flip successor B/f sentinel intact"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline rollback dual: A/f intact"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"))' "$manifest" "$sandbox/alias/f")"
    assert_eq "1 True drift $sandbox/B/f $sandbox/B/f" "$counts" "baseline rollback dual: child kept, drift-quarantined by the effective (stored baseline) key"

    # EC preflight: a baselined dup pair (distinct live keys, same
    # baseline) aborts the real uninstall before any side effect
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest" "$sandbox/stub"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    install_ec_stubs "$sandbox"
    printf '#!/usr/bin/env bash\nprintf "ec-control %%s\\n" "$*" >> "${STUB_CALL_LOG:-/dev/null}"\n' > "$sandbox/ec-control"
    chmod +x "$sandbox/ec-control"
    ln -s "$sandbox/B" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False,
     "backup_path": "", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    : > "$sandbox/calls.log"
    run_ec_uninstall_baseline_dup() {
        run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH" STUB_CALL_LOG="$2/calls.log" SUDO_USER=testuser \
                CROS_EC_CONTROL_BIN="$2/ec-control" CROS_EC_LIB_DIR="$2/ec-lib" \
                CROS_EC_KBD_FOLLOW_SCRIPT="$2/kbd-follow-idle.sh" \
                CROS_EC_ETOOL_BIN="$2/ectool" CROS_EC_UDEV_RULE="$2/udev/60-cros-ec.rules" \
                CROS_EC_UDEV_KBD_RULE="$2/udev/61-chromeos-kbd-backlight.rules"
            repo="$1"
            sb="$2"
            set --
            source "$repo/ec/install-ec.sh"
            rc=0
            uninstall_ec_tools || rc=$?
            echo "$rc" > "$sb/rc"
        '
    }
    run_ec_uninstall_baseline_dup > /dev/null
    assert_eq "1" "$(cat "$sandbox/rc")" "baseline EC preflight: baselined dup pair aborts uninstall (rc=1)"
    assert_eq "" "$(cat "$sandbox/calls.log")" "baseline EC preflight: no systemctl/hw side-effect command runs"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "baseline EC preflight: baselined duplicate is reported"
    assert_contains "not trustworthy" "$(cat "$sandbox/out.txt")" "baseline EC preflight: manifest is reported as untrusted"
    assert_no_match_in_files 'Traceback' "baseline EC preflight: no traceback in uninstall output" "$sandbox/out.txt"

    # malformed baseline matrix: null/int/empty/NUL/surrogate baselines
    # are malformed end to end (validate rc2, matching reader rc2,
    # unrelated reader rc0, matching writer rc1 byte-identical)
    for variant in null int empty nul surrogate; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
        install_sudo_shim "$sandbox"
        echo "CUSTOM" > "$sandbox/etc/demo.conf"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
        echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
        echo "ORIGINAL-OTHER" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
if variant == "null":
    bad_baseline = None
elif variant == "int":
    bad_baseline = 123
elif variant == "empty":
    bad_baseline = ""
elif variant == "nul":
    bad_baseline = f"{sb}/etc/demo" + chr(0) + ".conf"
else:
    bad_baseline = f"{sb}/etc/demo" + chr(0xD800) + ".conf"
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf", "_canonical_key": bad_baseline},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf", "_canonical_key": f"{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "baseline malformed $variant: manifest_validate is rc2"
        assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "baseline malformed $variant: validate names the malformed record"
        assert_no_match_in_files 'Traceback' "baseline malformed $variant: no traceback in validate output" "$sandbox/out.txt"
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            r=0; manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" || r=$?
            echo "$r" > "$2/has.rc"
            r=0; manifest_has_target "$2/etc/other.conf" 2> "$2/has-other.err" || r=$?
            echo "$r" > "$2/has-other.rc"
        '
        assert_eq "2" "$(cat "$sandbox/has.rc")" "baseline malformed $variant: matching has_target is rc2"
        assert_eq "0" "$(cat "$sandbox/has-other.rc")" "baseline malformed $variant: unrelated valid target has_target is rc0"
        assert_no_match_in_files 'Traceback' "baseline malformed $variant: no traceback in reader output" "$sandbox/has.err" "$sandbox/has-other.err"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$2/backups/tsA$2/etc/demo.conf"
        ')"
        assert_eq "1" "$rc" "baseline malformed $variant: matching add_entry refuses (rc=1)"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline malformed $variant: refusal leaves the manifest byte-identical"
        assert_no_match_in_files 'Traceback' "baseline malformed $variant: no traceback in writer output" "$sandbox/out.txt"
    done

    # list: a baselined record lists normally (rc0, correct count),
    # the baseline field never leaks into the output, and the
    # manifest is unchanged
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    cat > "$manifest" << 'EOF'
{"version":"2.0","records":[{"target":"/etc/demo.conf","component":"audio","was_existing":true,"installed_at":"2026-01-01 00:00:00","backup_path":"/var/backups/demo.conf","_canonical_key":"/etc/demo.conf"},{"target":"/etc/other.conf","component":"keyboard","was_existing":false,"installed_at":"2026-01-02 11:11:11","backup_path":""}],"services":[],"groups":[]}
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc=0
    run_list "$sandbox" || rc=$?
    assert_eq "0" "$rc" "baseline list: --list succeeds on a baselined manifest (rc=0)"
    assert_contains "Total installed entries: 2" "$(cat "$sandbox/list.out")" "baseline list: record count is correct"
    assert_no_match_in_files '_canonical_key' "baseline list: output does not contain the baseline field" "$sandbox/list.out"
    assert_no_match_in_files 'Traceback|SyntaxError' "baseline list: no traceback in list output" "$sandbox/list.out" "$sandbox/list.err"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline list: --list leaves the manifest unchanged"

    # aware: a drifted tracked target fails closed (rc1) by either
    # spelling, with target and manifest untouched
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/B" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/alias/f" "demo"
    ')"
    assert_eq "1" "$rc" "baseline aware: drifted tracked target by alias fails closed (rc=1)"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline aware: alias target untouched"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline aware: baseline referent untouched"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline aware: manifest untouched on drift refusal"
    assert_no_match_in_files 'Traceback' "baseline aware: no traceback on drift refusal" "$sandbox/out.txt"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/A/f" "demo"
    ')"
    assert_eq "1" "$rc" "baseline aware: drifted tracked target by baseline spelling fails closed (rc=1)"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline aware: baseline-spelling target untouched"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline aware: manifest still untouched"
}

# ---------------------------------------------------------------------------
# 100. baseline canonicalization consistency + cross-union validate +
#      writer argv guards: a handcrafted non-canonical _canonical_key
#      spelling ("/./" segment or trailing slash) reads undrifted in
#      readers/validate AND in rollback (rc0, original restored,
#      record consumed), validate collides a usable baseline against
#      the live keys of OTHER records (cross-union, rc2) while a
#      single live==baseline record still validates, and
#      manifest_add_entry refuses an unusable component argv or a
#      non-empty unusable backup_path argv rc1 byte-identical (an
#      empty backup_path stays allowed).
# ---------------------------------------------------------------------------
test_baseline_canonical_cross_and_writer_guards() {
    local sandbox manifest rc counts variant

    # non-canonical baseline spelling: readers rc0 and rollback rc0
    # restores the original and consumes the record (pre-fix the raw
    # stored baseline made rollback drift-quarantine it rc1)
    for variant in dot trailing; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        mkdir -p "$sandbox/A" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
        echo "CUSTOM-A" > "$sandbox/A/f"
        echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
baseline = f"{sb}/./A/f" if variant == "dot" else f"{sb}/A/f/"
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": baseline},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            r=0; manifest_has_target "$2/A/f" 2> "$2/has.err" || r=$?
            echo "$r" > "$2/has.rc"
            r=0; manifest_recorded_backup "$2/A/f" > "$2/recorded.out" 2> "$2/recorded.err" || r=$?
            echo "$r" > "$2/recorded.rc"
        '
        assert_eq "0" "$(cat "$sandbox/has.rc")" "canonical baseline $variant: has_target is rc0"
        assert_eq "0" "$(cat "$sandbox/recorded.rc")" "canonical baseline $variant: recorded_backup is rc0"
        assert_eq "$sandbox/backups/tsA$sandbox/A/f" "$(cat "$sandbox/recorded.out")" "canonical baseline $variant: recorded backup path is printed"
        assert_no_match_in_files 'Traceback' "canonical baseline $variant: no traceback in readers" "$sandbox/has.err" "$sandbox/recorded.err"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$rc" "canonical baseline $variant: rollback succeeds (rc=0)"
        assert_eq "ORIGINAL-A" "$(cat "$sandbox/A/f")" "canonical baseline $variant: rollback restores the original"
        counts="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")"
        assert_eq "0" "$counts" "canonical baseline $variant: rollback consumes the record"
        assert_no_match_in_files 'changed during rollback|Traceback' "canonical baseline $variant: no drift refusal or traceback in rollback" "$sandbox/out.txt"
    done

    # validate cross-union: a baseless live A/f record plus an
    # alias/f record (alias -> B) baselined at A/f is a duplicate by
    # baseline-vs-other-live collision (rc2); a single record whose
    # live key equals its baseline still validates (rc0, no
    # self-collision)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/B" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f"},
    {"target": f"{sb}/alias/f", "component": "demo", "was_existing": False,
     "backup_path": "", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "2" "$rc" "cross-union validate: baseline vs other record live key is rc2"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "cross-union validate: collision is reported as a duplicate"
    assert_contains "$sandbox/A/f" "$(cat "$sandbox/out.txt")" "cross-union validate: message names the colliding key"
    assert_contains "(duplicate _canonical_key baseline)" "$(cat "$sandbox/out.txt")" "cross-union validate: baseline-involved message keeps the baseline suffix"
    assert_no_match_in_files 'Traceback' "cross-union validate: no traceback" "$sandbox/out.txt"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "cross-union validate: single live==baseline record still validates (rc=0)"
    assert_no_match_in_files 'Traceback' "cross-union validate: no traceback on the single-record control" "$sandbox/out.txt"

    # writer argv guards: an unusable backup_path argv or component
    # argv (surrogateescape dc80) refuses rc1 before matching, leaving
    # the manifest byte-identical and the record count unchanged,
    # while an empty backup_path remains allowed
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-OTHER" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf", "_canonical_key": f"{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        dc80_bp="$(printf "%s/backups/bad\200.conf" "$2")"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" "$dc80_bp"
    ')"
    assert_eq "1" "$rc" "writer argv guard: add_entry with a \\udc80 backup_path refuses (rc=1)"
    assert_contains "backup_path unusable" "$(cat "$sandbox/out.txt")" "writer argv guard: backup_path refusal names the unusable backup_path"
    assert_contains "refusing to record it." "$(cat "$sandbox/out.txt")" "writer argv guard: backup_path refusal says it refuses to record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "writer argv guard: backup_path refusal leaves the manifest byte-identical"
    counts="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")"
    assert_eq "1" "$counts" "writer argv guard: backup_path refusal leaves the record count unchanged"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "writer argv guard: no traceback on the backup_path refusal" "$sandbox/out.txt"
    # Reset to the pristine fixture so each sub-case is isolated (a
    # regressed guard cannot poison the next sub-case's matching check);
    # a correct refusal already left the manifest byte-identical.
    cp "$sandbox/manifest.before" "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        dc80_comp="$(printf "bad\200comp")"
        manifest_add_entry "$2/etc/demo.conf" "$dc80_comp" "1" ""
    ')"
    assert_eq "1" "$rc" "writer argv guard: add_entry with a \\udc80 component refuses (rc=1)"
    assert_contains "component unusable" "$(cat "$sandbox/out.txt")" "writer argv guard: component refusal names the unusable component"
    assert_contains "refusing to record it." "$(cat "$sandbox/out.txt")" "writer argv guard: component refusal says it refuses to record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "writer argv guard: component refusal leaves the manifest byte-identical"
    counts="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")"
    assert_eq "1" "$counts" "writer argv guard: component refusal leaves the record count unchanged"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "writer argv guard: no traceback on the component refusal" "$sandbox/out.txt"
    cp "$sandbox/manifest.before" "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "writer argv guard: empty backup_path is still allowed (rc=0)"
    counts="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")"
    assert_eq "2" "$counts" "writer argv guard: empty backup_path add records the new entry"
    assert_no_match_in_files 'Traceback|UnicodeEncodeError' "writer argv guard: no traceback on the empty backup_path add" "$sandbox/out.txt"
}

# ---------------------------------------------------------------------------
# 101. R54-22 baseline immutability: a stored "_canonical_key" is read
#     lexically, never re-resolved, so when the baseline's own ancestor
#     flips (a real dir A restored as a symlink to B by a parent-record
#     rollback) the retained child record still drift-refuses in a
#     later component run instead of both sides converging on B/f and
#     deleting the unrelated B/f sentinel: (a) the cross-component
#     parent-directory transition, (c) readers/writer post-flip on that
#     same fixture (drift rc2/rc1 byte-identical, validate rc0, an
#     unrelated valid target still rc0), and (d) lexical baseline
#     guards (leading "//" normalizes lexically, a ".." forged baseline
#     and a symlink-spelled handcrafted baseline drift-refuse). The
#     symlink-spelled baseline in (d-iii) is a deliberate fail-closed
#     semantic: it is not remapped to its referent and needs manual
#     manifest repair. (b), the write-fault retry under this same
#     parent transition, is covered separately by #102 (Phase 2).
# ---------------------------------------------------------------------------
test_rollback_baseline_parent_dir_transition() {
    local sandbox manifest rc remaining counts quarantined

    # (a) Cross-component parent transition: A is a real dir at
    # baseline-fill time, so the child record under A is baselined at
    # the literal "$sb/A/f". The parent run restores A itself from its
    # symlink backup, so A becomes a symlink to B (the old real dir,
    # CUSTOM-A included, is legitimately consumed by the dir-restore
    # trash - do not assert A/f == CUSTOM-A after the parent run).
    # Re-resolving the stored A/f baseline at child-run time would
    # also yield B/f and hide the drift, deleting the sentinel.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/B" "$sandbox/etc" \
        "$sandbox/backups/tsA$sandbox" "$sandbox/backups/tsO$sandbox/etc" \
        "$sandbox/backups/tsC$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "OTHER-CUSTOM" > "$sandbox/etc/other.conf"
    echo "OTHER-ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    echo "CHILD2-CUSTOM" > "$sandbox/etc/other2.conf"
    echo "CHILD2-ORIGINAL" > "$sandbox/backups/tsC$sandbox/etc/other2.conf"
    ln -s "$sandbox/B" "$sandbox/backups/tsA$sandbox/A"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A"},
    {"target": f"{sb}/A/f", "component": "child", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
    {"target": f"{sb}/etc/other2.conf", "component": "child", "was_existing": True,
     "backup_path": f"{sb}/backups/tsC{sb}/etc/other2.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "parent"
    ')"
    assert_eq "0" "$rc" "baseline parent-transition (a) parent run: rollback succeeds (rc=0)"
    if [ -L "$sandbox/A" ] && [ "$(readlink "$sandbox/A")" = "$sandbox/B" ]; then
        ok
    else
        fail "baseline parent-transition (a) parent run: A restored to its backup symlink to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline parent-transition (a) parent run: B/f sentinel intact"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/A/f")" "baseline parent-transition (a) parent run: A/f reads the B sentinel through the restored symlink"
    assert_eq "OTHER-ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "baseline parent-transition (a) parent run: unrelated parent sibling restored"
    assert_eq "CHILD2-CUSTOM" "$(cat "$sandbox/etc/other2.conf")" "baseline parent-transition (a) parent run: unrelated child sibling untouched"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "2 $sandbox/A/f $sandbox/etc/other2.conf" "$remaining" "baseline parent-transition (a) parent run: exactly the two child records remain"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec={x["target"]: x for x in r if isinstance(x, dict)}.get(sys.argv[2], {}); print(len(r), rec.get("_canonical_key"), "_rollback_quarantine" in rec)' "$manifest" "$sandbox/A/f")"
    assert_eq "2 $sandbox/A/f False" "$counts" "baseline parent-transition (a) parent run: child kept with literal A/f baseline and no quarantine marker"
    assert_no_match_in_files 'changed during rollback|Traceback' "baseline parent-transition (a) parent run: no drift refusal against the unselected child record, no traceback" "$sandbox/out.txt"

    # (c) Readers post-flip, on this same fixture before the child
    # run (while the drift is as yet unquarantined): both spellings
    # discover the drifted record and refuse rc2, an unrelated valid
    # target stays rc0, and validate still accepts the single
    # drifted record structurally. The writer half of (c) runs on an
    # isolated fixture below, so a regressed writer cannot launder
    # this (a) fixture before the child run.
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/A/f" 2> "$2/has-a.err" || r=$?
        echo "$r" > "$2/has-a.rc"
        r=0; manifest_has_target "$2/B/f" 2> "$2/has-b.err" || r=$?
        echo "$r" > "$2/has-b.rc"
        r=0; manifest_has_target "$2/etc/other2.conf" 2> "$2/has-other2.err" || r=$?
        echo "$r" > "$2/has-other2.rc"
        r=0; manifest_recorded_backup "$2/A/f" > "$2/recorded-a.out" 2> "$2/recorded-a.err" || r=$?
        echo "$r" > "$2/recorded-a.rc"
        r=0; manifest_recorded_backup "$2/etc/other2.conf" > "$2/recorded-other2.out" 2> "$2/recorded-other2.err" || r=$?
        echo "$r" > "$2/recorded-other2.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has-a.rc")" "baseline parent-transition (c): has_target by the stored A/f spelling is rc2 (drifted discovery)"
    assert_eq "2" "$(cat "$sandbox/has-b.rc")" "baseline parent-transition (c): has_target by the live B/f spelling is rc2 (drifted discovery)"
    assert_eq "0" "$(cat "$sandbox/has-other2.rc")" "baseline parent-transition (c): unrelated valid has_target is rc0"
    assert_eq "2" "$(cat "$sandbox/recorded-a.rc")" "baseline parent-transition (c): recorded_backup by A/f is rc2"
    assert_eq "" "$(cat "$sandbox/recorded-a.out")" "baseline parent-transition (c): recorded_backup prints nothing on drift"
    assert_eq "0" "$(cat "$sandbox/recorded-other2.rc")" "baseline parent-transition (c): unrelated recorded_backup is rc0"
    assert_eq "$sandbox/backups/tsC$sandbox/etc/other2.conf" "$(cat "$sandbox/recorded-other2.out")" "baseline parent-transition (c): unrelated recorded backup path is printed"
    assert_no_match_in_files 'Traceback' "baseline parent-transition (c): no traceback in post-flip readers" "$sandbox/has-a.err" "$sandbox/has-b.err" "$sandbox/has-other2.err" "$sandbox/recorded-a.err" "$sandbox/recorded-other2.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "baseline parent-transition (c): manifest_validate is rc0 on the single drifted record (structural only)"
    assert_no_match_in_files 'Traceback' "baseline parent-transition (c): no traceback in validate" "$sandbox/out.txt"

    # (a) Child run: the stored lexical A/f baseline no longer equals
    # the live B/f key, so the created-file rollback drift-refuses,
    # quarantines the record keyed by the stored baseline, leaves the
    # sentinel untouched, and still restores the child sibling.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "child"
    ')"
    assert_eq "1" "$rc" "baseline parent-transition (a) child run: drift-refused rollback fails (rc=1)"
    assert_contains "$sandbox/A/f changed during rollback" "$(cat "$sandbox/out.txt")" "baseline parent-transition (a) child run: drift against the stored baseline is reported"
    assert_contains "(was $sandbox/A/f, now $sandbox/B/f" "$(cat "$sandbox/out.txt")" "baseline parent-transition (a) child run: report contrasts the stored A/f baseline with the live B/f key"
    assert_contains "remove _rollback_quarantine and _canonical_key" "$(cat "$sandbox/out.txt")" "baseline parent-transition (a) child run: repair instruction names both removals"
    assert_no_match_in_files 'Traceback' "baseline parent-transition (a) child run: no traceback" "$sandbox/out.txt"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline parent-transition (a) child run: B/f sentinel intact (not deleted as created)"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/A/f")" "baseline parent-transition (a) child run: A/f through the symlink still reads the sentinel intact"
    assert_eq "CHILD2-ORIGINAL" "$(cat "$sandbox/etc/other2.conf")" "baseline parent-transition (a) child run: unrelated child sibling restored despite the drift refusal"
    remaining="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), " ".join(sorted(x["target"] for x in r)))' "$manifest")"
    assert_eq "1 $sandbox/A/f" "$remaining" "baseline parent-transition (a) child run: exactly the drifted record remains"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"))' "$manifest" "$sandbox/A/f")"
    assert_eq "1 True drift $sandbox/A/f $sandbox/A/f" "$quarantined" "baseline parent-transition (a) child run: sole record drift-quarantined keyed and baselined by the stored A/f"

    # (a) Third run: the quarantined record refuses unchanged and the
    # sentinel is still untouched.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "child"
    ')"
    assert_eq "1" "$rc" "baseline parent-transition (a) third run: quarantined rollback fails (rc=1)"
    assert_contains "quarantined record for target $sandbox/A/f" "$(cat "$sandbox/out.txt")" "baseline parent-transition (a) third run: quarantined refusal is reported"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline parent-transition (a) third run: B/f sentinel still intact"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/A/f")" "baseline parent-transition (a) third run: A/f through the symlink still reads the sentinel intact"
    assert_no_match_in_files 'Traceback' "baseline parent-transition (a) third run: no traceback" "$sandbox/out.txt"

    # (c) Writer post-flip, isolated was_existing=true variant built
    # directly in the post-flip state (A a symlink to B, record
    # targeting A/f with the stored lexical A/f baseline, plus an
    # unrelated valid sibling): the writer must refuse rc1
    # byte-identical instead of laundering the drift into a fresh
    # record minted for the B referent.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/B" "$sandbox/etc" \
        "$sandbox/backups/tsA$sandbox/A" "$sandbox/backups/tsO$sandbox/etc" \
        "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "SENTINEL-B" > "$sandbox/B/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
    echo "ORIGINAL-OTHER" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    ln -s "$sandbox/B" "$sandbox/A"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "child", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/A/f"},
    {"target": f"{sb}/etc/other.conf", "component": "child", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf", "_canonical_key": f"{sb}/etc/other.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/A/f" "child" "1" ""
    ')"
    assert_eq "1" "$rc" "baseline parent-transition (c): manifest_add_entry by A/f post-flip refuses (rc=1)"
    assert_contains "is drifted from its _canonical_key baseline" "$(cat "$sandbox/out.txt")" "baseline parent-transition (c): writer refusal names the drift"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "baseline parent-transition (c): writer refusal leaves the manifest byte-identical"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "baseline parent-transition (c): sentinel intact after the refused writer"
    assert_no_match_in_files 'Traceback' "baseline parent-transition (c): no traceback on the writer refusal" "$sandbox/out.txt"

    # (d-i) Leading "//" baseline: lexical normalization collapses the
    # empty segments, so a handcrafted "//$sb/A/f" baseline on a valid
    # A/f record (A a real dir) reads undrifted in readers and
    # rollback restores/consumes it. (This spelling also passes with
    # the old re-resolving comparison; it pins the normalization
    # choice, unlike (d-ii)/(d-iii).)
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"/{sb}/A/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/A/f" 2> "$2/has.err" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_recorded_backup "$2/A/f" > "$2/recorded.out" 2> "$2/recorded.err" || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "0" "$(cat "$sandbox/has.rc")" "baseline lexical guard (d-i) leading-//: has_target is rc0"
    assert_eq "0" "$(cat "$sandbox/recorded.rc")" "baseline lexical guard (d-i) leading-//: recorded_backup is rc0"
    assert_eq "$sandbox/backups/tsA$sandbox/A/f" "$(cat "$sandbox/recorded.out")" "baseline lexical guard (d-i) leading-//: recorded backup path is printed"
    assert_no_match_in_files 'Traceback' "baseline lexical guard (d-i) leading-//: no traceback in readers" "$sandbox/has.err" "$sandbox/recorded.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "baseline lexical guard (d-i) leading-//: rollback succeeds (rc=0)"
    assert_eq "ORIGINAL-A" "$(cat "$sandbox/A/f")" "baseline lexical guard (d-i) leading-//: rollback restores the original"
    counts="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")"
    assert_eq "0" "$counts" "baseline lexical guard (d-i) leading-//: rollback consumes the record"
    assert_no_match_in_files 'changed during rollback|Traceback' "baseline lexical guard (d-i) leading-//: no drift refusal or traceback in rollback" "$sandbox/out.txt"

    # (d-ii) Forged ".." baseline: a -> $sb/X2/Y, so re-resolving
    # "$sb/a/../f" would collapse it to the live $sb/X2/f key and hide
    # the forgery, but lexically ".." is preserved verbatim and never
    # matches the absolute live key: readers refuse rc2 drift and
    # rollback drift-refuses with the target untouched.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/X2/Y" "$sandbox/backups/tsX2$sandbox/X2" "$sandbox/manifest"
    echo "CUSTOM-X2" > "$sandbox/X2/f"
    echo "ORIGINAL-X2" > "$sandbox/backups/tsX2$sandbox/X2/f"
    ln -s "$sandbox/X2/Y" "$sandbox/a"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/X2/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsX2{sb}/X2/f", "_canonical_key": f"{sb}/a/../f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/X2/f" 2> "$2/has.err" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_recorded_backup "$2/X2/f" > "$2/recorded.out" 2> "$2/recorded.err" || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has.rc")" "baseline lexical guard (d-ii) dotdot baseline: has_target is rc2 (drift)"
    assert_eq "2" "$(cat "$sandbox/recorded.rc")" "baseline lexical guard (d-ii) dotdot baseline: recorded_backup is rc2 (drift)"
    assert_eq "" "$(cat "$sandbox/recorded.out")" "baseline lexical guard (d-ii) dotdot baseline: recorded_backup prints nothing on drift"
    assert_no_match_in_files 'Traceback' "baseline lexical guard (d-ii) dotdot baseline: no traceback in readers" "$sandbox/has.err" "$sandbox/recorded.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "baseline lexical guard (d-ii) dotdot baseline: manifest_validate is rc0 (single drifted, structural only)"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "baseline lexical guard (d-ii) dotdot baseline: rollback drift-refuses (rc=1)"
    assert_contains "changed during rollback" "$(cat "$sandbox/out.txt")" "baseline lexical guard (d-ii) dotdot baseline: rollback reports the drift"
    assert_eq "CUSTOM-X2" "$(cat "$sandbox/X2/f")" "baseline lexical guard (d-ii) dotdot baseline: target untouched"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"))' "$manifest" "$sandbox/X2/f")"
    assert_eq "1 True drift $sandbox/a/../f $sandbox/a/../f" "$quarantined" "baseline lexical guard (d-ii) dotdot baseline: record drift-quarantined keyed by the lexical forged baseline"
    assert_no_match_in_files 'Traceback' "baseline lexical guard (d-ii) dotdot baseline: no traceback in rollback" "$sandbox/out.txt"

    # (d-iii) Symlink-spelled handcrafted baseline: alias -> A (real),
    # target $sb/A/f, baseline "$sb/alias/f". Re-resolving the
    # baseline would remap it to $sb/A/f and read undrifted; lexically
    # the stored string is trusted as-is, so it drift-refuses for
    # manual repair. This fail-closed treatment of a handcrafted
    # symlink spelling is deliberate (minted/filled baselines are
    # canonical and unaffected).
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/A" "$sandbox/backups/tsA$sandbox/A" "$sandbox/manifest"
    echo "CUSTOM-A" > "$sandbox/A/f"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/A/f"
    ln -s "$sandbox/A" "$sandbox/alias"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A/f", "_canonical_key": f"{sb}/alias/f"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        r=0; manifest_has_target "$2/A/f" 2> "$2/has.err" || r=$?
        echo "$r" > "$2/has.rc"
        r=0; manifest_recorded_backup "$2/A/f" > "$2/recorded.out" 2> "$2/recorded.err" || r=$?
        echo "$r" > "$2/recorded.rc"
    '
    assert_eq "2" "$(cat "$sandbox/has.rc")" "baseline lexical guard (d-iii) symlink-spelled baseline: has_target is rc2 (drift, deliberate fail-closed)"
    assert_eq "2" "$(cat "$sandbox/recorded.rc")" "baseline lexical guard (d-iii) symlink-spelled baseline: recorded_backup is rc2 (drift)"
    assert_no_match_in_files 'Traceback' "baseline lexical guard (d-iii) symlink-spelled baseline: no traceback in readers" "$sandbox/has.err" "$sandbox/recorded.err"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "baseline lexical guard (d-iii) symlink-spelled baseline: manifest_validate is rc0 (single drifted, structural only)"
    assert_no_match_in_files 'Traceback' "baseline lexical guard (d-iii) symlink-spelled baseline: no traceback in validate" "$sandbox/out.txt"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "baseline lexical guard (d-iii) symlink-spelled baseline: rollback drift-refuses (rc=1)"
    assert_contains "changed during rollback" "$(cat "$sandbox/out.txt")" "baseline lexical guard (d-iii) symlink-spelled baseline: rollback reports the drift"
    assert_eq "CUSTOM-A" "$(cat "$sandbox/A/f")" "baseline lexical guard (d-iii) symlink-spelled baseline: target untouched"
    quarantined="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"))' "$manifest" "$sandbox/A/f")"
    assert_eq "1 True drift $sandbox/alias/f $sandbox/alias/f" "$quarantined" "baseline lexical guard (d-iii) symlink-spelled baseline: record drift-quarantined keyed by the stored alias/f spelling"
    assert_no_match_in_files 'Traceback' "baseline lexical guard (d-iii) symlink-spelled baseline: no traceback in rollback" "$sandbox/out.txt"
}

# ---------------------------------------------------------------------------
# 102. R54-22 acceptance (b): final-manifest-write failure under a
#     parent-dir -> symlink transition. The protective write durably
#     baselines the child at the literal "$sb/A/f" before A (a real
#     dir) is restored from its symlink backup to B; the injected
#     final-write failure therefore leaves every record baselined and
#     the child unquarantined on disk, so the retry must drift-refuse
#     the child against that stored baseline (read lexically, never
#     re-resolved to B/f) instead of deleting the B/f sentinel. B1 is
#     the same-component ("demo") shape with a sibling file + service
#     and a third run pinning the persisted quarantine; B2 splits the
#     parent and child records across components.
# ---------------------------------------------------------------------------
test_rollback_baseline_parent_transition_writefault() {
    local sandbox manifest rc attempts disk quarantined

    setup_parent_transition_writefault_base() {
        mkdir -p "$sandbox/A" "$sandbox/B" \
            "$sandbox/backups/tsA$sandbox" "$sandbox/manifest"
        echo "CUSTOM-A" > "$sandbox/A/f"
        echo "SENTINEL-B" > "$sandbox/B/f"
        ln -s "$sandbox/B" "$sandbox/backups/tsA$sandbox/A"
        install_systemctl_state_stub "$sandbox"
        install_manifest_replace_guard "$sandbox"
        : > "$sandbox/systemctl.log"
        : > "$sandbox/replace-guard.log"
    }

    # B1 same-component: demo owns the parent A record (real dir,
    # symlink backup to B), the created child A/f, a valid sibling
    # etc/other.conf, and sibling.service (was_enabled/was_active
    # false/false). Run 1 fails only the final manifest write: the
    # protective write has already durably baselined every record
    # (child at the literal "$sb/A/f"), the in-memory drift
    # quarantine for the child is lost with the failed final write,
    # and the disk manifest keeps all records + the service.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    setup_parent_transition_writefault_base
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsO$sandbox/etc"
    echo "CUSTOM-OTHER" > "$sandbox/etc/other.conf"
    echo "ORIGINAL" > "$sandbox/backups/tsO$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A"},
    {"target": f"{sb}/A/f", "component": "demo", "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/other.conf", "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsO{sb}/etc/other.conf"},
]
services = [{"name": "sibling.service", "component": "demo",
             "was_enabled": False, "was_active": False}]
json.dump({"version": "2.0", "records": records, "services": services,
           "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=2
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "parent-transition writefault B1 run1 final: rollback fails (rc=1)"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run1 final: write failure is reported"
    assert_contains "$sandbox/A/f changed during rollback" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run1 final: in-run drift reported for the child"
    assert_contains "(was $sandbox/A/f, now $sandbox/B/f" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run1 final: drift contrasts the literal A/f baseline with the live B/f key"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B1 run1 final: replace guard engaged in the rollback python"
    assert_contains "result=pass-through" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B1 run1 final: protective replace passed through"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B1 run1 final: guard injected the final-write failure"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "2" "$attempts" "parent-transition writefault B1 run1 final: two manifest replaces attempted (protective pass, final injected)"
    if [ -L "$sandbox/A" ] && [ "$(readlink "$sandbox/A")" = "$sandbox/B" ]; then
        ok
    else
        fail "parent-transition writefault B1 run1 final: A restored to its backup symlink to B"
    fi
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "parent-transition writefault B1 run1 final: sibling restored to ORIGINAL"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "parent-transition writefault B1 run1 final: B/f sentinel intact"
    disk="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; rec=by.get(sys.argv[2], {}); svcs=d.get("services", []); print(len(r), len(svcs), sum(1 for x in r if isinstance(x, dict) and "_canonical_key" in x), rec.get("_canonical_key"), "_rollback_quarantine" in rec, sys.argv[3] in by, sys.argv[4] in by, any(isinstance(s, dict) and s.get("name") == "sibling.service" for s in svcs))' "$manifest" "$sandbox/A/f" "$sandbox/A" "$sandbox/etc/other.conf")"
    assert_eq "3 1 3 $sandbox/A/f False True True True" "$disk" "parent-transition writefault B1 run1 final: disk manifest keeps parent+child+sibling records and the service, all baselined, child unquarantined"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "parent-transition writefault B1 run1 final: no manifest .tmp leftover"
    fi
    assert_no_match_in_files 'Traceback' "parent-transition writefault B1 run1 final: no traceback" "$sandbox/out.txt"

    # B1 run 2: no injection. Every record is already baselined, so
    # no protective write runs and only the final replace is
    # attempted. The child on disk is NOT yet quarantined (run 1's
    # final write failed), so the quarantine branch does not
    # preempt: drift is reported again against the stored literal
    # baseline, the child is drift-quarantined, and the parent,
    # sibling, and service records are consumed.
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=0
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "parent-transition writefault B1 run2 retry: rollback fails (rc=1)"
    assert_contains "$sandbox/A/f changed during rollback" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run2 retry: drift re-reported (child not yet quarantined on disk, so the quarantine branch does not preempt)"
    assert_contains "(was $sandbox/A/f, now $sandbox/B/f" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run2 retry: drift contrasts the stored literal A/f baseline with the live B/f key"
    assert_contains "remove _rollback_quarantine and _canonical_key" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run2 retry: repair instruction names both removals"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B1 run2 retry: replace guard engaged in the rollback python"
    assert_contains "result=pass-through" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B1 run2 retry: no failure injected"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "1" "$attempts" "parent-transition writefault B1 run2 retry: only the final manifest replace attempted (no protective rewrite)"
    if [ -L "$sandbox/A" ] && [ "$(readlink "$sandbox/A")" = "$sandbox/B" ]; then
        ok
    else
        fail "parent-transition writefault B1 run2 retry: A still a symlink to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "parent-transition writefault B1 run2 retry: B/f sentinel intact (not deleted as created)"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/A/f")" "parent-transition writefault B1 run2 retry: A/f through the symlink still reads the sentinel intact"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/other.conf")" "parent-transition writefault B1 run2 retry: sibling still ORIGINAL"
    quarantined="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"), len(d.get("services", [])))' "$manifest" "$sandbox/A/f")"
    assert_eq "1 True drift $sandbox/A/f $sandbox/A/f 0" "$quarantined" "parent-transition writefault B1 run2 retry: parent+sibling+service consumed; sole remaining child drift-quarantined keyed and baselined by the literal A/f"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "parent-transition writefault B1 run2 retry: no manifest .tmp leftover"
    fi
    assert_no_match_in_files 'Traceback' "parent-transition writefault B1 run2 retry: no traceback" "$sandbox/out.txt"

    # B1 run 3: the persisted quarantine now preempts the drift
    # check - the refusal is the unchanged quarantined record, no
    # drift is re-reported, nothing changes (so no manifest replace
    # is attempted at all), and the sentinel stays intact.
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=0
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "parent-transition writefault B1 run3 quarantined: rollback fails (rc=1)"
    assert_contains "quarantined record for target $sandbox/A/f" "$(cat "$sandbox/out.txt")" "parent-transition writefault B1 run3 quarantined: quarantined refusal is reported"
    assert_no_match_in_files 'changed during rollback|Traceback' "parent-transition writefault B1 run3 quarantined: quarantine branch preempts any drift re-report, no traceback" "$sandbox/out.txt"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "0" "$attempts" "parent-transition writefault B1 run3 quarantined: no manifest replace attempted (nothing changed)"
    if [ -L "$sandbox/A" ] && [ "$(readlink "$sandbox/A")" = "$sandbox/B" ]; then
        ok
    else
        fail "parent-transition writefault B1 run3 quarantined: A still a symlink to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "parent-transition writefault B1 run3 quarantined: B/f sentinel still intact"
    quarantined="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; rec=r[0] if len(r) == 1 and isinstance(r[0], dict) else {}; q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; print(len(r), rec.get("target") == sys.argv[2], q.get("reason"), q.get("key"), rec.get("_canonical_key"), len(d.get("services", [])))' "$manifest" "$sandbox/A/f")"
    assert_eq "1 True drift $sandbox/A/f $sandbox/A/f 0" "$quarantined" "parent-transition writefault B1 run3 quarantined: child remains the sole drift-quarantined record"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "parent-transition writefault B1 run3 quarantined: no manifest .tmp leftover"
    fi

    # B2 cross-component, fresh sandbox: the parent component owns
    # A (backup symlink to B), the child component owns the created
    # A/f. The parent run fails only its final write, leaving the
    # child record durably baselined at the literal "$sb/A/f" and
    # unmarked; the child run must then drift-quarantine it instead
    # of deleting the B/f sentinel through the flipped A.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    setup_parent_transition_writefault_base
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/A", "component": "parent", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/A"},
    {"target": f"{sb}/A/f", "component": "child", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=2
        source "$1/lib/backup.sh"
        rollback_component "parent"
    ')"
    assert_eq "1" "$rc" "parent-transition writefault B2 parent run1 final: rollback fails (rc=1)"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "parent-transition writefault B2 parent run1 final: write failure is reported"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B2 parent run1 final: replace guard engaged in the rollback python"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B2 parent run1 final: guard injected the final-write failure"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "2" "$attempts" "parent-transition writefault B2 parent run1 final: two manifest replaces attempted (protective pass, final injected)"
    assert_no_match_in_files 'changed during rollback|Traceback' "parent-transition writefault B2 parent run1 final: no drift refusal against the unselected child record, no traceback" "$sandbox/out.txt"
    if [ -L "$sandbox/A" ] && [ "$(readlink "$sandbox/A")" = "$sandbox/B" ]; then
        ok
    else
        fail "parent-transition writefault B2 parent run1 final: A restored to its backup symlink to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "parent-transition writefault B2 parent run1 final: B/f sentinel intact"
    disk="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; rec=by.get(sys.argv[2], {}); print(len(r), rec.get("_canonical_key"), "_rollback_quarantine" in rec, sys.argv[3] in by, by.get(sys.argv[3], {}).get("_canonical_key"))' "$manifest" "$sandbox/A/f" "$sandbox/A")"
    assert_eq "2 $sandbox/A/f False True $sandbox/A" "$disk" "parent-transition writefault B2 parent run1 final: disk manifest keeps parent and child, child baselined at the literal A/f and unmarked"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "parent-transition writefault B2 parent run1 final: no manifest .tmp leftover"
    fi
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log" \
            FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=0
        source "$1/lib/backup.sh"
        rollback_component "child"
    ')"
    assert_eq "1" "$rc" "parent-transition writefault B2 child run: drift-refused rollback fails (rc=1)"
    assert_contains "$sandbox/A/f changed during rollback" "$(cat "$sandbox/out.txt")" "parent-transition writefault B2 child run: drift against the stored literal baseline is reported"
    assert_contains "(was $sandbox/A/f, now $sandbox/B/f" "$(cat "$sandbox/out.txt")" "parent-transition writefault B2 child run: drift contrasts the stored A/f baseline with the live B/f key"
    assert_contains "engaged manifest=$manifest" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B2 child run: replace guard engaged in the rollback python"
    assert_contains "result=pass-through" "$(cat "$sandbox/replace-guard.log")" "parent-transition writefault B2 child run: no failure injected"
    attempts="$(grep -c '^attempt ' "$sandbox/replace-guard.log" || true)"
    assert_eq "1" "$attempts" "parent-transition writefault B2 child run: only the final manifest replace attempted"
    assert_no_match_in_files 'Traceback' "parent-transition writefault B2 child run: no traceback" "$sandbox/out.txt"
    if [ -L "$sandbox/A" ] && [ "$(readlink "$sandbox/A")" = "$sandbox/B" ]; then
        ok
    else
        fail "parent-transition writefault B2 child run: A still a symlink to B"
    fi
    assert_eq "SENTINEL-B" "$(cat "$sandbox/B/f")" "parent-transition writefault B2 child run: B/f sentinel intact (not deleted as created)"
    assert_eq "SENTINEL-B" "$(cat "$sandbox/A/f")" "parent-transition writefault B2 child run: A/f through the symlink still reads the sentinel intact"
    quarantined="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d["records"]; by={x["target"]: x for x in r if isinstance(x, dict)}; rec=by.get(sys.argv[2], {}); q=rec.get("_rollback_quarantine") if isinstance(rec.get("_rollback_quarantine"), dict) else {}; parent=by.get(sys.argv[3], {}); print(len(r), q.get("reason"), q.get("key"), rec.get("_canonical_key"), sys.argv[3] in by, "_rollback_quarantine" in parent)' "$manifest" "$sandbox/A/f" "$sandbox/A")"
    assert_eq "2 drift $sandbox/A/f $sandbox/A/f True False" "$quarantined" "parent-transition writefault B2 child run: child drift-quarantined keyed and baselined by the literal A/f, parent record kept unmarked"
    if [ ! -e "$manifest.tmp" ] && [ ! -L "$manifest.tmp" ]; then
        ok
    else
        fail "parent-transition writefault B2 child run: no manifest .tmp leftover"
    fi
}

# ---------------------------------------------------------------------------
# 103. shared target constants: defaults, CROS_ENABLEMENT_* test seams,
#      canonical-value precedence, and exported inheritance across re-source
# ---------------------------------------------------------------------------
test_shared_target_constants() {
    local sandbox values
    make_sandbox sandbox

    values="$(run_sandboxed "$sandbox" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        unset CROS_ENABLEMENT_WP_SUSPEND_TARGET CROS_ENABLEMENT_MODPROBE_TARGET
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    assert_eq "/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf|/etc/modprobe.d/99-hp-chell-power.conf" "$values" "shared target constants default to production paths"

    values="$(run_sandboxed "$sandbox" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/wp-override.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/mp-override.conf"
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    assert_eq "$sandbox/wp-override.conf|$sandbox/mp-override.conf" "$values" "shared target constants honor CROS_ENABLEMENT_* overrides"

    values="$(run_sandboxed "$sandbox" '
        export CHELL_SHARED_WP_SUSPEND_TARGET="$2/canonical-wp.conf" CHELL_SHARED_MODPROBE_TARGET="$2/canonical-mp.conf"
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/cros-wp.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/cros-mp.conf"
        source "$1/lib/backup.sh"
        printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
    ')"
    assert_eq "$sandbox/canonical-wp.conf|$sandbox/canonical-mp.conf" "$values" "shared target constants: preset canonical vars beat CROS_ENABLEMENT_* overrides"

    cat > "$sandbox/child-source.sh" << 'EOF'
#!/usr/bin/env bash
export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/child-cros-wp.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/child-cros-mp.conf"
source "$1/lib/backup.sh"
printf "%s|%s" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET"
EOF
    values="$(run_sandboxed "$sandbox" '
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/parent-wp.conf" CROS_ENABLEMENT_MODPROBE_TARGET="$2/parent-mp.conf"
        source "$1/lib/backup.sh"
        bash "$2/child-source.sh" "$1" "$2"
    ')"
    assert_eq "$sandbox/parent-wp.conf|$sandbox/parent-mp.conf" "$values" "shared target constants: exported canonical values survive a child re-source despite different CROS_ENABLEMENT_*"
}

# ---------------------------------------------------------------------------
# 104. "components" schema: valid non-empty/empty owner lists (plus unknown
#      keys and duplicate owners) are accepted; malformed shapes are
#      rejected by manifest_validate, both readers, and the file writer for
#      a matching target; an unrelated malformed dict is tolerated by
#      readers/writer and preserved value-for-value
# ---------------------------------------------------------------------------
test_components_schema_validation() {
    local sandbox manifest target rc bad_value
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/multi.conf", "component": "audio",
     "components": ["audio", "power"], "was_existing": True,
     "backup_path": "", "future_key": {"extra": 1}},
    {"target": f"{sb}/etc/empty-components.conf", "component": "audio",
     "components": [], "was_existing": True, "backup_path": ""},
    {"target": f"{sb}/etc/duplicate-owners.conf", "component": "power",
     "components": ["power", "power"], "was_existing": False, "backup_path": ""},
    {"target": f"{sb}/etc/legacy-no-components.conf", "component": "demo",
     "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [],
           "groups": [], "future_top": True}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_validate
    ')"
    assert_eq "0" "$rc" "components schema: manifest_validate accepts non-empty, empty, duplicate owners, and unknown keys"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rc=0
        manifest_has_target "$2/etc/multi.conf" || rc=$?
        rc2=0
        manifest_has_target "$2/etc/empty-components.conf" || rc2=$?
        printf "%s|%s" "$rc" "$rc2" > "$2/valid-readers.out"
    '
    assert_eq "0|0" "$(cat "$sandbox/valid-readers.out")" "components schema: readers accept non-empty and empty components"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/multi.conf" "power" "1" ""
        manifest_add_entry "$2/etc/empty-components.conf" "power" "1" ""
    ')"
    assert_eq "0" "$rc" "components schema: file writer accepts matching records with non-empty and empty components"

    for bad_value in '"power"' '[1]' '[""]' '{}' 'null'; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/shared.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        python3 - "$manifest" "$target" "$bad_value" << 'EOF'
import json, sys
mp, target, bad = sys.argv[1:4]
rec = {"target": target, "component": "audio", "components": json.loads(bad),
       "was_existing": True, "backup_path": ""}
json.dump({"version": "2.0", "records": [rec], "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "malformed components ($bad_value): manifest_validate rejects (rc=2)"
        assert_contains "malformed record" "$(cat "$sandbox/out.txt")" "malformed components ($bad_value): manifest_validate reports the record"

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rc=0
            manifest_has_target "$2/etc/shared.conf" 2> "$2/has.err" > "$2/has.out" || rc=$?
            echo "$rc" > "$2/has.rc"
            rc=0
            manifest_recorded_backup "$2/etc/shared.conf" > "$2/recorded.out" 2> "$2/recorded.err" || rc=$?
            echo "$rc" > "$2/recorded.rc"
        '
        assert_eq "2" "$(cat "$sandbox/has.rc")" "malformed components ($bad_value): manifest_has_target rejects matching record (rc=2)"
        assert_contains "corrupt install manifest" "$(cat "$sandbox/has.err")" "malformed components ($bad_value): manifest_has_target reports corrupt manifest"
        assert_eq "2" "$(cat "$sandbox/recorded.rc")" "malformed components ($bad_value): manifest_recorded_backup rejects matching record (rc=2)"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/shared.conf" "power" "1" ""
        ')"
        assert_eq "1" "$rc" "malformed components ($bad_value): matching file write is refused (rc=1)"
        assert_contains "is malformed; refusing to overwrite" "$(cat "$sandbox/out.txt")" "malformed components ($bad_value): writer refusal reports the malformed match"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "malformed components ($bad_value): writer refusal preserves the manifest"
    done

    # aware install aborts before taking a backup or rewriting the manifest
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
rec = {"target": target, "component": "audio", "components": [1],
       "was_existing": True, "backup_path": ""}
json.dump({"version": "2.0", "records": [rec], "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed components: aware install must abort (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "malformed components: aware abort preserves the manifest"
    assert_eq "0" "$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)" "malformed components: aware abort creates no backup"

    # unrelated malformed "components" dict is tolerated by readers and
    # preserved verbatim by the file writer
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/ts$sandbox/etc" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/ts$sandbox/etc/innocent.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/innocent.conf", "component": "audio",
     "components": ["audio"], "was_existing": True,
     "backup_path": f"{sb}/backups/ts{sb}/etc/innocent.conf"},
    {"target": f"{sb}/etc/unrelated.conf", "component": "audio",
     "components": "power", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rc=0
        manifest_has_target "$2/etc/innocent.conf" || rc=$?
        rr=0
        out="$(manifest_recorded_backup "$2/etc/innocent.conf")" || rr=$?
        absent=0
        manifest_has_target "$2/etc/absent.conf" || absent=$?
        printf "%s|%s|%s|%s" "$rc" "$rr" "$absent" "$out" > "$2/readers.out"
    '
    assert_eq "0|0|1|$sandbox/backups/ts$sandbox/etc/innocent.conf" "$(cat "$sandbox/readers.out")" "unrelated malformed components: readers tolerate it for an innocent target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/added.conf" "power" "0" ""
    ')"
    assert_eq "0" "$rc" "unrelated malformed components: file writer succeeds for an innocent target"
    assert_eq "3" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "unrelated malformed components: writer keeps the unrelated record"
    assert_eq "power" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(next(x["components"] for x in r if isinstance(x, dict) and x.get("target") == sys.argv[2]))' "$manifest" "$sandbox/etc/unrelated.conf")" "unrelated malformed components: writer preserves the malformed value verbatim"
}

# ---------------------------------------------------------------------------
# 105. non-object "records" entry is globally corrupt: readers refuse
#      rc2 with the corrupt-manifest message; every writer using
#      load_for_write_or_exit aborts rc1 byte-preserving without a traceback
# ---------------------------------------------------------------------------
test_non_object_record_global_rejection() {
    local sandbox manifest target rc variant
    for variant in str_after int_before null_only; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups/ts$sandbox/etc" "$sandbox/manifest"
        echo "CUSTOMIZED" > "$target"
        echo "ORIGINAL" > "$sandbox/backups/ts$sandbox/etc/demo.conf"
        python3 - "$manifest" "$target" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, target, sb, variant = sys.argv[1:5]
valid = {"target": target, "component": "audio", "was_existing": True,
         "backup_path": f"{sb}/backups/ts{sb}/etc/demo.conf"}
bad = {"str_after": "junk", "int_before": 42, "null_only": None}[variant]
if variant == "str_after":
    records = [valid, bad]
elif variant == "int_before":
    records = [bad, valid]
else:
    records = [bad]
json.dump({"version": "2.0", "records": records, "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rc=0
            manifest_has_target "$2/etc/demo.conf" 2> "$2/has.err" > "$2/has.out" || rc=$?
            echo "$rc" > "$2/has.rc"
            rc=0
            manifest_recorded_backup "$2/etc/demo.conf" > "$2/recorded.out" 2> "$2/recorded.err" || rc=$?
            echo "$rc" > "$2/recorded.rc"
        '
        assert_eq "2" "$(cat "$sandbox/has.rc")" "non-dict record ($variant): manifest_has_target returns rc2"
        assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/has.err")" "non-dict record ($variant): manifest_has_target reports the non-object record"
        assert_contains "corrupt install manifest" "$(cat "$sandbox/has.err")" "non-dict record ($variant): manifest_has_target uses the corrupt-manifest error"
        assert_eq "2" "$(cat "$sandbox/recorded.rc")" "non-dict record ($variant): manifest_recorded_backup returns rc2"
        assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/recorded.err")" "non-dict record ($variant): manifest_recorded_backup reports the non-object record"
        assert_eq "" "$(cat "$sandbox/recorded.out")" "non-dict record ($variant): manifest_recorded_backup prints no backup path"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/new.conf" "demo" "0" ""
        ')"
        assert_eq "1" "$rc" "non-dict record ($variant): manifest_add_entry aborts rc1"
        assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "non-dict record ($variant): manifest_add_entry reports the non-object record"
        assert_no_match_in_files 'Traceback' "non-dict record ($variant): manifest_add_entry prints no traceback" "$sandbox/out.txt"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "non-dict record ($variant): manifest_add_entry preserves the manifest"
    done

    # Presence readers must also refuse an untrustworthy manifest before a
    # matching-record short-circuit or a live systemctl/id query: seed BOTH
    # a valid matching service/group record and a non-object record.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_systemctl_state_stub "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": ["junk"],
           "services": [{"name": "demo.service", "component": "demo",
                         "was_enabled": False, "was_active": False}],
           "groups": [{"group": "plugdev", "user": "testuser",
                       "component": "demo", "was_member": False}]},
          open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rc=0
        manifest_service_record_state "demo.service" "demo" > "$2/svc.out" 2> "$2/svc.err" || rc=$?
        echo "$rc" > "$2/svc.rc"
        rc=0
        manifest_group_recorded "plugdev" "testuser" "demo" > "$2/grp.out" 2> "$2/grp.err" || rc=$?
        echo "$rc" > "$2/grp.rc"
    '
    assert_eq "2" "$(cat "$sandbox/svc.rc")" "non-dict record with a matching service: presence query returns rc2"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/svc.err")" "non-dict record with a matching service: presence query reports the non-object record"
    assert_eq "2" "$(cat "$sandbox/grp.rc")" "non-dict record with a matching group: presence query returns rc2"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/grp.err")" "non-dict record with a matching group: presence query reports the non-object record"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "non-dict record with a matching service: add_service still aborts rc1"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "non-dict record with a matching service: manifest preserved"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo" "0"
    ')"
    assert_eq "1" "$rc" "non-dict record with a matching group: add_group still aborts rc1"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "non-dict record with a matching group: manifest preserved"

    # Every other writer entry point also rejects the non-object record.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_systemctl_state_stub "$sandbox"
    python3 - "$manifest" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": ["junk"], "services": [],
           "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "non-dict record: manifest_add_service aborts rc1"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "non-dict record: manifest_add_service reports the non-object record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "non-dict record: manifest_add_service preserves the manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo" "0"
    ')"
    assert_eq "1" "$rc" "non-dict record: manifest_add_group aborts rc1"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "non-dict record: manifest_add_group reports the non-object record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "non-dict record: manifest_add_group preserves the manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_remove_group_record "plugdev" "testuser" "demo"
    ')"
    assert_eq "1" "$rc" "non-dict record: manifest_remove_group_record aborts rc1"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "non-dict record: manifest_remove_group_record reports the non-object record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "non-dict record: manifest_remove_group_record preserves the manifest"
}

# ---------------------------------------------------------------------------
# 106. unique manifest temp writes: save_or_exit and the rollback persist
#      use mkstemp-style temp names (legacy .tmp squat ignored), clean up
#      temps on success/failure, preserve mode/ownership, and create fresh
#      manifests with mode 0644
# ---------------------------------------------------------------------------
test_manifest_unique_temp_and_mode() {
    local sandbox manifest target rc

    # 1. fresh manifest: legacy manifest.tmp squat is ignored, mkstemp temp
    # is cleaned up, and the new manifest gets mode 0644 even under umask 077
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    mkdir "$manifest.tmp"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        umask 077
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "unique temp: save_or_exit ignores a legacy manifest.tmp squat"
    assert_eq "644" "$(stat -c '%a' "$manifest")" "unique temp: fresh manifest has mode 0644"
    if [ -d "$manifest.tmp" ]; then ok; else fail "unique temp: legacy manifest.tmp squat left untouched"; fi
    rmdir "$manifest.tmp"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique temp: no temp leftovers after fresh save_or_exit"

    # 2. existing manifest mode/ownership preserved by save_or_exit
    as_root chown 12345:12345 "$manifest"
    as_root chmod 640 "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/other.conf" "power" "0" ""
    ')"
    assert_eq "0" "$rc" "unique temp: rewrite via save_or_exit succeeds"
    assert_eq "640" "$(stat -c '%a' "$manifest")" "mode preservation: save_or_exit keeps existing manifest mode"
    assert_eq "12345:12345" "$(stat -c '%u:%g' "$manifest")" "ownership preservation: save_or_exit keeps existing manifest owner"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique temp: no temp leftovers after rewrite"

    # 3. save_or_exit replace failure: rc1, message, no traceback, temp cleaned
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    install_manifest_replace_guard "$sandbox"
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "0" ""
    ')"
    assert_eq "1" "$rc" "unique temp: save_or_exit replace failure returns rc1"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "unique temp: save_or_exit replace failure is reported"
    assert_no_match_in_files 'Traceback' "unique temp: save_or_exit replace failure prints no traceback" "$sandbox/out.txt"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "unique temp: replace guard injected the save_or_exit failure"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "unique temp: save_or_exit failure preserves the manifest"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique temp: save_or_exit failure cleans up the temp"

    # 4. rollback persist success preserves mode/owner and cleans temp
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/demo.conf"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
json.dump({"version": "2.0", "records": [
    {"target": target, "component": "demo", "was_existing": True,
     "backup_path": backup}
], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    as_root chown 12345:12345 "$manifest"
    as_root chmod 640 "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "unique temp: rollback persist succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "unique temp: rollback restores the original"
    assert_eq "0" "$(as_root python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$manifest")" "unique temp: rollback persist drops the restored record"
    assert_eq "640" "$(stat -c '%a' "$manifest")" "mode preservation: rollback persist keeps existing manifest mode"
    assert_eq "12345:12345" "$(stat -c '%u:%g' "$manifest")" "ownership preservation: rollback persist keeps existing manifest owner"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique temp: rollback persist success leaves no temp"

    # 5. rollback final persist failure: temp cleaned, manifest untouched
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/demo.conf"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, os, sys
mp, target, backup = sys.argv[1:4]
canon = os.path.normpath(os.path.join(
    os.path.realpath(os.path.dirname(target)), os.path.basename(target)))
json.dump({"version": "2.0", "records": [
    {"target": target, "component": "demo", "was_existing": True,
     "backup_path": backup, "_canonical_key": canon}
], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    install_manifest_replace_guard "$sandbox"
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "unique temp: rollback final persist replace failure returns rc1"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "unique temp: rollback final persist failure is reported"
    assert_no_match_in_files 'Traceback' "unique temp: rollback final persist failure prints no traceback" "$sandbox/out.txt"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "unique temp: replace guard injected the rollback final persist failure"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "unique temp: rollback final persist failure preserves the manifest"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "unique temp: rollback final persist failure cleans up the temp"
}

# ---------------------------------------------------------------------------
# 107. manifest_add_entry mode matrix and main compatibility: omitted $5
#      keeps legacy replace/replace-baseline behaviour for direct 4-arg
#      callers; explicit "0" merges owners while preserving the baseline;
#      explicit "1" refreshes the baseline while preserving owners; new
#      records write components + _canonical_key; ownership-neutral merge
#      skips the save (byte/inode identical)
# ---------------------------------------------------------------------------
test_writer_modes_and_legacy_compat() {
    local sandbox manifest target rc inode_before inode_after first_ts first_bp
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    echo "CURRENT" > "$target"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "audio" "1" "$2/backups/manual/original.conf"
    ')"
    assert_eq "0" "$rc" "#107: default 4-arg add creates a new record"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#107: new record writes components [audio]"
    assert_eq "$target" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#107: new record mints _canonical_key"
    first_bp="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    assert_eq "$sandbox/backups/manual/original.conf" "$first_bp" "#107: new record records backup_path"
    first_ts="$(manifest_record_field "$sandbox" "$target" "installed_at")"
    if [ -n "$first_ts" ] && [ "$first_ts" != "<absent>" ]; then ok; else fail "#107: new record records installed_at"; fi

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "power" "1" "$2/backups/manual/other.conf" "0"
    ')"
    assert_eq "0" "$rc" "#107: explicit merge mode appends co-owner"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#107: merge keeps first owner in component and appends power"
    assert_eq "$first_bp" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#107: merge preserves baseline backup_path"
    assert_eq "$first_ts" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#107: merge preserves baseline installed_at"
    assert_eq "$target" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#107: merge pins canonical key"

    cp "$manifest" "$sandbox/manifest.before"
    inode_before="$(stat -c '%i' "$manifest")"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "power" "1" "$2/backups/manual/other.conf" "0"
    ')"
    assert_eq "0" "$rc" "#107: repeated explicit merge succeeds"
    inode_after="$(stat -c '%i' "$manifest")"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#107: ownership-neutral merge leaves manifest byte-identical"
    assert_eq "$inode_before" "$inode_after" "#107: ownership-neutral merge does not replace the manifest"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "#107: no-op merge leaves no temp files"

    as_root python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
for r in d["records"]:
    if r.get("target") == target:
        r["was_existing"] = False
        r["backup_path"] = ""
        r["installed_at"] = "2000-01-01 00:00:00"
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "audio" "1" "$2/backups/manual/refreshed.conf" "1"
    ')"
    assert_eq "0" "$rc" "#107: explicit refresh succeeds"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#107: refresh preserves co-owners and updates was_existing"
    assert_eq "$sandbox/backups/manual/refreshed.conf" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#107: refresh updates backup_path"
    if [ "$(manifest_record_field "$sandbox" "$target" "installed_at")" != "2000-01-01 00:00:00" ]; then ok; else fail "#107: refresh updates installed_at"; fi

    ln -s "$sandbox/etc" "$sandbox/alias"
    as_root python3 - "$manifest" "$target" "$sandbox/alias/demo.conf" << 'EOF'
import json, sys
mp, target, alias_target = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r.get("target") == target:
        r["target"] = alias_target
        r["backup_path"] = "/old/backup"
        r["installed_at"] = "2000-01-01 00:00:00"
        r.pop("_canonical_key", None)
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "audio" "1" "$2/backups/manual/replaced.conf"
    ')"
    assert_eq "0" "$rc" "#107: omitted-mode 4-arg replace succeeds"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#107: omitted-mode replace keeps one record"
    assert_eq "$target" "$(manifest_record_field "$sandbox" "$target" "target")" "#107: omitted-mode replace writes requested target spelling"
    assert_eq "$target" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#107: omitted-mode replace mints the live canonical key"
    assert_eq "$sandbox/backups/manual/replaced.conf" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#107: omitted-mode replace updates backup_path"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#107: omitted-mode replace retains owner list"
}

# ---------------------------------------------------------------------------
# 108. tracked aware reinstall: co-owner merge preserves the first baseline
#      and one backup; same-owner reinstall is an ownership-neutral no-op
#      (byte/inode identical, no save); legacy representation is retained
#      on all targets; components=[] normalizes to absent on rewrite
# ---------------------------------------------------------------------------
test_writer_merge_retain_noop() {
    local sandbox target rc inode_before inode_after bp1
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: first install writes components [audio]"
    bp1="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#108: first install takes one baseline backup"

    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    inode_before="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    inode_after="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#108: same-owner reinstall leaves the manifest byte-identical"
    assert_eq "$inode_before" "$inode_after" "#108: same-owner reinstall skips the manifest replace"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: same-owner reinstall keeps owners unchanged"
    assert_eq "$bp1" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#108: same-owner reinstall keeps the baseline backup_path"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#108: same-owner reinstall creates no new backup"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "#108: same-owner reinstall leaves no temp files"

    echo "CUSTOM-A" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: tracked aware install appends the co-owner"
    assert_eq "$bp1" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#108: co-owner merge preserves baseline backup_path"
    assert_eq "CUSTOM-A" "$(cat "$target")" "#108: co-owner registration does not modify the file"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#108: co-owner registration creates no backup"

    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    inode_before="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    inode_after="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#108: repeated co-owner aware reinstall is byte-identical"
    assert_eq "$inode_before" "$inode_after" "#108: repeated co-owner aware reinstall skips replace"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: repeated co-owner adds no duplicate owner"

    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    inode_before="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    inode_after="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#108: first-owner reinstall with co-owners is byte-identical"
    assert_eq "$inode_before" "$inode_after" "#108: first-owner reinstall skips replace"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: first-owner reinstall keeps both owners"

    # Legacy representation (no components key) retained on a non-shared
    # target too: ownership-neutral sole-owner merge skips the save.
    make_sandbox sandbox
    target="$sandbox/etc/legacy.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "was_existing": True,
    "installed_at": "2024-01-01 00:00:00", "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    inode_before="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/legacy.conf" "audio"
    ')"
    assert_eq "0" "$rc" "#108: legacy same-owner reinstall succeeds"
    assert_eq 'null|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: legacy record stays without components"
    assert_eq "<absent>" "$(manifest_record_field "$sandbox" "$target" "components")" "#108: components key stays absent"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#108: legacy baseline installed_at preserved"
    assert_eq "CUSTOM" "$(cat "$target")" "#108: legacy reinstall leaves file content unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#108: legacy ownership-neutral reinstall is byte-identical"
    inode_after="$(stat -c '%i' "$sandbox/manifest/install-manifest.json")"
    assert_eq "$inode_before" "$inode_after" "#108: legacy ownership-neutral reinstall skips replace"

    # components=[] normalizes to absent on an actual rewrite.
    make_sandbox sandbox
    target="$sandbox/etc/empty.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": [],
    "was_existing": True, "installed_at": "2024-01-01 00:00:00",
    "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    assert_eq '[]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: seeded components=[] record"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/empty.conf" "audio"
    ')"
    assert_eq "0" "$rc" "#108: same-owner aware reinstall on components=[] succeeds"
    assert_eq 'null|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#108: components=[] normalized to absent"
    assert_eq "<absent>" "$(manifest_record_field "$sandbox" "$target" "components")" "#108: components key removed by normalization"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#108: [] normalization preserves installed_at"
    if cmp -s "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"; then
        fail "#108: components=[] normalization should rewrite the manifest"
    else
        ok
    fi
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "#108: normalization leaves no temp files"
}

# ---------------------------------------------------------------------------
# 109. require-existing writer contract: absent manifest stays absent and
#      untracked target returns rc3 before any write; tracked target merges
#      rc0; other writer failures map to rc1 (not rc3)
# ---------------------------------------------------------------------------
test_writer_require_existing() {
    local sandbox manifest target rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/target.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/target.conf" "demo" "0" "" "0" "1"
    ')"
    assert_eq "3" "$rc" "#109: require-existing on absent manifest returns rc3"
    if [ ! -e "$manifest" ]; then ok; else fail "#109: require-existing absent manifest creates no manifest file"; fi
    assert_contains "require-existing" "$(cat "$sandbox/out.txt")" "#109: require-existing refusal names the contract"

    printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/user.conf" "graphics" "0" "" "0" "1"
    ')"
    assert_eq "3" "$rc" "#109: require-existing untracked target returns rc3"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#109: require-existing untracked refusal preserves the manifest"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#109: require-existing untracked refusal creates no record"

    python3 - "$manifest" "$sandbox/etc/shared.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio"],
    "was_existing": True, "installed_at": "2024-01-01 00:00:00",
    "backup_path": "/old/backup"
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "power" "0" "" "0" "1"
    ')"
    assert_eq "0" "$rc" "#109: require-existing tracked target merges rc0"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#109: require-existing tracked target appends owner"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$sandbox/etc/shared.conf" "installed_at")" "#109: require-existing merge preserves baseline installed_at"

    printf '{bad json\n' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/target.conf" "demo" "0" "" "0" "1"
    ')"
    assert_eq "1" "$rc" "#109: corrupt manifest with require-existing maps to rc1"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#109: corrupt manifest refusal preserves bytes"

    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","components":"power","was_existing":true,"backup_path":""}],"services":[],"groups":[]}' "$sandbox/etc/target.conf" > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/target.conf" "demo" "0" "" "0" "1"
    ')"
    assert_eq "1" "$rc" "#109: malformed matching record with require-existing maps to rc1"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#109: malformed matching refusal preserves bytes"

    printf '{"version":"2.0","records":[{"target":"%s","component":"audio","was_existing":true,"backup_path":""},{"target":"%s","component":"power","was_existing":true,"backup_path":""}],"services":[],"groups":[]}' "$sandbox/etc/target.conf" "$sandbox/etc/target.conf" > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/target.conf" "demo" "0" "" "0" "1"
    ')"
    assert_eq "1" "$rc" "#109: duplicate valid records with require-existing map to rc1"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#109: duplicate valid refusal preserves bytes"
}

# ---------------------------------------------------------------------------
# 110. force refresh: aware force preserves co-owners and updates baseline;
#      force by a non-owner appends the caller; legacy records stay legacy
#      while the baseline is refreshed; force on untracked creates a fresh
#      components-bearing record
# ---------------------------------------------------------------------------
test_writer_force_refresh_preserves_owners() {
    local sandbox target rc bp1 bp2 bp3
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    bp1="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    echo "CUSTOM-A" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#110: co-owner install recorded"

    as_root python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r.get("target") == target:
        r["installed_at"] = "2000-01-01 00:00:00"
json.dump(d, open(mp, "w"), indent=2)
EOF
    echo "V2" > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio" 1
    ')"
    assert_eq "0" "$rc" "#110: force refresh succeeds"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#110: force refresh preserves co-owners"
    bp2="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    if [ -n "$bp2" ] && [ "$bp2" != "$bp1" ] && [ -f "$bp2" ]; then ok; else fail "#110: force refresh records a new backup path ($bp2)"; fi
    assert_eq "V2" "$(cat "$bp2" 2> /dev/null || true)" "#110: force refresh baseline backup holds V2"
    assert_eq "2" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#110: force refresh keeps both backups on disk"
    if [ "$(manifest_record_field "$sandbox" "$target" "installed_at")" != "2000-01-01 00:00:00" ]; then ok; else fail "#110: force refresh updates installed_at"; fi

    echo "V3" > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "graphics" 1
    ')"
    assert_eq "0" "$rc" "#110: force refresh by non-owner succeeds"
    assert_eq '["audio", "power", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#110: force refresh by non-owner appends caller and preserves owners"
    bp3="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    if [ -n "$bp3" ] && [ "$bp3" != "$bp2" ] && [ "$(cat "$bp3" 2> /dev/null || true)" = "V3" ]; then ok; else fail "#110: force refresh by non-owner updates baseline to V3"; fi
    assert_eq "3" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#110: force refresh by non-owner keeps three backups"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "#110: force refresh leaves no temp files"

    # legacy record force refresh retains legacy representation, refreshes baseline
    make_sandbox sandbox
    target="$sandbox/etc/legacy.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-LEGACY" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "was_existing": False,
    "installed_at": "2024-01-01 00:00:00", "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/legacy.conf" "audio" 1
    ')"
    assert_eq "0" "$rc" "#110: legacy force refresh succeeds"
    assert_eq 'null|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#110: legacy force refresh retains legacy components and refreshes was_existing"
    assert_eq "<absent>" "$(manifest_record_field "$sandbox" "$target" "components")" "#110: legacy force refresh keeps components absent"
    local legacy_bp
    legacy_bp="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    if [ -n "$legacy_bp" ] && [ -f "$legacy_bp" ] && [ "$(cat "$legacy_bp")" = "CUSTOM-LEGACY" ]; then ok; else fail "#110: legacy force refresh records backup of current file"; fi
    if [ "$(manifest_record_field "$sandbox" "$target" "installed_at")" != "2024-01-01 00:00:00" ]; then ok; else fail "#110: legacy force refresh updates installed_at"; fi

    # force on an untracked target creates a fresh components-bearing record
    make_sandbox sandbox
    target="$sandbox/etc/fresh.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "FRESH" > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/fresh.conf" "demo" 1
    ')"
    assert_eq "0" "$rc" "#110: force on untracked target succeeds"
    assert_eq '["demo"]|demo|True' "$(manifest_shared_summary "$sandbox" "$target")" "#110: force on untracked writes components [demo]"
    assert_eq "$target" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#110: force on untracked mints canonical key"
    local fresh_bp
    fresh_bp="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    if [ -n "$fresh_bp" ] && [ -f "$fresh_bp" ] && [ "$(cat "$fresh_bp")" = "FRESH" ]; then ok; else fail "#110: force on untracked backs up current file"; fi
}

# ---------------------------------------------------------------------------
# 111. register_dependency_if_tracked contract: tracked rc0 merge,
#      already-owner rc0 no-op skip, usage rc4, write failure rc3,
#      untracked rc1 no record, vanish-in-window rc1 (require-existing
#      rc3), matching malformed/non-dict rc2, unrelated malformed
#      preserved, tracked-but-missing file pure manifest merge, dry-run
#      preview semantics (tracked 0/untracked 1/corrupt 2, no mutation),
#      and direct require-existing absent-manifest rc3 with no file
# ---------------------------------------------------------------------------
test_register_dependency_if_tracked_matrix() {
    local sandbox manifest target rc baseline_bp bad
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM" > "$target"
    baseline_bp="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#111: helper tracked setup has one record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "#111: tracked registration returns rc0"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: tracked registration appends co-owner"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#111: tracked registration keeps one record"
    assert_eq "CUSTOM" "$(cat "$target")" "#111: tracked registration leaves file content unchanged"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: tracked registration creates no backup"
    assert_eq "$baseline_bp" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#111: tracked registration preserves baseline backup_path"

    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "audio"
    ')"
    assert_eq "0" "$rc" "#111: already-owner registration returns rc0"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: already-owner adds no duplicate"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: already-owner registration is a no-op byte-identical skip"

    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" ""
    ')"
    assert_eq "4" "$rc" "#111: empty component returns rc4"
    assert_contains "Usage: register_dependency_if_tracked" "$(cat "$sandbox/out.txt")" "#111: empty component logs usage"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: empty component leaves manifest unchanged"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "" "graphics"
    ')"
    assert_eq "4" "$rc" "#111: empty target returns rc4"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: empty target leaves manifest unchanged"

    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "python3" ]; then
    echo "Error: corrupt install manifest: simulated manifest write failure" >&2
    exit 1
fi
exec "$@"
EOF
    chmod +x "$sandbox/stub/sudo"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "power"
    ')"
    assert_eq "3" "$rc" "#111: tracked write failure returns rc3"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: write failure leaves owners unchanged"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: write failure leaves manifest byte-identical"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: write failure does not add a backup"
    assert_eq "1" "$(grep -c 'simulated manifest write failure' "$sandbox/out.txt")" "#111: write failure logs the writer error once"
    assert_eq "0" "$(grep -c 'Failed to register component' "$sandbox/out.txt" || true)" "#111: helper adds no duplicate log line"

    echo "CUSTOM-USER" > "$sandbox/etc/user.conf"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/user.conf" "graphics" "0" "" "0" "1"
    ')"
    assert_eq "3" "$rc" "#111: direct require-existing untracked returns rc3"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: direct require-existing untracked preserves manifest"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#111: direct require-existing untracked adds no record"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/user.conf")" "#111: direct require-existing untracked creates no target record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "power" "0" "" "0" "1"
    ')"
    assert_eq "0" "$rc" "#111: direct require-existing tracked returns rc0"
    assert_eq '["audio", "graphics", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: direct require-existing tracked merges co-owner"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#111: direct require-existing tracked keeps one record"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "graphics" "0" "" "0" "1"
    ')"
    assert_eq "3" "$rc" "#111: require-existing on absent manifest returns rc3"
    if [ ! -f "$manifest" ]; then ok; else fail "#111: require-existing on absent manifest creates no manifest"; fi

    # vanish-in-window: stub removes the record before the real writer runs
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM" > "$target"
    as_root chmod 666 "$manifest"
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
    assert_eq "1" "$rc" "#111: vanish-in-window returns rc1"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#111: vanish-in-window creates no new record"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#111: vanish-in-window record count stays 0"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: vanish-in-window creates no new backup"
    assert_eq "CUSTOM" "$(cat "$target")" "#111: vanish-in-window leaves file content unchanged"
    assert_contains "require-existing" "$(cat "$sandbox/out.txt")" "#111: vanish-in-window logs the require-existing refusal"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "1" "$rc" "#111: untracked target returns rc1"
    assert_eq "CUSTOM-USER" "$(cat "$target")" "#111: untracked target file untouched"
    if [ ! -f "$manifest" ]; then ok; else fail "#111: untracked target creates no manifest"; fi

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        set -e
        rc=0
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics" || rc=$?
        echo "survived-$rc"
    ')"
    assert_eq "0" "$rc" "#111: set -e caller capture survives untracked no-op"
    assert_contains "survived-1" "$(cat "$sandbox/out.txt")" "#111: set -e caller captures rc1"

    for bad in '"power"' '[""]'; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/shared.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOMIZED" > "$target"
        printf '{"version":"2.0","records":[{"target":"%s","component":"audio","components":%s,"was_existing":true,"backup_path":""}],"services":[],"groups":[]}' "$target" "$bad" > "$manifest"
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            register_dependency_if_tracked "$2/etc/shared.conf" "power"
        ')"
        assert_eq "2" "$rc" "#111: matching malformed components $bad returns rc2"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: matching malformed components $bad preserves manifest"
        assert_eq "1" "$(manifest_record_count "$sandbox")" "#111: matching malformed components $bad keeps record count"
        assert_eq "0" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: matching malformed components $bad creates no backup"
    done

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    as_root python3 - "$manifest" "$sandbox/etc/unrelated.conf" << 'EOF'
import json, sys
mp, unrelated = sys.argv[1:3]
d = json.load(open(mp))
d["records"].append({"target": unrelated, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    echo "CUSTOM" > "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "#111: unrelated malformed components does not block registration"
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: unrelated malformed registration appends owner"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#111: unrelated malformed registration keeps record count"
    assert_eq "CUSTOM" "$(cat "$target")" "#111: unrelated malformed registration leaves file unchanged"
    assert_eq '"power"|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/unrelated.conf")" "#111: unrelated malformed record preserved"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    baseline_bp="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    rm "$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "#111: tracked-but-missing registration returns rc0"
    if [ ! -e "$target" ]; then ok; else fail "#111: tracked-but-missing registration does not recreate target"; fi
    assert_eq '["audio", "graphics"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: tracked-but-missing appends owner, preserves baseline"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: tracked-but-missing creates no backup"
    assert_eq "$baseline_bp" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#111: tracked-but-missing preserves baseline backup_path"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
d = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": ""},
    123,
], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "2" "$rc" "#111: non-object record returns rc2"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: non-object record preserves manifest"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM" > "$target"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "#111: dry-run tracked returns rc0 preview"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: dry-run tracked leaves manifest byte-identical"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#111: dry-run tracked does not add owner"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: dry-run tracked creates no backup"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/other.conf" "graphics"
    ')"
    assert_eq "1" "$rc" "#111: dry-run untracked returns rc1"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: dry-run untracked leaves manifest byte-identical"

    as_root python3 - "$manifest" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"][0]["components"] = "graphics"
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
    ')"
    assert_eq "2" "$rc" "#111: dry-run corrupt-for-target returns rc2"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#111: dry-run corrupt-for-target leaves manifest byte-identical"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#111: dry-run corrupt-for-target creates no backup"
}

# ---------------------------------------------------------------------------
# 112. manifest_has_service presence query: matching name+component rc0,
#      absent/no match/other component rc1, corrupt/unreadable/non-list
#      services/non-object records rc2, non-dict service siblings skipped
#      and tolerated, read-only byte-preserving, dry-run warns downgraded
# ---------------------------------------------------------------------------
test_manifest_has_service_presence() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "#112: absent manifest has no service record (rc1)"

    printf '{"version":"2.0","records":[],"services":[],"groups":[]}' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "#112: untracked service is absent (rc1)"

    printf '{"version":"2.0","records":[],"services":[{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}],"groups":[]}' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "0" "$rc" "#112: matching name+component found (rc0)"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#112: query leaves manifest byte-identical"

    printf '{"version":"2.0","records":[],"services":[{"name":"demo.service","component":"graphics","was_enabled":false,"was_active":false}],"groups":[]}' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "#112: same name with different component is absent (rc1)"

    printf '{"version":"2.0","records":[],"services":["legacy",{"name":"demo.service","component":"demo"}],"groups":[]}' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "0" "$rc" "#112: non-dict service sibling skipped, matching dict found (rc0)"

    printf '{"version":"2.0","records":[],"services":["legacy"],"groups":[]}' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "#112: non-dict service entries alone tolerated as absent (rc1)"

    printf '{"version":"2.0","records":["junk"],"services":[{"name":"demo.service","component":"demo","was_enabled":false,"was_active":false}],"groups":[]}' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "2" "$rc" "#112: non-object record globally corrupts presence query (rc2)"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "#112: non-object record reported by manifest_has_service"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#112: corrupt query leaves manifest unchanged"

    printf '{invalid json\n' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "2" "$rc" "#112: corrupt JSON is distinct from absent (rc2)"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "#112: corrupt JSON reported on stderr"

    printf '{"version":"2.0","records":[],"services":{},"groups":[]}' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "2" "$rc" "#112: non-list services is corrupt (rc2)"

    printf '[]\n' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "2" "$rc" "#112: non-object top level is corrupt (rc2)"

    printf '#!/usr/bin/env bash\nexit 3\n' > "$sandbox/stub/python3"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$sandbox/stub/sudo"
    chmod +x "$sandbox/stub/python3" "$sandbox/stub/sudo"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "2" "$rc" "#112: python rc3 unreadable maps to rc2"
    assert_contains "Unreadable install manifest" "$(cat "$sandbox/out.txt")" "#112: unreadable manifest reported as permission problem"

    printf '{invalid json\n' > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_has_service "demo.service" "demo"
    ')"
    assert_eq "2" "$rc" "#112: dry-run corrupt manifest still returns rc2"
    assert_contains "dry-run preview only" "$(cat "$sandbox/out.txt")" "#112: dry-run corrupt warning is downgraded"
}

# ---------------------------------------------------------------------------
# 113. service/group writers globally validate record components shape:
#      malformed components anywhere (or non-object records) abort both
#      writers rc1 byte-preserving; a valid manifest with an unrelated
#      malformed dict lacking components still records service and group
# ---------------------------------------------------------------------------
test_service_group_global_components_validation() {
    local sandbox manifest rc bad
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_systemctl_state_stub "$sandbox"

    for bad in '"power"' '[""]'; do
        printf '{"version":"2.0","records":[{"target":"%s/etc/demo.conf","component":"audio","components":%s,"was_existing":true,"backup_path":""}],"services":[],"groups":[]}' "$sandbox" "$bad" > "$manifest"
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            manifest_add_service "demo.service" "demo"
        ')"
        assert_eq "1" "$rc" "#113: manifest_add_service aborts on malformed components $bad"
        assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "#113: service writer reports malformed components $bad"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#113: service writer preserves manifest on malformed components $bad"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export PATH="$2/stub:$PATH"
            source "$1/lib/backup.sh"
            manifest_add_group "plugdev" "testuser" "demo" "0"
        ')"
        assert_eq "1" "$rc" "#113: manifest_add_group aborts on malformed components $bad"
        assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "#113: group writer reports malformed components $bad"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#113: group writer preserves manifest on malformed components $bad"
    done

    printf '{"version":"2.0","records":["bogus"],"services":[],"groups":[]}' > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "#113: manifest_add_service aborts on non-object record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#113: service writer preserves manifest on non-object record"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo" "0"
    ')"
    assert_eq "1" "$rc" "#113: manifest_add_group aborts on non-object record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#113: group writer preserves manifest on non-object record"

    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/demo.conf", "component": "audio",
     "components": ["audio"], "was_existing": True, "backup_path": ""},
    {"target": 123, "component": "other", "was_existing": True},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []},
          open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "0" "$rc" "#113: valid manifest still records the service"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("services", [])))' "$manifest")" "#113: service record written"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo" "0"
    ')"
    assert_eq "0" "$rc" "#113: valid manifest still records the group"
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("groups", [])))' "$manifest")" "#113: group record written"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/demo.conf")" "#113: valid components-bearing record preserved"
    assert_eq "123" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][1]["target"])' "$manifest")" "#113: unrelated malformed dict preserved by service/group writers"
    assert_eq "False False" "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["services"][0]; print(s["was_enabled"], s["was_active"])' "$manifest")" "#113: service writer recorded captured boolean state"
}

# ---------------------------------------------------------------------------
# 114. scoped components validation for the file writer: an unrelated
#      malformed record (including no-target/123-target dicts) is tolerated
#      by readers and preserved verbatim by innocent writes; a matching
#      malformed target or duplicate good+malformed target pair refuses
#      byte-identically while innocent writes in the same manifest succeed
# ---------------------------------------------------------------------------
test_writer_scoped_validation_preservation() {
    local sandbox manifest target rc order preserved expected
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL-A" > "$sandbox/etc/shared.conf"
    echo "ORIGINAL-F" > "$sandbox/etc/fresh.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/unrelated.conf", "component": "audio",
     "components": "power", "was_existing": True, "backup_path": ""},
    {"target": f"{sb}/etc/shared.conf", "component": "audio",
     "components": ["audio"], "was_existing": True, "backup_path": ""},
    {"target": 123, "component": "other", "was_existing": True},
    {"component": "audio", "components": "power",
     "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records,
           "services": ["bogus"], "groups": [123]}, open(mp, "w"), indent=2)
EOF
    expected="$(
        python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
d = json.load(open(mp))
recs = d.get("records", [])
proj = {
    "unrelated": [r for r in recs if isinstance(r, dict) and r.get("target") == f"{sb}/etc/unrelated.conf"],
    "no_target": [r for r in recs if isinstance(r, dict) and "target" not in r],
    "int_target": [r for r in recs if isinstance(r, dict) and r.get("target") == 123],
    "services": d.get("services"),
    "groups": d.get("groups"),
}
print(json.dumps(proj, sort_keys=True))
EOF
    )"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/innocent.conf"
    ')"
    assert_eq "1" "$rc" "#114: innocent untracked target is absent despite unrelated malformed components"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/shared.conf"
    ')"
    assert_eq "0" "$rc" "#114: tracked innocent target found despite unrelated malformed components"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/added.conf" "demo" "0" "" "0"
    ')"
    assert_eq "0" "$rc" "#114: file writer adds innocent target despite unrelated malformed components"
    assert_eq '["demo"]|demo|False' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/added.conf")" "#114: innocent untracked target recorded"
    assert_eq "5" "$(manifest_record_count "$sandbox")" "#114: record count after innocent add"
    preserved="$(
        python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
d = json.load(open(mp))
recs = d.get("records", [])
proj = {
    "unrelated": [r for r in recs if isinstance(r, dict) and r.get("target") == f"{sb}/etc/unrelated.conf"],
    "no_target": [r for r in recs if isinstance(r, dict) and "target" not in r],
    "int_target": [r for r in recs if isinstance(r, dict) and r.get("target") == 123],
    "services": d.get("services"),
    "groups": d.get("groups"),
}
print(json.dumps(proj, sort_keys=True))
EOF
    )"
    assert_eq "$expected" "$preserved" "#114: unrelated malformed records/services/groups preserved after innocent add"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    ')"
    assert_eq "0" "$rc" "#114: aware install on innocent tracked target succeeds"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#114: matching target gets co-owner appended"
    assert_eq "5" "$(manifest_record_count "$sandbox")" "#114: record count unchanged after co-owner install"
    preserved="$(
        python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
d = json.load(open(mp))
recs = d.get("records", [])
proj = {
    "unrelated": [r for r in recs if isinstance(r, dict) and r.get("target") == f"{sb}/etc/unrelated.conf"],
    "no_target": [r for r in recs if isinstance(r, dict) and "target" not in r],
    "int_target": [r for r in recs if isinstance(r, dict) and r.get("target") == 123],
    "services": d.get("services"),
    "groups": d.get("groups"),
}
print(json.dumps(proj, sort_keys=True))
EOF
    )"
    assert_eq "$expected" "$preserved" "#114: unrelated malformed preserved after innocent co-owner write"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/fresh.conf" "demo"
    ')"
    assert_eq "0" "$rc" "#114: aware install for innocent untracked target succeeds"
    assert_eq '["demo"]|demo|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/fresh.conf")" "#114: innocent untracked target recorded by aware install"
    assert_eq "6" "$(manifest_record_count "$sandbox")" "#114: record count after aware untracked install"
    preserved="$(
        python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
d = json.load(open(mp))
recs = d.get("records", [])
proj = {
    "unrelated": [r for r in recs if isinstance(r, dict) and r.get("target") == f"{sb}/etc/unrelated.conf"],
    "no_target": [r for r in recs if isinstance(r, dict) and "target" not in r],
    "int_target": [r for r in recs if isinstance(r, dict) and r.get("target") == 123],
    "services": d.get("services"),
    "groups": d.get("groups"),
}
print(json.dumps(proj, sort_keys=True))
EOF
    )"
    assert_eq "$expected" "$preserved" "#114: unrelated malformed preserved after aware untracked install"

    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOMIZED" > "$sandbox/etc/shared.conf"
    printf '{"version":"2.0","records":[{"target":"%s/etc/shared.conf","component":"audio","components":"power","was_existing":true,"backup_path":""}],"services":[],"groups":[]}' "$sandbox" > "$manifest"
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "power" "0" "" "0"
    ')"
    assert_eq "1" "$rc" "#114: matching malformed components writer refuses rc1"
    assert_contains "is malformed; refusing to overwrite" "$(cat "$sandbox/out.txt")" "#114: matching malformed refusal reports malformed match"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#114: matching malformed refusal preserves manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "#114: aware install aborts on matching malformed components (rc=$rc)"; fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#114: aware abort preserves manifest"
    assert_eq "0" "$(find "$sandbox/backups" \( -type f -o -type l \) 2> /dev/null | wc -l)" "#114: aware abort creates no backup"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/shared.conf" "power"
    ')"
    assert_eq "2" "$rc" "#114: helper returns rc2 on matching malformed components"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#114: helper refusal preserves manifest"

    for order in good-first malformed-first; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/shared.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOMIZED" > "$target"
        python3 - "$manifest" "$target" "$order" << 'EOF'
import json, sys
mp, shared, order = sys.argv[1:4]
good = {"target": shared, "component": "audio", "components": ["audio"],
        "was_existing": True, "backup_path": ""}
bad = {"target": shared, "component": "audio", "components": "power",
       "was_existing": True, "backup_path": ""}
records = [good, bad] if order == "good-first" else [bad, good]
json.dump({"version": "2.0", "records": records, "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_has_target "$2/etc/shared.conf"
        ')"
        assert_eq "2" "$rc" "#114: duplicate good+malformed ($order) manifest_has_target is corrupt"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/shared.conf" "power" "0" "" "0"
        ')"
        assert_eq "1" "$rc" "#114: duplicate good+malformed ($order) writer refuses"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#114: duplicate good+malformed ($order) writer preserves manifest"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            register_dependency_if_tracked "$2/etc/shared.conf" "power"
        ')"
        assert_eq "2" "$rc" "#114: duplicate good+malformed ($order) helper returns rc2"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#114: duplicate good+malformed ($order) helper preserves manifest"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/innocent.conf" "demo" "0" "" "0"
        ')"
        assert_eq "0" "$rc" "#114: duplicate good+malformed ($order) innocent writer succeeds"
        assert_eq "3" "$(manifest_record_count "$sandbox")" "#114: duplicate good+malformed ($order) record count after innocent add"
        local state
        state="$(
            python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, shared = sys.argv[1:3]
d = json.load(open(mp))
recs = [r for r in d["records"] if isinstance(r, dict) and r.get("target") == shared]
print(len(d["records"]), len(recs), json.dumps([r.get("components") for r in recs]))
EOF
        )"
        if [ "$order" = "good-first" ]; then
            assert_eq '3 2 [["audio"], "power"]' "$state" "#114: good-first duplicate records preserved verbatim after innocent add"
        else
            assert_eq '3 2 ["power", ["audio"]]' "$state" "#114: malformed-first duplicate records preserved verbatim after innocent add"
        fi
    done
}

# ---------------------------------------------------------------------------
# 115. legacy writer shapes: duplicate owner lists normalize on merge,
#      empty-caller explicit merge retains legacy byte-identically, new
#      owner materializes explicit components preserving baseline, [] shape
#      normalizes to absent, canonical alias merge pins target/_canonical_key
# ---------------------------------------------------------------------------
test_writer_legacy_shapes_dedup_and_alias() {
    local sandbox manifest rc target
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    ln -s "$sandbox/etc" "$sandbox/alias"
    echo "CUSTOM" > "$sandbox/etc/shared.conf"
    local dup_target="$sandbox/etc/dup.conf"
    local legacy_target="$sandbox/etc/legacy.conf"
    local empty_target="$sandbox/etc/empty.conf"
    local alias_target="$sandbox/alias/shared.conf"
    local real_target="$sandbox/etc/shared.conf"
    local legacy2_target="$sandbox/etc/legacy2.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
records = [
    {"target": f"{sb}/etc/dup.conf", "component": "audio",
     "components": ["audio", "audio", "power", "audio"],
     "was_existing": True, "installed_at": "2024-01-01 00:00:00",
     "backup_path": ""},
    {"target": f"{sb}/etc/legacy.conf", "component": "audio",
     "was_existing": False, "installed_at": "2024-01-01 00:00:00",
     "backup_path": ""},
    {"target": f"{sb}/etc/empty.conf", "component": "audio", "components": [],
     "was_existing": True, "installed_at": "2024-01-01 00:00:00",
     "backup_path": ""},
    {"target": f"{sb}/alias/shared.conf", "component": "audio",
     "components": ["audio"], "was_existing": True,
     "installed_at": "2024-01-01 00:00:00", "backup_path": "/old/backup"},
    {"target": f"{sb}/etc/legacy2.conf", "component": "audio",
     "was_existing": True, "installed_at": "2024-01-01 00:00:00",
     "backup_path": "/old/backup2"},
]
json.dump({"version": "2.0", "records": records, "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/dup.conf" "audio" "1" "" "0"
    ')"
    assert_eq "0" "$rc" "#115: duplicate-owner merge succeeds"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$dup_target")" "#115: duplicate owners normalized on rewrite"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$dup_target" "installed_at")" "#115: dedup rewrite preserves baseline installed_at"

    cp "$manifest" "$sandbox/manifest.before"
    local inode_before inode_after
    inode_before="$(stat -c '%i' "$manifest")"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/legacy.conf" "" "0" "" "0"
    ')"
    assert_eq "0" "$rc" "#115: empty-caller explicit merge succeeds"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$legacy_target")" "#115: empty-caller merge retains legacy representation"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#115: empty-caller merge skip leaves manifest byte-identical"
    inode_after="$(stat -c '%i' "$manifest")"
    assert_eq "$inode_before" "$inode_after" "#115: empty-caller merge skip does not replace manifest"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/legacy.conf" "power" "0" "" "0"
    ')"
    assert_eq "0" "$rc" "#115: legacy record accepts new co-owner"
    assert_eq '["audio", "power"]|audio|False' "$(manifest_shared_summary "$sandbox" "$legacy_target")" "#115: legacy co-owner materializes explicit list"
    assert_eq "$legacy_target" "$(manifest_record_field "$sandbox" "$legacy_target" "_canonical_key")" "#115: legacy co-owner append pins canonical key"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$legacy_target" "installed_at")" "#115: legacy co-owner append preserves installed_at"
    assert_eq "" "$(manifest_record_field "$sandbox" "$legacy_target" "backup_path")" "#115: legacy co-owner append preserves backup_path"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/empty.conf" "audio" "1" "" "0"
    ')"
    assert_eq "0" "$rc" "#115: empty components explicit merge succeeds"
    assert_eq 'null|audio|True' "$(manifest_shared_summary "$sandbox" "$empty_target")" "#115: components=[] normalizes to absent on merge"
    assert_eq "<absent>" "$(manifest_record_field "$sandbox" "$empty_target" "components")" "#115: components key absent after [] normalization"
    assert_eq "<absent>" "$(manifest_record_field "$sandbox" "$empty_target" "_canonical_key")" "#115: ownership-neutral [] normalization does not mint baseline"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/shared.conf" "power" "1" "/new/backup" "0"
    ')"
    assert_eq "0" "$rc" "#115: canonical alias merge succeeds"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$real_target")" "#115: alias merge appends owner on matched record"
    assert_eq "$real_target" "$(manifest_record_field "$sandbox" "$real_target" "_canonical_key")" "#115: alias merge pins live canonical key"
    assert_eq "/old/backup" "$(manifest_record_field "$sandbox" "$real_target" "backup_path")" "#115: alias merge preserves baseline backup_path"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$real_target" "installed_at")" "#115: alias merge preserves baseline installed_at"
    assert_eq "0" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(1 for r in d.get("records",[]) if isinstance(r,dict) and r.get("target")==sys.argv[2]))' "$manifest" "$alias_target")" "#115: alias spelling replaced by pinned target"
    assert_eq "5" "$(manifest_record_count "$sandbox")" "#115: alias merge keeps record count"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/legacy2.conf" "audio" "0" ""
    ')"
    assert_eq "0" "$rc" "#115: omitted-mode 4-arg rewrite of legacy record succeeds"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$legacy2_target")" "#115: omitted-mode rewrite retains legacy components absent"
    assert_eq "$legacy2_target" "$(manifest_record_field "$sandbox" "$legacy2_target" "_canonical_key")" "#115: omitted-mode rewrite mints canonical key"
    assert_eq "" "$(manifest_record_field "$sandbox" "$legacy2_target" "backup_path")" "#115: omitted-mode rewrite updates backup_path"
}

# ---------------------------------------------------------------------------
# 116. duplicate valid records for one target (same spelling or alias pair)
#      are corrupt state: readers rc2, writer modes refuse rc1
#      byte-identically without dedup/collapse, helper rc2, validate rc2;
#      an unrelated innocent write still succeeds and preserves both
# ---------------------------------------------------------------------------
test_duplicate_valid_records_refusal() {
    local sandbox manifest target rc variant
    for variant in same alias; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/shared.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        if [ "$variant" = "alias" ]; then
            ln -s "$sandbox/etc" "$sandbox/alias"
        fi
        python3 - "$manifest" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, sb, variant = sys.argv[1:4]
first = {"target": f"{sb}/etc/shared.conf", "component": "audio",
         "components": ["audio"], "was_existing": True,
         "backup_path": f"{sb}/backups/first/shared.conf"}
second_target = (f"{sb}/alias/shared.conf" if variant == "alias"
                 else f"{sb}/etc/shared.conf")
second = {"target": second_target, "component": "power",
          "components": ["power"], "was_existing": True,
          "backup_path": f"{sb}/backups/second/shared.conf"}
json.dump({"version": "2.0", "records": [first, second], "services": [],
           "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_has_target "$2/etc/shared.conf"
        ')"
        assert_eq "2" "$rc" "#116: duplicate valid records ($variant) manifest_has_target rc2"
        assert_contains "duplicate valid records" "$(cat "$sandbox/out.txt")" "#116: duplicate valid records ($variant) reader reports duplicate"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_recorded_backup "$2/etc/shared.conf"
        ')"
        assert_eq "2" "$rc" "#116: duplicate valid records ($variant) manifest_recorded_backup rc2"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/shared.conf" "graphics" "1" "" "0"
        ')"
        assert_eq "1" "$rc" "#116: duplicate valid records ($variant) merge writer refuses rc1"
        assert_contains "duplicate valid records" "$(cat "$sandbox/out.txt")" "#116: duplicate valid records ($variant) writer reports duplicate"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#116: duplicate valid records ($variant) merge refusal byte-identical"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/shared.conf" "graphics" "1" "" "1"
        ')"
        assert_eq "1" "$rc" "#116: duplicate valid records ($variant) refresh writer refuses rc1"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#116: duplicate valid records ($variant) refresh refusal byte-identical"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/shared.conf" "graphics" "1" ""
        ')"
        assert_eq "1" "$rc" "#116: duplicate valid records ($variant) legacy 4-arg writer refuses rc1"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#116: duplicate valid records ($variant) legacy refusal byte-identical"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            register_dependency_if_tracked "$2/etc/shared.conf" "graphics"
        ')"
        assert_eq "2" "$rc" "#116: duplicate valid records ($variant) helper returns rc2"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#116: duplicate valid records ($variant) helper preserves manifest"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_validate
        ')"
        assert_eq "2" "$rc" "#116: duplicate valid records ($variant) validate rc2"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#116: duplicate valid records ($variant) validate leaves manifest unchanged"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "#116: duplicate valid records ($variant) not deduplicated by refusals"

        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            manifest_add_entry "$2/etc/innocent.conf" "demo" "0" "" "0"
        ')"
        assert_eq "0" "$rc" "#116: duplicate valid records ($variant) unrelated writer succeeds"
        assert_eq "3" "$(manifest_record_count "$sandbox")" "#116: duplicate valid records ($variant) unrelated add keeps both duplicates"
        local state
        state="$(
            python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
d = json.load(open(mp))
recs = [r for r in d["records"] if isinstance(r, dict)
        and r.get("target") in (target, mp.split("/manifest/")[0] + "/alias/shared.conf")]
print(len(recs), json.dumps([r.get("component") for r in recs]),
      json.dumps([r.get("components") for r in recs]),
      json.dumps([r.get("backup_path") for r in recs]))
EOF
        )"
        if [ "$variant" = "same" ]; then
            assert_eq "2 [\"audio\", \"power\"] [[\"audio\"], [\"power\"]] [\"$sandbox/backups/first/shared.conf\", \"$sandbox/backups/second/shared.conf\"]" "$state" "#116: same-spelling duplicate records preserved verbatim"
        else
            assert_eq "2 [\"audio\", \"power\"] [[\"audio\"], [\"power\"]] [\"$sandbox/backups/first/shared.conf\", \"$sandbox/backups/second/shared.conf\"]" "$state" "#116: alias duplicate records preserved verbatim"
        fi
    done
}

# ---------------------------------------------------------------------------
# 117. Service/group writer global ownership preflight: a manifest with a
#      valid matching record AND an unrelated malformed components record
#      must abort rc1 byte-preserving BEFORE the first-wins probe returns 0
#      and before any live systemctl/id query runs.
# ---------------------------------------------------------------------------
test_service_group_global_preflight_before_queries() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest" "$sandbox/stub"
    install_systemctl_state_stub "$sandbox"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
json.dump({
    "version": "2.0",
    "records": [{"target": f"{sb}/etc/unrelated.conf", "component": "audio",
                 "components": "power", "was_existing": True, "backup_path": ""}],
    "services": [{"name": "demo.service", "component": "demo",
                  "was_enabled": False, "was_active": False}],
    "groups": [{"group": "plugdev", "user": "testuser",
                "component": "demo", "was_member": False}],
}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    : > "$sandbox/stub/calls.log"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        export STUB_SYSTEMCTL_LOG="$2/stub/calls.log"
        source "$1/lib/backup.sh"
        manifest_add_service "demo.service" "demo"
    ')"
    assert_eq "1" "$rc" "#117: add_service refuses rc1 even with a valid matching service record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#117: add_service preserves the manifest"
    if ! grep -qE '^(is-enabled|is-active|cat)( |$)' "$sandbox/stub/calls.log" 2> /dev/null; then ok; else fail "#117: add_service performs no live systemctl query before the preflight abort"; fi

    : > "$sandbox/stub/calls.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_group "plugdev" "testuser" "demo" "0"
    ')"
    assert_eq "1" "$rc" "#117: add_group refuses rc1 even with a valid matching group record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#117: add_group preserves the manifest"
    if [ ! -s "$sandbox/stub/calls.log" ]; then ok; else fail "#117: add_group performs no live queries before the preflight abort"; fi
}

# ---------------------------------------------------------------------------
# Shared-ownership rollback / legacy materialization test helpers (#118+)
# ---------------------------------------------------------------------------
manifest_entry_count() {
    # $1=sandbox $2=entry list key (records|services|groups)
    python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get(sys.argv[2], [])))' \
        "$1/manifest/install-manifest.json" "$2"
}

canonical_target_key() {
    python3 -c 'import os,sys
s = sys.argv[1].rstrip("/") or "/"
base = os.path.basename(s)
print(os.path.normpath(os.path.join(os.path.realpath(os.path.dirname(s) or "."), base)))' "$1"
}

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
    # [$7=evidence_mode: record|service|group, default record]. Writes the
    # current shared file, a manual ORIGINAL backup when was_existing is
    # true, and a hand-written legacy manifest (no "components" key).
    local sandbox="$1" kind="$2" owner="$3" was_existing="$4"
    local evidence_comp="${5:-}" evidence_target="${6:-}" evidence_mode="${7:-record}"
    local target backup_path backup_record
    target="$(legacy_shared_target_path "$sandbox" "$kind")"
    backup_path="$(legacy_shared_backup_path "$sandbox" "$kind")"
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

run_legacy_shared_rollback() {
    # $1=sandbox $2=component $3=outfile [$4=dry-run flag 1/0]; echoes rc.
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

# Shared-ownership scenario helper: install $2 then $3 as co-owners of the
# same target (mode $1: "existing" restores ORIGINAL at the end, "new"
# removes the created file), then roll back $4 then $5, asserting the file
# content and the manifest owners list at every stage.
run_shared_scenario() {
    local mode="$1" first="$2" second="$3" un_first="$4" un_second="$5"
    local slug="${mode}-${first}-${second}-${un_first}-${un_second}"
    local sandbox target was_existing="False" remaining rc
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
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

    assert_eq "[\"$first\", \"$second\"]|$first|$was_existing" "$(manifest_shared_summary "$sandbox" "$target")" "shared ($slug): owners after both installs"
    local backup_count=0
    if [ "$mode" = "existing" ]; then
        backup_count=1
    fi
    assert_eq "$backup_count" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "shared ($slug): baseline backup count after both installs"
    assert_eq "CUSTOM-$second" "$(cat "$target")" "shared ($slug): content after both installs"

    remaining="$second"
    if [ "$un_first" = "$second" ]; then
        remaining="$first"
    fi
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

# ---------------------------------------------------------------------------
# 118. shared existing file: all four install-order x uninstall-order
#      permutations keep the file until the last owner restores ORIGINAL
# ---------------------------------------------------------------------------
test_rollback_shared_existing_matrix() {
    run_shared_scenario "existing" "audio" "power" "audio" "power"
    run_shared_scenario "existing" "audio" "power" "power" "audio"
    run_shared_scenario "existing" "power" "audio" "power" "audio"
    run_shared_scenario "existing" "power" "audio" "audio" "power"
}

# ---------------------------------------------------------------------------
# 119. shared newly-created file: first owner release keeps the file, last
#      owner removes it (four order permutations)
# ---------------------------------------------------------------------------
test_rollback_shared_new_file_first_last() {
    run_shared_scenario "new" "audio" "power" "power" "audio"
    run_shared_scenario "new" "power" "audio" "audio" "power"
    run_shared_scenario "new" "audio" "power" "audio" "power"
    run_shared_scenario "new" "power" "audio" "power" "audio"
}

# ---------------------------------------------------------------------------
# 120. same-component reinstall idempotency: single baseline backup, owners
#      unchanged (solo and as one of two co-owners), rollback still works
# ---------------------------------------------------------------------------
test_rollback_shared_same_component_idempotent() {
    local sandbox target i
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"

    for i in 1 2 3; do
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$2/etc/shared.conf" "audio"
        '
        printf 'CUSTOM-%s\n' "$i" > "$target"
    done

    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#120: solo reinstall keeps owners unchanged, no duplicate"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#120: solo reinstall keeps a single baseline backup"
    assert_eq "CUSTOM-3" "$(cat "$target")" "#120: solo reinstall leaves latest content in place"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "#120: solo reinstall rollback restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#120: solo reinstall rollback drops the record"

    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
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
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "CUSTOM-A2" > "$target"

    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#120: co-owner reinstall keeps owners unchanged"
    assert_eq "1" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#120: co-owner reinstall keeps a single baseline backup"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM-A2" "$(cat "$target")" "#120: co-owner reinstall keeps file after non-first owner rollback"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#120: co-owner reinstall records remaining owner"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "#120: co-owner reinstall last owner restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#120: co-owner reinstall drops record after last owner"
}

# ---------------------------------------------------------------------------
# 121. force refresh preserves co-owners (by an existing owner and by a new
#      owner), updates the baseline backup, and last-owner rollback restores
#      the refreshed baseline rather than the first-install original
# ---------------------------------------------------------------------------
test_rollback_shared_force_refresh_preserves_owners() {
    local sandbox target v2backup
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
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
    echo "V2" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio" 1
    '
    echo "CUSTOM-FINAL" > "$target"

    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#121: owner force refresh preserves co-owners"
    v2backup="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    assert_eq "V2" "$(cat "$v2backup" 2> /dev/null || true)" "#121: owner force refresh baseline backup holds V2"
    assert_eq "2" "$(find "$sandbox/backups" -name shared.conf 2> /dev/null | wc -l)" "#121: owner force refresh keeps both backups"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "CUSTOM-FINAL" "$(cat "$target")" "#121: file persists after first owner rollback"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#121: remaining owner recorded after rollback"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "V2" "$(cat "$target")" "#121: last owner restores the refreshed V2 baseline"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#121: record dropped after last owner"

    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "audio"
    '
    echo "V2" > "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power" 1
    '
    echo "CUSTOM-FINAL" > "$target"

    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#121: non-owner force refresh preserves existing owner and appends caller"
    v2backup="$(manifest_record_field "$sandbox" "$target" "backup_path")"
    assert_eq "V2" "$(cat "$v2backup" 2> /dev/null || true)" "#121: non-owner force refresh baseline backup holds V2"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "CUSTOM-FINAL" "$(cat "$target")" "#121: non-owner refusal keeps file after original owner rollback"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#121: non-owner force refresh leaves remaining owner power"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "V2" "$(cat "$target")" "#121: last owner restores V2 after non-owner force refresh"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#121: record dropped after non-owner force refresh rollback"
}

# ---------------------------------------------------------------------------
# 122. legacy manifest records (no "components"): non-owner rollback no-op,
#      owner restores/removes, a second component installing over a legacy
#      record gains co-ownership, and components=[] falls back to legacy
# ---------------------------------------------------------------------------
test_rollback_shared_legacy_manifest_controls() {
    local sandbox target rc
    make_sandbox sandbox
    target="$sandbox/etc/legacy.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/legacy.conf"
    echo "CUSTOM" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/legacy.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "was_existing": True,
    "installed_at": "2024-01-01 00:00:00", "backup_path": backup
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#122: legacy existing non-owner rollback is a no-op"
    assert_eq "CUSTOM" "$(cat "$target")" "#122: legacy existing non-owner keeps file"
    assert_eq "null|audio|True" "$(manifest_shared_summary "$sandbox" "$target")" "#122: legacy existing non-owner keeps record"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "#122: legacy existing owner rollback restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#122: legacy existing owner drops record"

    make_sandbox sandbox
    target="$sandbox/etc/legacy-new.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "power", "was_existing": False,
    "installed_at": "2024-01-01 00:00:00", "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#122: legacy new non-owner rollback is a no-op"
    assert_eq "CUSTOM" "$(cat "$target")" "#122: legacy new non-owner keeps file"
    assert_eq "null|power|False" "$(manifest_shared_summary "$sandbox" "$target")" "#122: legacy new non-owner keeps record"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    if [ ! -e "$target" ]; then ok; else fail "#122: legacy new owner rollback removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#122: legacy new owner drops record"

    make_sandbox sandbox
    target="$sandbox/etc/legacy-co.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/legacy-co.conf"
    echo "CUSTOM-A" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/legacy-co.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "was_existing": True,
    "installed_at": "2024-01-01 00:00:00", "backup_path": backup
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/legacy-co.conf" "power"
    '
    echo "CUSTOM-P" > "$target"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#122: legacy co-owner install materializes owners and keeps first owner"
    assert_eq "1" "$(find "$sandbox/backups" -name legacy-co.conf 2> /dev/null | wc -l)" "#122: legacy co-owner install creates no re-backup"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "CUSTOM-P" "$(cat "$target")" "#122: legacy co-owner first owner rollback keeps file"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#122: legacy co-owner first owner rollback leaves power"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "#122: legacy co-owner last owner restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#122: legacy co-owner last owner drops record"

    # components=[] is legacy-readable: non-owner no-op, owner restores.
    make_sandbox sandbox
    target="$sandbox/etc/empty-components.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/empty-components.conf"
    echo "CUSTOM" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/empty-components.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": [],
    "was_existing": True, "installed_at": "2024-01-01 00:00:00",
    "backup_path": backup
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#122: empty components non-owner rollback is a no-op"
    assert_eq "CUSTOM" "$(cat "$target")" "#122: empty components non-owner keeps file"
    assert_eq '[]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#122: empty components record kept as-is"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "#122: empty components legacy owner restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#122: empty components legacy owner drops record"
}

# ---------------------------------------------------------------------------
# 123. legacy WP materialization matrix: audio-first and power-first in
#      both new/existing modes, with record evidence; materialized release
#      preserves baseline fields and canonical key, last owner removes or
#      restores, and the materialization log names evidence/remedy
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_wp_dual() {
    local sandbox target evidence_target backup_path rc out
    local canonical

    # Audio-first, created file, power record evidence.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    out="$(cat "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP audio-first new rollback succeeds with materialization"
    assert_contains "MATERIALIZED CO-OWNER" "$out" "#123: WP audio-first new logs materialization"
    assert_contains "$target" "$out" "#123: WP audio-first new log names shared target"
    assert_contains "counterpart power" "$out" "#123: WP audio-first new log names counterpart power"
    assert_contains "$evidence_target" "$out" "#123: WP audio-first new log names evidence basis"
    assert_contains "Re-run the power installer to confirm ownership" "$out" "#123: WP audio-first new log states remedy"
    assert_contains "full uninstall needs no reconciliation" "$out" "#123: WP audio-first new log notes full uninstall exemption"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#123: WP audio-first new keeps file byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#123: WP audio-first new persists components [power]"
    assert_eq "" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#123: WP audio-first new preserves empty backup_path"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#123: WP audio-first new preserves installed_at"
    canonical="$(canonical_target_key "$target")"
    assert_eq "$canonical" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#123: WP audio-first new keeps canonical baseline on released record"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#123: WP audio-first new leaves power evidence record unchanged"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP audio-first new power rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#123: WP audio-first new no materialization on new-format record"
    if [ ! -e "$target" ]; then ok; else fail "#123: WP audio-first new last owner removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#123: WP audio-first new drops all records"

    # Audio-first, existing file, power record evidence.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "true" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    backup_path="$(legacy_shared_backup_path "$sandbox" "wp")"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP audio-first existing rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#123: WP audio-first existing logs materialization"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#123: WP audio-first existing keeps file byte-identical"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#123: WP audio-first existing persists components [power]"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#123: WP audio-first existing preserves backup_path"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#123: WP audio-first existing preserves installed_at"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP audio-first existing power rollback succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "#123: WP audio-first existing last owner restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#123: WP audio-first existing drops all records"

    # Power-first, existing file, audio record evidence.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "true" "audio" "$sandbox/etc/audio-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/audio-exclusive.conf"
    backup_path="$(legacy_shared_backup_path "$sandbox" "wp")"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    out="$(cat "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP power-first existing rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$out" "#123: WP power-first existing logs materialization"
    assert_contains "counterpart audio" "$out" "#123: WP power-first existing log names counterpart audio"
    assert_contains "$evidence_target" "$out" "#123: WP power-first existing log names audio evidence"
    assert_contains "Re-run the audio installer to confirm ownership" "$out" "#123: WP power-first existing log states audio remedy"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#123: WP power-first existing keeps file byte-identical"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#123: WP power-first existing persists components [audio]"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#123: WP power-first existing preserves backup_path"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP power-first existing audio rollback succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "#123: WP power-first existing last owner restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#123: WP power-first existing drops all records"

    # Power-first, created file, audio record evidence.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "false" "audio" "$sandbox/etc/audio-exclusive.conf" "record")"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP power-first new rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#123: WP power-first new logs materialization"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#123: WP power-first new keeps file byte-identical"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#123: WP power-first new persists components [audio]"
    assert_eq "2024-01-01 00:00:00" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#123: WP power-first new preserves installed_at"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#123: WP power-first new audio rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#123: WP power-first new last owner removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#123: WP power-first new drops all records"
}

# ---------------------------------------------------------------------------
# 124. legacy modprobe materialization matrix: power-first/new via graphics
#      GRUB-style evidence and graphics-first/existing via power WP evidence
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_modprobe_dual() {
    local sandbox target evidence_target backup_path rc
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "modprobe" "power" "false" "graphics" "$sandbox/etc/default/grub" "record")"
    evidence_target="$sandbox/etc/default/grub"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#124: modprobe power-first new rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#124: modprobe power-first new logs materialization"
    assert_contains "$target" "$(cat "$sandbox/out.txt")" "#124: modprobe power-first new log names shared target"
    assert_contains "counterpart graphics" "$(cat "$sandbox/out.txt")" "#124: modprobe power-first new log names counterpart graphics"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#124: modprobe power-first new log names GRUB evidence"
    assert_contains "Re-run the graphics installer to confirm ownership" "$(cat "$sandbox/out.txt")" "#124: modprobe power-first new log states graphics remedy"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#124: modprobe power-first new keeps file byte-identical"
    assert_eq '["graphics"]|graphics|False' "$(manifest_shared_summary "$sandbox" "$target")" "#124: modprobe power-first new persists components [graphics]"
    assert_eq 'null|graphics|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#124: modprobe power-first new leaves graphics evidence unchanged"
    rc="$(run_legacy_shared_rollback "$sandbox" "graphics" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#124: modprobe power-first new graphics rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#124: modprobe power-first new no materialization on new-format record"
    if [ ! -e "$target" ]; then ok; else fail "#124: modprobe power-first new last owner removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#124: modprobe power-first new drops all records"

    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "modprobe" "graphics" "true" "power" "$(legacy_shared_target_path "$sandbox" "wp")" "record")"
    evidence_target="$(legacy_shared_target_path "$sandbox" "wp")"
    backup_path="$(legacy_shared_backup_path "$sandbox" "modprobe")"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "graphics" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#124: modprobe graphics-first existing rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#124: modprobe graphics-first existing logs materialization"
    assert_contains "counterpart power" "$(cat "$sandbox/out.txt")" "#124: modprobe graphics-first existing log names counterpart power"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#124: modprobe graphics-first existing log names WP evidence"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#124: modprobe graphics-first existing keeps file byte-identical"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#124: modprobe graphics-first existing persists components [power]"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#124: modprobe graphics-first existing preserves backup_path"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#124: modprobe graphics-first existing WP evidence unchanged"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#124: modprobe graphics-first existing power rollback succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "#124: modprobe graphics-first existing last owner restores original"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#124: modprobe graphics-first existing WP evidence dropped by its owner"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#124: modprobe graphics-first existing drops all records"
}

# ---------------------------------------------------------------------------
# 125. genuine single owner controls for both shared pairs: no counterpart
#      evidence means no materialization and normal restore/remove behavior
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_single_controls() {
    local sandbox target rc
    # WP audio-only new: removes created file
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "" "" "record")"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#125: WP audio-only rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#125: WP audio-only no materialization without evidence"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#125: WP audio-only no shared keep without evidence"
    if [ ! -e "$target" ]; then ok; else fail "#125: WP audio-only removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#125: WP audio-only drops record"

    # WP power-only existing: restores original
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "true" "" "" "record")"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#125: WP power-only rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#125: WP power-only no materialization without evidence"
    assert_eq "ORIGINAL" "$(cat "$target")" "#125: WP power-only restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#125: WP power-only drops record"

    # Modprobe power-only new: removes created file
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "modprobe" "power" "false" "" "" "record")"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#125: modprobe power-only rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#125: modprobe power-only no materialization without evidence"
    if [ ! -e "$target" ]; then ok; else fail "#125: modprobe power-only removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#125: modprobe power-only drops record"

    # Modprobe graphics-only existing: restores original
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "modprobe" "graphics" "true" "" "" "record")"
    rc="$(run_legacy_shared_rollback "$sandbox" "graphics" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#125: modprobe graphics-only rollback succeeds"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#125: modprobe graphics-only no materialization without evidence"
    assert_eq "ORIGINAL" "$(cat "$target")" "#125: modprobe graphics-only restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#125: modprobe graphics-only drops record"
}

# ---------------------------------------------------------------------------
# 126. counterpart-first legacy sequence: rolling back the non-owner
#      evidence holder first is a no-op on the shared record; the later
#      owner rollback treats it as genuine single once evidence is gone
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_counterpart_first() {
    local sandbox target evidence_target rc
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "true" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#126: counterpart-first power rollback succeeds as WP no-op"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#126: counterpart-first no materialization on non-owner rollback"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#126: counterpart-first keeps WP file untouched"
    assert_eq 'null|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#126: counterpart-first leaves legacy WP record without components"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#126: counterpart-first drops power evidence record"
    if [ ! -e "$evidence_target" ]; then ok; else fail "#126: counterpart-first removes power evidence file"; fi
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#126: counterpart-first leaves only legacy WP record"

    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#126: later audio rollback succeeds once evidence is gone"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#126: later audio rollback does not materialize without evidence"
    assert_eq "ORIGINAL" "$(cat "$target")" "#126: later audio rollback restores original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#126: later audio rollback drops record"
}

# ---------------------------------------------------------------------------
# 127. rollback all exempts legacy materialization: restores once and drops
#      all records regardless of counterpart evidence
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_all_exempt() {
    local sandbox target rc
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "true" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    rc="$(run_legacy_shared_rollback "$sandbox" "all" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#127: rollback all succeeds on legacy WP record"
    assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#127: rollback all never materializes"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#127: rollback all never keeps shared file"
    assert_eq "ORIGINAL" "$(cat "$target")" "#127: rollback all restores original once"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#127: rollback all drops shared record"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#127: rollback all drops all records"
}

# ---------------------------------------------------------------------------
# 128. counterpart evidence via records, services, and groups: each
#      materializes the counterpart and preserves the evidence entry
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_evidence_modes() {
    local sandbox target evidence_target rc
    # Record evidence
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#128: record-evidence rollback succeeds"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#128: record evidence basis names record target"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#128: record evidence materializes power"

    # Service evidence (power service); audio rollback must not touch it,
    # then power rollback with a systemctl stub consumes it and removes file.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "chell-power-evidence.service" "service")"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#128: service-evidence audio rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#128: service-evidence materialization logged"
    assert_contains "chell-power-evidence.service" "$(cat "$sandbox/out.txt")" "#128: service-evidence log names service basis"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#128: service-evidence keeps file byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#128: service-evidence persists components [power]"
    assert_eq "1" "$(manifest_entry_count "$sandbox" "services")" "#128: service-evidence keeps power service after audio rollback"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#128: service-evidence power rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#128: service-evidence last owner removes created file"; fi
    assert_eq "0" "$(manifest_entry_count "$sandbox" "services")" "#128: service-evidence power rollback drops service"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#128: service-evidence drops shared record"

    # Group evidence (audio group); power rollback materializes audio,
    # then audio removes the file while the group entry stays untouched.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "power" "false" "audio" "plugdev" "group")"
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#128: group-evidence power rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#128: group-evidence materialization logged"
    assert_contains "plugdev" "$(cat "$sandbox/out.txt")" "#128: group-evidence log names group basis"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#128: group-evidence keeps file byte-identical"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#128: group-evidence persists components [audio]"
    assert_eq "1" "$(manifest_entry_count "$sandbox" "groups")" "#128: group-evidence keeps audio group"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#128: group-evidence audio rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#128: group-evidence last owner removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#128: group-evidence drops shared record"
    assert_eq "1" "$(manifest_entry_count "$sandbox" "groups")" "#128: group-evidence group record survives (groups never mutated)"
}

# ---------------------------------------------------------------------------
# 129. out-of-scope legacy shared record with evidence: owner rollback is a
#      no-op leaving owners, record count, and file untouched, with no
#      materialization
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_out_of_scope() {
    local sandbox target evidence_target rc
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    cp "$target" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#129: out-of-scope legacy rollback succeeds as no-op"
    assert_contains "[SKIPPED OUT-OF-SCOPE TARGET]" "$(cat "$sandbox/out.txt")" "#129: out-of-scope skip is reported"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#129: out-of-scope legacy does not materialize"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#129: out-of-scope file unchanged"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#129: out-of-scope legacy record stays without components"
    assert_eq 'null|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#129: out-of-scope evidence record unchanged"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#129: out-of-scope record count unchanged"
    if grep -q '_rollback_quarantine' "$sandbox/manifest/install-manifest.json"; then
        fail "#129: out-of-scope record must not be quarantined"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 130. malformed "components" on legacy shared rollback: falsy/truthy shapes
#      are isolated failures (attributed) with no materialization; an
#      unattributed malformed record is untouched without failure;
#      components=[] is legacy-readable and materializes; evidence entries
#      use valid components first, then legacy component fallback
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_malformed_components() {
    local sandbox target evidence_target rc shape_json shape_label expected_components
    for shape_json in 'null' '""' '0' 'false' '{}' '"power"' '[123]' '[""]'; do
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
            '"power"')
                shape_label="string"
                expected_components='"power"'
                ;;
            '[123]')
                shape_label="non-string-element"
                expected_components="[123]"
                ;;
            '[""]')
                shape_label="empty-string-element"
                expected_components='[""]'
                ;;
        esac
        make_sandbox sandbox
        target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
        python3 - "$sandbox/manifest/install-manifest.json" "$target" "$shape_json" << 'EOF'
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
        assert_eq "$expected_components|audio|False" "$(manifest_shared_summary "$sandbox" "$target")" "#130: seeded malformed components=$shape_label"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "#130: seeded record count with components=$shape_label"
        rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
        assert_eq "1" "$rc" "#130: malformed components=$shape_label fails isolated on audio rollback"
        assert_contains "components is not a list of non-empty strings" "$(cat "$sandbox/out.txt")" "#130: malformed components=$shape_label reported"
        assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#130: no materialization for malformed components=$shape_label"
        assert_file_unchanged "$target" "$sandbox/shared.before" "#130: file unchanged for malformed components=$shape_label"
        assert_eq "$expected_components|audio|False" "$(manifest_shared_summary "$sandbox" "$target")" "#130: record unchanged for malformed components=$shape_label"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "#130: record count unchanged for malformed components=$shape_label"
    done

    # Unattributed malformed record: untouched, no failure, no baseline write.
    make_sandbox sandbox
    target="$sandbox/etc/malformed-unattributed.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": [123],
    "was_existing": True, "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$target" "$sandbox/target.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#130: unattributed malformed components rollback succeeds"
    assert_not_contains "components is not a list" "$(cat "$sandbox/out.txt")" "#130: unattributed malformed components not reported as failure"
    assert_contains "no manifest records matched component power" "$(cat "$sandbox/out.txt")" "#130: unattributed malformed rollback warns no match"
    assert_file_unchanged "$target" "$sandbox/target.before" "#130: unattributed malformed target untouched"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#130: unattributed malformed manifest byte-identical"
    assert_eq "[123]|audio|True" "$(manifest_shared_summary "$sandbox" "$target")" "#130: unattributed malformed record kept unchanged"

    # Evidence record with malformed components="power" and component="power"
    # falls back to the legacy component for attribution.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$evidence_target" << 'EOF'
import json, sys
mp, evidence_target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == evidence_target:
        r["components"] = "power"
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#130: malformed evidence fallback rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#130: malformed evidence fallback materializes"
    assert_contains "$evidence_target" "$(cat "$sandbox/out.txt")" "#130: malformed evidence log names record"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#130: malformed evidence keeps file byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#130: malformed evidence materializes power"
    assert_eq '"power"|power|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#130: malformed evidence record unchanged"

    # Valid non-empty components wins over legacy component in evidence
    # attribution: evidence record component audio, components ["power"].
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$evidence_target" << 'EOF'
import json, sys
mp, evidence_target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == evidence_target:
        r["component"] = "audio"
        r["components"] = ["power"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#130: valid-components evidence rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#130: valid-components evidence materializes"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#130: valid-components evidence materializes power"
    assert_eq '["power"]|audio|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#130: evidence record skipped by its non-owner components"

    # components=[] is legacy-readable and materializes with evidence.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["components"] = []
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#130: components=[] materialization rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#130: components=[] materialization logged"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#130: components=[] keeps file byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#130: components=[] persists components [power]"
}

# ---------------------------------------------------------------------------
# 131. service-skip evidence rule: a service whose legacy component is the
#      requesting component is not counterpart evidence even when its
#      components list names the counterpart
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_service_skip_evidence() {
    local sandbox target rc
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "chell-power-skip-evidence.service" "service")"
    python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
for s in d["services"]:
    s["component"] = "audio"
    s["components"] = ["power"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "1" "$(manifest_entry_count "$sandbox" "services")" "#131: seeded requesting-component service"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#131: requesting-component service skip rollback succeeds"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#131: requesting-component service is not counterpart evidence"
    if [ ! -e "$target" ]; then ok; else fail "#131: created WP file removed when service evidence is skipped"; fi
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$target")" "#131: shared record dropped when service evidence is skipped"
    assert_eq "0" "$(manifest_entry_count "$sandbox" "services")" "#131: requesting-component service dropped by service pass"
}

# ---------------------------------------------------------------------------
# 132. canonical alias shared target materialization: both an alias spelling
#      of the configured shared target constant and an alias record target
#      canonicalize to the same shared pair key and materialize
# ---------------------------------------------------------------------------
test_rollback_legacy_shared_canonical_alias() {
    local sandbox target evidence_target rc alias
    # Shared constant spelled as an alias; record target is canonical.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    cp "$target" "$sandbox/shared.before"
    alias="$sandbox/etc/./wireplumber//wireplumber.conf.d/50-disable-suspend.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/./wireplumber//wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#132: alias shared constant rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#132: alias shared constant materializes"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#132: alias shared constant keeps file byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#132: alias shared constant persists components [power]"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#132: alias shared constant power rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#132: alias shared constant last owner removes file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#132: alias shared constant drops record"

    # Record target spelled as an alias; shared constant is canonical.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    evidence_target="$sandbox/etc/power-exclusive.conf"
    alias="$sandbox/etc/./wireplumber//wireplumber.conf.d/50-disable-suspend.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$alias" << 'EOF'
import json, sys
mp, target, alias = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["target"] = alias
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#132: alias record target rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#132: alias record target materializes"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#132: alias record target keeps canonical file byte-identical"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$alias")" "#132: alias record target persists components [power]"
    assert_eq "$(canonical_target_key "$target")" "$(manifest_record_field "$sandbox" "$alias" "_canonical_key")" "#132: alias record target baseline canonicalized"
    rc="$(run_legacy_shared_rollback "$sandbox" "power" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#132: alias record target power rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#132: alias record target last owner removes canonical file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#132: alias record target drops record"
}

# ---------------------------------------------------------------------------
# 133. malformed attributed components count as a file failure and gate
#      deferred service actions; the record keeps the protective baseline
# ---------------------------------------------------------------------------
test_rollback_malformed_components_gates_deferred_services() {
    local sandbox manifest target rc canonical
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/malformed.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
    install_sudo_shim "$sandbox"
    install_systemctl_state_stub "$sandbox"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": f"{sb}/etc/malformed.conf", "component": "demo",
    "components": [123], "was_existing": True, "backup_path": ""
}], "services": [{
    "name": "demo.service", "component": "demo",
    "was_enabled": True, "was_active": True
}], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" STUB_SYSTEMCTL_LOG="$2/systemctl.log"
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#133: malformed attributed rollback fails rc1"
    assert_contains "components is not a list of non-empty strings" "$(cat "$sandbox/out.txt")" "#133: malformed attributed failure reported"
    assert_contains "not applying deferred service actions" "$(cat "$sandbox/out.txt")" "#133: malformed failure gates deferred service actions"
    if grep -qE "^(daemon-reload|enable|start) " "$sandbox/systemctl.log" 2> /dev/null; then
        fail "#133: no deferred actions after malformed attributed failure"
    else
        ok
    fi
    assert_eq "CUSTOM" "$(cat "$target")" "#133: malformed record target untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#133: malformed record kept"
    assert_eq "1" "$(manifest_entry_count "$sandbox" "services")" "#133: service record kept when deferred gated"
    canonical="$(canonical_target_key "$target")"
    assert_eq "$canonical" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#133: attributed malformed record gets protective baseline"
}

# ---------------------------------------------------------------------------
# 134. materialization and shared release preserve baseline fields:
#      was_existing, backup_path, installed_at, and _canonical_key
# ---------------------------------------------------------------------------
test_rollback_shared_release_preserves_baseline_fields() {
    local sandbox target backup_path rc canonical
    # Shared components release preserves all baseline fields.
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
    backup_path="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup_path"
    echo "CUSTOM" > "$target"
    canonical="$(canonical_target_key "$target")"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$backup_path" "$canonical" << 'EOF'
import json, sys
mp, target, backup, canonical = sys.argv[1:5]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "installed_at": "2023-05-06 07:08:09",
    "backup_path": backup, "_canonical_key": canonical
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#134: shared release rollback succeeds"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#134: shared release keeps remaining owner"
    assert_eq "$backup_path" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#134: shared release preserves backup_path"
    assert_eq "2023-05-06 07:08:09" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#134: shared release preserves installed_at"
    assert_eq "$canonical" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#134: shared release preserves canonical baseline"
    assert_eq "CUSTOM" "$(cat "$target")" "#134: shared release leaves file untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#134: last owner rollback succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "#134: last owner restores backup"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#134: last owner drops record"

    # Legacy materialization preserves baseline fields and canonical key.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    canonical="$(canonical_target_key "$target")"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$canonical" << 'EOF'
import json, sys
mp, target, canonical = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["installed_at"] = "2021-12-31 23:59:58"
        r["_canonical_key"] = canonical
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#134: legacy materialization rollback succeeds"
    assert_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#134: legacy materialization logged"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "#134: legacy materialization persists remaining owner"
    assert_eq "" "$(manifest_record_field "$sandbox" "$target" "backup_path")" "#134: legacy materialization preserves empty backup_path"
    assert_eq "2021-12-31 23:59:58" "$(manifest_record_field "$sandbox" "$target" "installed_at")" "#134: legacy materialization preserves installed_at"
    assert_eq "$canonical" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#134: legacy materialization preserves canonical baseline"
}

# ---------------------------------------------------------------------------
# 135. rollback all removes shared files regardless of owner count; partial
#      release then repeat rollback is a no-op warning; all then restores
#      or removes once
# ---------------------------------------------------------------------------
test_rollback_shared_all_and_partial_sequence() {
    local sandbox target rc
    # All on existing shared file.
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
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
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "#135: rollback all existing shared succeeds"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#135: rollback all existing never keeps shared file"
    assert_eq "ORIGINAL" "$(cat "$target")" "#135: rollback all existing restores original once"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#135: rollback all existing drops record"

    # All on newly-created shared file.
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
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
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "#135: rollback all new shared succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#135: rollback all new removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#135: rollback all new drops record"

    # Partial release then repeat no-op then all on existing file.
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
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
    assert_eq "CUSTOM-P" "$(cat "$target")" "#135: partial release keeps file"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#135: partial release leaves power"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#135: repeat rollback after release is a no-op"
    assert_contains "no manifest records matched component audio" "$(cat "$sandbox/out.txt")" "#135: repeat rollback warns no match"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#135: repeat rollback leaves owners unchanged"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "#135: rollback all after partial succeeds"
    assert_eq "ORIGINAL" "$(cat "$target")" "#135: rollback all after partial restores original once"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#135: rollback all after partial drops record"

    # Partial release then repeat no-op then all on new file.
    make_sandbox sandbox
    target="$sandbox/etc/shared.conf"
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
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#135: partial release leaves audio for new file"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#135: repeat new-file release is a no-op"
    assert_contains "no manifest records matched component power" "$(cat "$sandbox/out.txt")" "#135: repeat new-file release warns no match"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "#135: rollback all after partial new succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#135: rollback all after partial new removes file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#135: rollback all after partial new drops record"
}

# ---------------------------------------------------------------------------
# 136. duplicate records with components are quarantined, never grouped or
#      released; legacy shared duplicates also quarantine before
#      materialization
# ---------------------------------------------------------------------------
test_rollback_duplicate_shared_records_quarantined() {
    local sandbox manifest target backup rc counts
    # Both duplicate copies selected for the component: both quarantined.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    backup="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$backup" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
records = [
    {"target": target, "component": "audio", "components": ["audio", "power"],
     "was_existing": True, "backup_path": backup},
    {"target": target, "component": "power", "components": ["audio", "power"],
     "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "#136: duplicate shared records rollback fails"
    assert_contains "duplicate record for target" "$(cat "$sandbox/out.txt")" "#136: duplicate shared records reported"
    assert_contains "record quarantined for manual review" "$(cat "$sandbox/out.txt")" "#136: duplicate quarantine reported"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#136: duplicates not released as shared keep"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#136: duplicates not materialized"
    assert_eq "CUSTOM" "$(cat "$target")" "#136: duplicate shared target untouched"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"))' "$manifest")"
    assert_eq "2 2" "$counts" "#136: both duplicate component records kept and quarantined (not grouped)"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#136: quarantined duplicate keeps original components"

    # Same target under distinct components: audio rollback quarantines its
    # selected copy and leaves the other component's copy untouched.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    backup="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$backup" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
records = [
    {"target": target, "component": "audio", "components": ["audio"],
     "was_existing": True, "backup_path": backup},
    {"target": target, "component": "power", "components": ["power"],
     "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "#136: cross-component duplicate audio rollback fails"
    assert_eq "CUSTOM" "$(cat "$target")" "#136: cross-component duplicate target untouched"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if "_rollback_quarantine" in x))' "$manifest")"
    assert_eq "2 1" "$counts" "#136: cross-component duplicate quarantines only selected copy"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#136: cross-component duplicate not released"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "1" "$rc" "#136: cross-component duplicate power rollback fails"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"))' "$manifest")"
    assert_eq "2 2" "$counts" "#136: cross-component duplicate quarantines both copies after second rollback"
    assert_eq "CUSTOM" "$(cat "$target")" "#136: cross-component duplicate target still untouched"

    # Legacy shared duplicates quarantine before materialization.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$(legacy_shared_target_path "$sandbox" "wp")"
    mkdir -p "$(dirname "$target")" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'CUSTOM-SHARED\n' > "$target"
    python3 - "$manifest" "$target" "$sandbox/etc/power-exclusive.conf" << 'EOF'
import json, sys
mp, target, evidence = sys.argv[1:4]
records = [
    {"target": target, "component": "audio", "was_existing": False,
     "installed_at": "2024-01-01 00:00:00", "backup_path": ""},
    {"target": target, "component": "audio", "was_existing": False,
     "installed_at": "2024-01-01 00:00:00", "backup_path": ""},
    {"target": evidence, "component": "power", "was_existing": False,
     "installed_at": "2024-01-01 00:00:00", "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "1" "$rc" "#136: legacy shared duplicates rollback fails"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#136: legacy shared duplicates not materialized"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#136: legacy shared duplicates not released"
    assert_eq "CUSTOM-SHARED" "$(cat "$target")" "#136: legacy shared duplicate file untouched"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "duplicate"))' "$manifest")"
    assert_eq "3 2" "$counts" "#136: legacy shared duplicates both kept quarantined (not grouped)"
}

# ---------------------------------------------------------------------------
# 137. quarantine marker and baseline drift preempt shared release and
#      legacy materialization; records are kept for manual repair
# ---------------------------------------------------------------------------
test_rollback_shared_quarantine_and_drift_preempt_release() {
    local sandbox manifest target backup rc
    # Existing quarantine marker preempts release.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    backup="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$backup" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "backup_path": backup,
    "_rollback_quarantine": {"reason": "duplicate", "key": target}
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "#137: quarantined shared record rollback fails"
    assert_contains "quarantined record for target" "$(cat "$sandbox/out.txt")" "#137: quarantine refusal reported"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#137: quarantine preempts shared release"
    assert_eq "CUSTOM" "$(cat "$target")" "#137: quarantined shared target untouched"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#137: quarantined record components unchanged"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#137: quarantined record kept"

    # Drifted shared record preempts release and gains drift quarantine.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    backup="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$backup" "$sandbox/etc/elsewhere/shared.conf" << 'EOF'
import json, sys
mp, target, backup, stale = sys.argv[1:5]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "backup_path": backup, "_canonical_key": stale
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "#137: drifted shared record rollback fails"
    assert_contains "changed during rollback" "$(cat "$sandbox/out.txt")" "#137: drift refusal reported"
    assert_not_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#137: drift preempts shared release"
    assert_eq "CUSTOM" "$(cat "$target")" "#137: drifted shared target untouched"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "#137: drifted record components unchanged"
    local reason
    reason="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"][0]; print(r.get("_rollback_quarantine", {}).get("reason"))' "$manifest")"
    assert_eq "drift" "$reason" "#137: drifted shared record quarantined for drift"

    # Drifted legacy shared record preempts materialization.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    python3 - "$manifest" "$target" "$sandbox/etc/elsewhere/shared.conf" << 'EOF'
import json, sys
mp, target, stale = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["_canonical_key"] = stale
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt")"
    assert_eq "1" "$rc" "#137: drifted legacy shared rollback fails"
    assert_contains "changed during rollback" "$(cat "$sandbox/out.txt")" "#137: drifted legacy drift refusal reported"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#137: drift preempts legacy materialization"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#137: drifted legacy file untouched"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#137: drifted legacy components unchanged"
    reason="$(python3 -c 'import json,sys
for r in json.load(open(sys.argv[1]))["records"]:
    if r.get("target") == sys.argv[2]:
        print(r.get("_rollback_quarantine", {}).get("reason"))' "$manifest" "$target")"
    assert_eq "drift" "$reason" "#137: drifted legacy shared record quarantined for drift"
}

# ---------------------------------------------------------------------------
# 138. shared release persist preserves manifest mode and ownership, leaves
#      no temp files, and cleans up on injected final replace failure
# ---------------------------------------------------------------------------
test_rollback_shared_release_persists_mode_owner_no_temp() {
    local sandbox manifest target backup canonical rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    backup="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup"
    echo "CUSTOM" > "$target"
    canonical="$(canonical_target_key "$target")"
    python3 - "$manifest" "$target" "$backup" "$canonical" << 'EOF'
import json, sys
mp, target, backup, canonical = sys.argv[1:5]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "installed_at": "2023-05-06 07:08:09",
    "backup_path": backup, "_canonical_key": canonical
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    as_root chown 12345:12345 "$manifest"
    as_root chmod 640 "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#138: shared release persist succeeds"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "#138: shared release persisted remaining owner"
    assert_eq "640" "$(stat -c '%a' "$manifest")" "#138: shared release keeps manifest mode"
    assert_eq "12345:12345" "$(stat -c '%u:%g' "$manifest")" "#138: shared release keeps manifest owner"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "#138: shared release leaves no temp files"

    # Injected final replace failure on release: rc1, error, no traceback,
    # manifest untouched, temp cleaned.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    backup="$sandbox/backups/manual/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$backup"
    echo "CUSTOM" > "$target"
    canonical="$(canonical_target_key "$target")"
    python3 - "$manifest" "$target" "$backup" "$canonical" << 'EOF'
import json, sys
mp, target, backup, canonical = sys.argv[1:5]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "backup_path": backup, "_canonical_key": canonical
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    install_manifest_replace_guard "$sandbox"
    : > "$sandbox/replace-guard.log"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH" FAIL_GUARD_LOG="$2/replace-guard.log" FAIL_MANIFEST_REPLACE_N=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "#138: release persist replace failure returns rc1"
    assert_contains "cannot write install manifest" "$(cat "$sandbox/out.txt")" "#138: release persist replace failure reported"
    assert_no_match_in_files 'Traceback' "#138: release persist replace failure prints no traceback" "$sandbox/out.txt"
    assert_contains "result=injected-failure" "$(cat "$sandbox/replace-guard.log")" "#138: release replace failure was injected"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#138: release persist failure preserves manifest"
    assert_eq "0" "$(manifest_tmp_leftover_count "$sandbox")" "#138: release persist failure cleans up temp"
}

# ---------------------------------------------------------------------------
# 139. owner-aware baseline selection: a non-first owner listed in valid
#      components selects the record and freezes the protective baseline; a
#      valid components list excluding the requested component wins over
#      the legacy component field and performs no baseline write
# ---------------------------------------------------------------------------
test_rollback_owner_aware_baseline_selection() {
    local sandbox manifest target canonical rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": False, "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    canonical="$(canonical_target_key "$target")"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "#139: selected-by-components non-first owner rollback succeeds"
    assert_contains "KEPT SHARED FILE" "$(cat "$sandbox/out.txt")" "#139: non-first owner releases shared file"
    assert_contains "still owned by audio" "$(cat "$sandbox/out.txt")" "#139: non-first owner logs remaining audio"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#139: non-first owner persists remaining owner"
    assert_eq "$canonical" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#139: owner-aware selection freezes canonical baseline"
    assert_eq "CUSTOM" "$(cat "$target")" "#139: non-first owner leaves file untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#139: last owner rollback succeeds"
    if [ ! -e "$target" ]; then ok; else fail "#139: last owner removes created file"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "#139: last owner drops record"

    # Valid components list wins over legacy component: audio is not an
    # owner even though "component":"audio", so rollback is a no-op with no
    # baseline freeze/write.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1:3]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["power"],
    "was_existing": False, "backup_path": ""
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$target" "$sandbox/target.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#139: valid components exclusion rollback succeeds as no-op"
    assert_contains "no manifest records matched component audio" "$(cat "$sandbox/out.txt")" "#139: valid components exclusion warns no match"
    assert_not_contains "Processing rollback" "$(cat "$sandbox/out.txt")" "#139: valid components exclusion does not process record"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#139: valid components exclusion performs no baseline write"
    assert_file_unchanged "$target" "$sandbox/target.before" "#139: valid components exclusion leaves file untouched"
    assert_eq '["power"]|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#139: valid components exclusion keeps record unchanged"
    assert_eq "<absent>" "$(manifest_record_field "$sandbox" "$target" "_canonical_key")" "#139: valid components exclusion does not freeze baseline"
}

# ---------------------------------------------------------------------------
# 140. dry-run preview classification on a mixed fixture, cloned A/B:
#      (i) valid own record, (ii) valid shared record rolled back by its
#      non-first owner, (iii) malformed-components record attributed to
#      the target, (iv) malformed-components record unattributed. The
#      preview on A distinguishes kept/partial/untouched, mutates
#      nothing, and never uses the fatal corrupt wording; the real
#      rollback on B matches it (rc=1, (i) restored/dropped, (ii)
#      released only, (iii)/(iv) kept) and names the requesting owner.
# ---------------------------------------------------------------------------
seed_preview_mixed_sandbox() {
    local sandbox="$1"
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

test_preview_mixed_fixture_parity() {
    local sandbox_a sandbox_b rc
    make_sandbox sandbox_a
    make_sandbox sandbox_b
    seed_preview_mixed_sandbox "$sandbox_a"
    seed_preview_mixed_sandbox "$sandbox_b"
    cp "$sandbox_a/manifest/install-manifest.json" "$sandbox_a/manifest.before"
    cp "$sandbox_a/etc/own.conf" "$sandbox_a/own.before"
    cp "$sandbox_a/etc/shared.conf" "$sandbox_a/shared.before"
    cp "$sandbox_a/etc/bad-attributed.conf" "$sandbox_a/bad-attributed.before"
    cp "$sandbox_a/etc/bad-unattributed.conf" "$sandbox_a/bad-unattributed.before"

    rc="$(run_sandboxed_capture "$sandbox_a" "$sandbox_a/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#140: dry-run mixed preview succeeds (rc=0)"
    assert_file_unchanged "$sandbox_a/manifest/install-manifest.json" "$sandbox_a/manifest.before" "#140: dry-run leaves the mixed manifest byte-identical"
    assert_file_unchanged "$sandbox_a/etc/own.conf" "$sandbox_a/own.before" "#140: dry-run leaves own file unchanged"
    assert_file_unchanged "$sandbox_a/etc/shared.conf" "$sandbox_a/shared.before" "#140: dry-run leaves shared file unchanged"
    assert_file_unchanged "$sandbox_a/etc/bad-attributed.conf" "$sandbox_a/bad-attributed.before" "#140: dry-run leaves attributed-malformed file unchanged"
    assert_file_unchanged "$sandbox_a/etc/bad-unattributed.conf" "$sandbox_a/bad-unattributed.before" "#140: dry-run leaves unattributed-malformed file unchanged"
    assert_contains "Dry-run rollback preview: shared record $sandbox_a/etc/shared.conf would be KEPT for other owners (other) after releasing demo; the file would be left in place." "$(cat "$sandbox_a/out.txt")" "#140: dry-run previews shared record kept for other owners with exact wording"
    assert_contains "bad-attributed.conf" "$(cat "$sandbox_a/out.txt")" "#140: dry-run names the attributed malformed record"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox_a/out.txt")" "#140: dry-run previews attributed malformed record as a per-record failure"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox_a/out.txt")" "#140: dry-run previews services-first partial rollback for the attributed failure"
    assert_contains "partial rollback" "$(cat "$sandbox_a/out.txt")" "#140: dry-run previews a partial rollback, not a blanket failure"
    assert_contains "bad-unattributed.conf" "$(cat "$sandbox_a/out.txt")" "#140: dry-run names the unattributed malformed record"
    assert_contains "is not attributed to demo: a real rollback would keep it untouched and it would not fail the demo rollback" "$(cat "$sandbox_a/out.txt")" "#140: dry-run previews unattributed malformed record as untouched/no-fail"
    assert_not_contains "before modifying any files" "$(cat "$sandbox_a/out.txt")" "#140: mixed preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox_a/out.txt")" "#140: mixed preview does not use the fatal corrupt wording"

    rc="$(run_sandboxed_capture "$sandbox_b" "$sandbox_b/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#140: real mixed rollback fails on the attributed malformed record (rc=1)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox_b/etc/own.conf")" "#140: real rollback restores the valid own record"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/own.conf")" "#140: real rollback drops the valid own record"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox_b/etc/shared.conf")" "#140: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/shared.conf")" "#140: real rollback releases only demo from the shared record"
    assert_contains "Processing rollback for: $sandbox_b/etc/shared.conf (component: demo)" "$(cat "$sandbox_b/out.txt")" "#140: Processing line names the requesting (non-first) owner"
    assert_not_contains "Processing rollback for: $sandbox_b/etc/shared.conf (component: other)" "$(cat "$sandbox_b/out.txt")" "#140: Processing line does not name the legacy first owner for a non-first rollback"
    assert_eq "CUSTOM-BADATTR" "$(cat "$sandbox_b/etc/bad-attributed.conf")" "#140: real rollback leaves the attributed malformed file intact"
    assert_eq "[123]|demo|True" "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/bad-attributed.conf")" "#140: real rollback keeps the attributed malformed record unchanged"
    assert_eq "CUSTOM-BADUNATTR" "$(cat "$sandbox_b/etc/bad-unattributed.conf")" "#140: real rollback leaves the unattributed malformed file untouched"
    assert_eq "[123]|othercomp|True" "$(manifest_shared_summary "$sandbox_b" "$sandbox_b/etc/bad-unattributed.conf")" "#140: real rollback keeps the unattributed malformed record untouched"
    assert_eq "3" "$(manifest_record_count "$sandbox_b")" "#140: real rollback keeps shared+malformed records, drops only own"

    rc="$(run_sandboxed_capture "$sandbox_b" "$sandbox_b/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "1" "$rc" "#140: rollback all after demo still fails on the malformed records (rc=1)"
    assert_contains "Processing rollback for: $sandbox_b/etc/shared.conf (component: other)" "$(cat "$sandbox_b/out.txt")" "#140: Processing line for all keeps the per-record component"
}

# ---------------------------------------------------------------------------
# 141. unattributed-only malformed record: preview warns untouched/no-fail
#      (not partial rollback), and the real rollback succeeds (rc=0) with
#      the own record processed and the malformed record kept untouched
# ---------------------------------------------------------------------------
test_preview_unattributed_only_real_rc0() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    printf 'ORIGINAL-OTHER\n' > "$sandbox/backups/manual/other-bad.conf"
    printf 'CUSTOM-OTHER\n' > "$sandbox/etc/other-bad.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/own.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/own.conf"},
    {"target": f"{sandbox}/etc/other-bad.conf", "component": "othercomp", "components": [123], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/other-bad.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/own.conf" "$sandbox/own.before"
    cp "$sandbox/etc/other-bad.conf" "$sandbox/other.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#141: dry-run unattributed-only preview succeeds (rc=0)"
    assert_contains "$sandbox/etc/other-bad.conf" "$(cat "$sandbox/out.txt")" "#141: dry-run names the unattributed malformed record"
    assert_contains "is not attributed to demo: a real rollback would keep it untouched and it would not fail the demo rollback" "$(cat "$sandbox/out.txt")" "#141: dry-run previews unattributed malformed record as untouched/no-fail"
    assert_not_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#141: dry-run does not preview a partial rollback for an unattributed record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#141: unattributed-only preview does not use the fatal wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#141: unattributed-only preview does not use the fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#141: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/own.conf" "$sandbox/own.before" "#141: dry-run leaves own file unchanged"
    assert_file_unchanged "$sandbox/etc/other-bad.conf" "$sandbox/other.before" "#141: dry-run leaves unattributed file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#141: real rollback succeeds despite the unattributed malformed record (rc=0)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox/etc/own.conf")" "#141: real rollback restores the own record"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/own.conf")" "#141: real rollback drops the own record"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other-bad.conf")" "#141: real rollback leaves the unattributed file untouched"
    assert_eq "[123]|othercomp|True" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/other-bad.conf")" "#141: real rollback keeps the unattributed malformed record untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#141: only the unattributed malformed record remains"
}

# ---------------------------------------------------------------------------
# 142. non-object record preview: per-record failure for every component
#      (kept, partial rollback), not fatal-before-modifying; real rollback
#      fails rc=1 while still restoring the valid sibling
# ---------------------------------------------------------------------------
test_preview_nondict_record_isolated() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/own.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/own.conf"},
    "bogus-record",
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/own.conf" "$sandbox/own.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#142: dry-run non-object preview succeeds (rc=0)"
    assert_contains "malformed record (not an object)" "$(cat "$sandbox/out.txt")" "#142: dry-run names the non-object record"
    assert_contains "would fail a real rollback for every component and be kept" "$(cat "$sandbox/out.txt")" "#142: dry-run previews non-object record as a failure for every component"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox/out.txt")" "#142: dry-run previews services-first partial rollback for the non-object record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#142: non-object preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#142: non-object preview does not use the fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#142: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/own.conf" "$sandbox/own.before" "#142: dry-run leaves own file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#142: real rollback fails on the non-object record (rc=1)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox/etc/own.conf")" "#142: real rollback still restores the valid sibling"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/own.conf")" "#142: real rollback drops the valid sibling record"
    assert_eq '["bogus-record"]' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["records"]))' "$manifest")" "#142: real rollback keeps only the non-object record"
}

# ---------------------------------------------------------------------------
# 143. non-string target/backup_path preview: attribution follows the
#      real records loop (owners from valid components, else legacy
#      component). Attributed target fails per-record; unattributed
#      backup_path is kept untouched and does not fail the rollback
# ---------------------------------------------------------------------------
test_preview_bad_target_backup_path() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-OWN\n' > "$sandbox/backups/manual/own.conf"
    printf 'CUSTOM-OWN\n' > "$sandbox/etc/own.conf"
    printf 'CUSTOM-OTHER\n' > "$sandbox/etc/other.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/own.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/own.conf"},
    {"target": 123, "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": ""},
    {"target": f"{sandbox}/etc/other.conf", "component": "othercomp", "was_existing": True, "backup_path": 123},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/own.conf" "$sandbox/own.before"
    cp "$sandbox/etc/other.conf" "$sandbox/other.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#143: dry-run bad-type preview succeeds (rc=0)"
    assert_contains "(target is not a non-empty string) attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#143: dry-run previews attributed non-string target as a per-record failure"
    assert_contains "(backup_path is not a string) is not attributed to demo: a real rollback would keep it untouched and it would not fail the demo rollback" "$(cat "$sandbox/out.txt")" "#143: dry-run previews unattributed non-string backup_path as untouched/no-fail"
    assert_contains "services may already have been restored before the failure" "$(cat "$sandbox/out.txt")" "#143: dry-run previews services-first partial rollback for the attributed type failure"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#143: bad-type preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#143: bad-type preview does not use the fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#143: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/own.conf" "$sandbox/own.before" "#143: dry-run leaves own file unchanged"
    assert_file_unchanged "$sandbox/etc/other.conf" "$sandbox/other.before" "#143: dry-run leaves other file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#143: real rollback fails on the attributed non-string target (rc=1)"
    assert_eq "ORIGINAL-OWN" "$(cat "$sandbox/etc/own.conf")" "#143: real rollback still restores the valid sibling"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/own.conf")" "#143: real rollback drops the valid sibling record"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other.conf")" "#143: real rollback leaves the unattributed bad-backup_path file untouched"
    assert_eq "123" "$(manifest_record_field "$sandbox" "$sandbox/etc/other.conf" "backup_path")" "#143: real rollback keeps the unattributed record (backup_path still 123)"
    assert_eq "True" "$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and r.get("target") == 123 for r in json.load(open(sys.argv[1]))["records"]))' "$manifest")" "#143: real rollback keeps the attributed bad-target record"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#143: real rollback keeps both bad-type records"
}

# ---------------------------------------------------------------------------
# 144. preview per-record isolation: an attributed NUL-byte target crashes
#      os.path.realpath in the preview; it must be isolated as an
#      unpreviewable ValueError note (partial rollback), still preview
#      the valid shared sibling, mutate nothing, and avoid the fatal
#      corrupt wording. The real rollback isolates it too.
# ---------------------------------------------------------------------------
test_preview_nul_target_isolation() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-BAD\n' > "$sandbox/backups/manual/bad.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/bad\x00.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/bad.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#144: dry-run NUL-target preview succeeds (rc=0)"
    assert_contains "unpreviewable record (ValueError)" "$(cat "$sandbox/out.txt")" "#144: dry-run isolates the NUL target as unpreviewable (ValueError)"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#144: dry-run previews the NUL record as an attributed per-record failure"
    assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#144: dry-run previews the NUL record as a partial rollback"
    assert_contains "Dry-run rollback preview: shared record $sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo; the file would be left in place." "$(cat "$sandbox/out.txt")" "#144: dry-run still previews the valid shared sibling after the NUL record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#144: NUL preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#144: NUL preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#144: NUL preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#144: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#144: dry-run leaves the shared file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#144: real rollback fails on the NUL record (rc=1)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "#144: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/shared.conf")" "#144: real rollback releases only demo from the shared sibling"
    assert_eq "True" "$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and isinstance(r.get("target"), str) and chr(0) in r["target"] for r in json.load(open(sys.argv[1]))["records"]))' "$manifest")" "#144: real rollback keeps the NUL-target record"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#144: real rollback keeps the NUL and shared records"
}

# ---------------------------------------------------------------------------
# 145. preview per-record isolation: an attributed high-surrogate target
#      (\ud800 JSON escape) is rejected by the early _path_unusable check
#      (like the real rollback, before quarantine/duplicate/drift) and
#      isolated as an unpreviewable ValueError; it still previews the
#      shared sibling, mutates nothing, and avoids fatal wording. The real
#      side pins only the record-kept outcome (environment-dependent
#      persist/crash path, matching PR61).
# ---------------------------------------------------------------------------
test_preview_high_surrogate_target_isolation() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    printf 'ORIGINAL-BAD\n' > "$sandbox/backups/manual/bad.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/bad\ud800.conf", "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/bad.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#145: dry-run surrogate-target preview succeeds (rc=0)"
    assert_contains "unpreviewable record (ValueError)" "$(cat "$sandbox/out.txt")" "#145: dry-run isolates the surrogate target as unpreviewable (ValueError)"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#145: dry-run previews the surrogate record as an attributed per-record failure"
    assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#145: dry-run previews the surrogate record as a partial rollback"
    assert_contains "Dry-run rollback preview: shared record $sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo; the file would be left in place." "$(cat "$sandbox/out.txt")" "#145: dry-run still previews the valid shared sibling after the surrogate record"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#145: surrogate preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#145: surrogate preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#145: surrogate preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#145: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#145: dry-run leaves the shared file unchanged"

    run_sandboxed_capture "$sandbox" "$sandbox/real.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ' > /dev/null
    assert_eq "True" "$(python3 -c 'import json,sys; print(any(isinstance(r, dict) and isinstance(r.get("target"), str) and "\ud800" in r["target"] for r in json.load(open(sys.argv[1]))["records"]))' "$manifest")" "#145: real rollback keeps the surrogate-target record (either outcome)"
    assert_eq "2" "$(manifest_record_count "$sandbox")" "#145: real rollback keeps both records (either outcome)"
    assert_eq "CUSTOM-SHARED" "$(cat "$sandbox/etc/shared.conf")" "#145: shared file content is untouched either way"
}

# ---------------------------------------------------------------------------
# 146. preview per-record isolation: a high-surrogate co-owner in an
#      otherwise valid shared record crashes the shared-kept print (join
#      of remaining owners). It must be isolated (UnicodeEncodeError note)
#      while the sibling previews, mutating nothing, without fatal wording.
# ---------------------------------------------------------------------------
test_preview_high_surrogate_coowner_isolation() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SURROGATE\n' > "$sandbox/backups/manual/surrogate-shared.conf"
    printf 'CUSTOM-SURROGATE\n' > "$sandbox/etc/surrogate-shared.conf"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/surrogate-shared.conf", "component": "demo", "components": ["demo", "\ud800x"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/surrogate-shared.conf"},
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/surrogate-shared.conf" "$sandbox/surrogate.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#146: dry-run surrogate-co-owner preview succeeds (rc=0)"
    assert_contains "unpreviewable record (UnicodeEncodeError)" "$(cat "$sandbox/out.txt")" "#146: dry-run isolates the surrogate co-owner record as unpreviewable"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#146: dry-run previews the surrogate co-owner record as attributed"
    assert_contains "Dry-run rollback preview: shared record $sandbox/etc/shared.conf would be KEPT for other owners (other) after releasing demo; the file would be left in place." "$(cat "$sandbox/out.txt")" "#146: dry-run still previews the valid shared sibling"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#146: surrogate-co-owner preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#146: surrogate-co-owner preview does not use the fatal corrupt wording"
    assert_not_contains "could not complete" "$(cat "$sandbox/out.txt")" "#146: surrogate-co-owner preview completes per-record instead of a generic preview error"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#146: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$sandbox/etc/surrogate-shared.conf" "$sandbox/surrogate.before" "#146: dry-run leaves the surrogate-shared file unchanged"
    assert_file_unchanged "$sandbox/etc/shared.conf" "$sandbox/shared.before" "#146: dry-run leaves the shared file unchanged"
}

# ---------------------------------------------------------------------------
# 147. absent-manifest dry-run pin: nothing-to-rollback path returns rc0,
#      warns "Nothing to rollback automatically", creates no manifest and
#      never reports corruption
# ---------------------------------------------------------------------------
test_preview_absent_manifest() {
    local sandbox rc
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#147: dry-run rollback with no manifest succeeds (rc=0)"
    assert_contains "Nothing to rollback automatically" "$(cat "$sandbox/out.txt")" "#147: absent-manifest dry-run reports nothing to roll back"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#147: absent manifest is not reported as corrupt"
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then
        ok
    else
        fail "#147: absent-manifest dry-run creates no manifest"
    fi
}

# ---------------------------------------------------------------------------
# 148. structural corruption keeps the exact main fatal warning wording
#      (invalid JSON and non-list containers) with rc0 and no mutation
# ---------------------------------------------------------------------------
test_preview_structural_fatal_wording() {
    local variant sandbox manifest target rc
    for variant in invalid_json records_dict services_dict; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        case "$variant" in
            invalid_json) printf '{invalid json\n' > "$manifest" ;;
            records_dict) printf '{"records":{}}\n' > "$manifest" ;;
            services_dict) printf '{"records":[],"services":{},"groups":[]}\n' > "$manifest" ;;
        esac
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export DRY_RUN=1
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$rc" "#148: dry-run structural corrupt ($variant) returns rc0"
        assert_contains "Dry-run rollback: install manifest $manifest is corrupt or unreadable; a real rollback would fail without modifying any files. Fix or remove it manually." "$(cat "$sandbox/out.txt")" "#148: structural corrupt ($variant) keeps the exact main fatal warning"
        assert_contains "without modifying any files" "$(cat "$sandbox/out.txt")" "#148: structural corrupt ($variant) includes fatal-no-mutation wording"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#148: structural corrupt ($variant) manifest untouched"
        assert_eq "CUSTOM" "$(cat "$target")" "#148: structural corrupt ($variant) target untouched"
    done
}

# ---------------------------------------------------------------------------
# 149. whole-schema fatal categories retain main validation-warning
#      compatibility: malformed was_existing, invalid baseline,
#      contradictory false+backup_path, malformed service/group flags
# ---------------------------------------------------------------------------
test_preview_fatal_schema_category_warnings() {
    local variant sandbox manifest target rc
    for variant in was_existing_null invalid_baseline contradictory service_flags group_flags; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/demo.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        python3 - "$manifest" "$target" "$sandbox" "$variant" << 'EOF'
import json, sys
mp, target, sb, variant = sys.argv[1:5]
data = {"version": "2.0", "records": [], "services": [], "groups": []}
if variant == "was_existing_null":
    data["records"] = [{"target": target, "component": "demo", "was_existing": None, "backup_path": ""}]
elif variant == "invalid_baseline":
    data["records"] = [{"target": target, "component": "demo", "was_existing": True, "backup_path": "", "_canonical_key": 123}]
elif variant == "contradictory":
    data["records"] = [{"target": target, "component": "demo", "was_existing": False, "backup_path": f"{sb}/backups/bad"}]
elif variant == "service_flags":
    data["services"] = [{"name": "demo.service", "component": "demo", "was_enabled": 1, "was_active": False}]
else:
    data["groups"] = [{"group": "plugdev", "user": "testuser", "component": "demo", "was_member": "false"}]
json.dump(data, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export DRY_RUN=1
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$rc" "#149: dry-run fatal category ($variant) returns rc0"
        assert_contains "Dry-run rollback: install manifest $manifest is corrupt or unreadable; a real rollback would fail without modifying any files. Fix or remove it manually." "$(cat "$sandbox/out.txt")" "#149: fatal category ($variant) keeps exact main warning"
        assert_not_contains "Dry-run rollback preview:" "$(cat "$sandbox/out.txt")" "#149: fatal category ($variant) does not emit preview classification lines"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#149: fatal category ($variant) manifest untouched"
        assert_eq "CUSTOM" "$(cat "$target")" "#149: fatal category ($variant) target untouched"
    done
}

# ---------------------------------------------------------------------------
# 150. duplicate preview: duplicates are classified as would-be
#      quarantine/refusal, never grouped or KEPT; main compatibility
#      substrings ("duplicate record", "Dry-run rollback") preserved;
#      duplicate services likewise preview without fatal wording
# ---------------------------------------------------------------------------
test_preview_duplicate_refusal_not_kept() {
    local sandbox manifest target rc
    # Main compatibility fixture: individually valid duplicate file records.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/tsA$sandbox/etc" "$sandbox/backups/tsB$sandbox/etc" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$sandbox/backups/tsA$sandbox/etc/demo.conf"
    echo "ORIGINAL-B" > "$sandbox/backups/tsB$sandbox/etc/demo.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
tgt = f"{sb}/etc/demo.conf"
records = [
    {"target": tgt, "component": "demo", "was_existing": True,
     "backup_path": f"{sb}/backups/tsA{sb}/etc/demo.conf"},
    {"target": tgt, "component": "demo", "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#150: dry-run duplicate preview succeeds (rc=0)"
    assert_contains "duplicate record" "$(cat "$sandbox/out.txt")" "#150: duplicate preview reports duplicate record"
    assert_contains "Dry-run rollback" "$(cat "$sandbox/out.txt")" "#150: duplicate preview carries Dry-run rollback wording"
    assert_contains "record quarantined for manual review" "$(cat "$sandbox/out.txt")" "#150: duplicate preview classifies as would-be quarantine/refusal"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "#150: duplicate preview never classifies as KEPT"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#150: duplicate preview leaves manifest byte-identical"
    assert_eq "CUSTOM" "$(cat "$target")" "#150: duplicate preview leaves target untouched"

    # Component-bearing shared duplicates would otherwise KEPT for the other
    # owner; refusal must preempt the shared KEPT note.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/shared.conf"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$sandbox/backups/manual/shared.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
records = [
    {"target": target, "component": "audio", "components": ["audio", "power"],
     "was_existing": True, "backup_path": backup},
    {"target": target, "component": "power", "components": ["audio", "power"],
     "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#150: dry-run shared-duplicate preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: duplicate record for target $target" "$(cat "$sandbox/out.txt")" "#150: shared-duplicate preview names duplicate target"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "#150: shared-duplicate preview never KEPT"
    assert_not_contains "KEPT SHARED" "$(cat "$sandbox/out.txt")" "#150: shared-duplicate preview never uses real KEPT wording"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#150: shared-duplicate preview avoids fatal wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#150: shared-duplicate preview leaves manifest byte-identical"

    # Duplicate services preview as refusal lines rather than fatal corruption.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
services = [
    {"name": "dup.service", "component": "demo", "was_enabled": False, "was_active": False},
    {"name": "dup.service", "component": "demo", "was_enabled": True, "was_active": True},
]
json.dump({"version": "2.0", "records": [], "services": services, "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#150: dry-run duplicate-service preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: duplicate service record for component demo name dup.service" "$(cat "$sandbox/out.txt")" "#150: duplicate service preview names the duplicate"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#150: duplicate service preview avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#150: duplicate service preview leaves manifest byte-identical"
}

# ---------------------------------------------------------------------------
# 151. quarantined and drifted records preview refusal/quarantine, never
#      KEPT, including a drifted legacy shared record with evidence
# ---------------------------------------------------------------------------
test_preview_quarantine_and_drift_refusal() {
    local sandbox manifest target rc
    # Existing quarantine marker preempts shared release.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/shared.conf"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$sandbox/backups/manual/shared.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1:4]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "backup_path": backup,
    "_rollback_quarantine": {"reason": "duplicate", "key": target}
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#151: dry-run quarantined preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: quarantined record for target $target" "$(cat "$sandbox/out.txt")" "#151: quarantined record preview reports refusal"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "#151: quarantined record is not previewed as KEPT"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#151: quarantined preview avoids fatal wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#151: quarantined preview avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#151: quarantined preview leaves manifest byte-identical"
    assert_eq "CUSTOM" "$(cat "$target")" "#151: quarantined preview leaves target untouched"

    # Drifted shared record preempts release and previews quarantine.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/backups/manual/shared.conf"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" "$sandbox/backups/manual/shared.conf" "$sandbox/etc/elsewhere/shared.conf" << 'EOF'
import json, sys
mp, target, backup, stale = sys.argv[1:5]
json.dump({"version": "2.0", "records": [{
    "target": target, "component": "audio", "components": ["audio", "power"],
    "was_existing": True, "backup_path": backup, "_canonical_key": stale
}], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#151: dry-run drifted preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: target $target changed from its _canonical_key baseline" "$(cat "$sandbox/out.txt")" "#151: drifted record preview reports refusal"
    assert_contains "quarantined for manual review for drift" "$(cat "$sandbox/out.txt")" "#151: drifted record preview says would-be quarantine"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "#151: drifted record is not previewed as KEPT"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#151: drifted preview avoids fatal wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#151: drifted preview avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#151: drifted preview leaves manifest byte-identical"

    # Drifted legacy shared record preempts materialization preview.
    make_sandbox sandbox
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$sandbox/etc/power-exclusive.conf" "record")"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/etc/elsewhere/shared.conf" << 'EOF'
import json, sys
mp, target, stale = sys.argv[1:4]
d = json.load(open(mp))
for r in d["records"]:
    if r["target"] == target:
        r["_canonical_key"] = stale
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$target" "$sandbox/shared.before"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_legacy_shared_rollback "$sandbox" "audio" "$sandbox/out.txt" "1")"
    assert_eq "0" "$rc" "#151: dry-run drifted legacy preview succeeds (rc=0)"
    assert_contains "changed from its _canonical_key baseline" "$(cat "$sandbox/out.txt")" "#151: drifted legacy preview reports drift refusal"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "#151: drifted legacy record is not previewed as KEPT"
    assert_not_contains "legacy shared record" "$(cat "$sandbox/out.txt")" "#151: drift preempts legacy materialization preview"
    assert_not_contains "MATERIALIZED" "$(cat "$sandbox/out.txt")" "#151: drift does not log real materialization"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#151: drifted legacy file untouched"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#151: drifted legacy manifest byte-identical"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#151: drifted legacy record remains legacy"
}

# ---------------------------------------------------------------------------
# 152. legacy materialization preview on a singleton legacy shared record
#      with counterpart evidence (both shared target pairs): exact wording,
#      no mutation, no grouping
# ---------------------------------------------------------------------------
test_preview_legacy_materialization() {
    local kind owner counterpart sandbox target evidence_target rc expected
    for spec in "wp audio power" "modprobe power graphics"; do
        read -r kind owner counterpart <<< "$spec"
        make_sandbox sandbox
        evidence_target="$sandbox/etc/evidence-only.conf"
        target="$(seed_legacy_shared_case "$sandbox" "$kind" "$owner" "false" "$counterpart" "$evidence_target" "record")"
        cp "$target" "$sandbox/shared.before"
        cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
        rc="$(run_legacy_shared_rollback "$sandbox" "$owner" "$sandbox/out.txt" "1")"
        assert_eq "0" "$rc" "#152: dry-run legacy materialization preview ($kind) succeeds (rc=0)"
        expected="Dry-run rollback preview: legacy shared record $target would be KEPT via materialized co-owner $counterpart (evidence: record '$evidence_target' owned by $counterpart); a real rollback would release $owner without touching the file."
        assert_contains "$expected" "$(cat "$sandbox/out.txt")" "#152: legacy materialization preview ($kind) uses exact wording"
        assert_not_contains "MATERIALIZED CO-OWNER" "$(cat "$sandbox/out.txt")" "#152: legacy materialization preview ($kind) does not use real log wording"
        assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#152: legacy materialization preview ($kind) avoids fatal wording"
        assert_file_unchanged "$target" "$sandbox/shared.before" "#152: legacy materialization preview ($kind) leaves file unchanged"
        assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#152: legacy materialization preview ($kind) leaves manifest byte-identical"
        assert_eq 'null|'"$owner"'|False' "$(manifest_shared_summary "$sandbox" "$target")" "#152: legacy materialization preview ($kind) keeps record legacy"
        assert_eq 'null|'"$counterpart"'|False' "$(manifest_shared_summary "$sandbox" "$evidence_target")" "#152: legacy materialization preview ($kind) keeps evidence record unchanged"
        assert_eq "2" "$(manifest_record_count "$sandbox")" "#152: legacy materialization preview ($kind) keeps record count"
    done
}

# ---------------------------------------------------------------------------
# 153. out-of-scope preview note: a legacy shared record with evidence
#      outside ALLOWED_PREFIXES previews as skipped and kept untouched;
#      out-of-scope preempts materialization, no mutation
# ---------------------------------------------------------------------------
test_preview_out_of_scope_note() {
    local sandbox target evidence_target rc
    make_sandbox sandbox
    evidence_target="$sandbox/etc/power-exclusive.conf"
    target="$(seed_legacy_shared_case "$sandbox" "wp" "audio" "false" "power" "$evidence_target" "record")"
    cp "$target" "$sandbox/shared.before"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        unset CHELL_SHARED_WP_SUSPEND_TARGET CHELL_SHARED_MODPROBE_TARGET
        export CROS_ENABLEMENT_WP_SUSPEND_TARGET="$2/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
        export CROS_ENABLEMENT_MODPROBE_TARGET="$2/etc/modprobe.d/99-hp-chell-power.conf"
        export CROS_ENABLEMENT_ALLOWED_PREFIXES="/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "#153: out-of-scope dry-run preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: record $target would be skipped as out-of-scope and kept untouched." "$(cat "$sandbox/out.txt")" "#153: out-of-scope preview uses exact note"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/out.txt")" "#153: out-of-scope record is not previewed as KEPT"
    assert_not_contains "legacy shared record" "$(cat "$sandbox/out.txt")" "#153: out-of-scope preempts materialization preview"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#153: out-of-scope preview avoids fatal wording"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#153: out-of-scope preview leaves file unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#153: out-of-scope preview leaves manifest byte-identical"
    assert_eq 'null|audio|False' "$(manifest_shared_summary "$sandbox" "$target")" "#153: out-of-scope preview leaves legacy record unchanged"
}

# ---------------------------------------------------------------------------
# 154. non-object service preview: per-record service failure note once
#      (partial rollback), not fatal-before-modifying; valid shared
#      sibling still previews; real rollback fails rc=1, keeps the
#      malformed service entry, and still releases the sibling
# ---------------------------------------------------------------------------
test_preview_nondict_service() {
    local sandbox manifest target rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    printf 'ORIGINAL-SHARED\n' > "$sandbox/backups/manual/shared.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sandbox = sys.argv[1], sys.argv[2]
records = [
    {"target": f"{sandbox}/etc/shared.conf", "component": "other", "components": ["other", "demo"], "was_existing": True, "backup_path": f"{sandbox}/backups/manual/shared.conf"},
]
json.dump({"version": "2.0", "records": records, "services": ["bogus-service"], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$sandbox/etc/shared.conf" "$sandbox/shared.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#154: dry-run non-object service preview succeeds (rc=0)"
    assert_contains "malformed service entry (not an object) would fail a real rollback (service failure counted, malformed service record kept)" "$(cat "$sandbox/out.txt")" "#154: dry-run previews the non-object service as a counted, kept service failure"
    assert_contains "valid services and sibling records may still be processed and persisted (partial rollback)" "$(cat "$sandbox/out.txt")" "#154: dry-run previews the non-object service as partial, not fatal"
    assert_contains "Dry-run rollback preview: shared record $target would be KEPT for other owners (other) after releasing demo; the file would be left in place." "$(cat "$sandbox/out.txt")" "#154: dry-run still previews the valid shared sibling"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#154: non-object service preview does not use the fatal-before-modifying wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#154: non-object service preview does not use the fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#154: dry-run leaves the manifest byte-identical"
    assert_file_unchanged "$target" "$sandbox/shared.before" "#154: dry-run leaves the shared file unchanged"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#154: real rollback fails on the non-object service (rc=1)"
    assert_eq "CUSTOM-SHARED" "$(cat "$target")" "#154: real rollback keeps the shared file for the other owner"
    assert_eq '["other"]|other|True' "$(manifest_shared_summary "$sandbox" "$target")" "#154: real rollback still releases demo from the shared sibling"
    assert_eq '["bogus-service"]' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["services"]))' "$manifest")" "#154: real rollback keeps the malformed service entry"
}

# ---------------------------------------------------------------------------
# 155. malformed-components preview attribution edge cases: component
#      validation runs before owner-list parsing (real loop order), so an
#      invalid/missing/empty legacy component fails every component even
#      when "components" is malformed; a valid component keeps
#      attributed/unattributed malformed-components semantics; all
#      previewable without the fatal corrupt warning. Includes one real
#      rollback parity check (rc=1, record kept untouched).
# ---------------------------------------------------------------------------
test_preview_malformed_components_attribution_edge() {
    local edge sandbox manifest target rc
    # Normal attributed malformed components.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/shared.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [{
    "target": sys.argv[2], "component": "demo", "components": [123],
    "was_existing": True, "backup_path": ""
}], "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#155: attributed malformed-components preview succeeds (rc=0)"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "#155: attributed malformed components preview as per-record failure"
    assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#155: attributed malformed components preview partial rollback"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#155: attributed malformed preview avoids fatal wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#155: attributed malformed preview avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#155: attributed malformed preview leaves manifest byte-identical"

    # Edge: missing/empty/numeric legacy component with malformed components
    for edge in missing empty numeric; do
        make_sandbox sandbox
        manifest="$sandbox/manifest/install-manifest.json"
        target="$sandbox/etc/${edge}.conf"
        mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
        echo "CUSTOM" > "$target"
        python3 - "$manifest" "$target" "$edge" << 'EOF'
import json, sys
mp, target, edge = sys.argv[1:4]
rec = {"target": target, "components": [123], "was_existing": True, "backup_path": ""}
if edge == "empty":
    rec["component"] = ""
elif edge == "numeric":
    rec["component"] = 123
json.dump({"version": "2.0", "records": [rec], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
        cp "$manifest" "$sandbox/manifest.before"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export DRY_RUN=1
            source "$1/lib/backup.sh"
            rollback_component "demo"
        ')"
        assert_eq "0" "$rc" "#155: malformed components edge ($edge) preview succeeds (rc=0)"
        assert_contains "component is not a non-empty string" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) previews component validation failure first"
        assert_contains "would fail a real rollback for every component and be kept" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) previews as failure for every component"
        assert_contains "partial rollback" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) previews partial rollback"
        assert_not_contains "components is not a list of non-empty strings" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) does not reach components parsing after invalid legacy component"
        assert_not_contains "is not attributed to demo" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) is not previewed as unattributed/no-fail"
        assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) avoids fatal wording"
        assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#155: malformed components edge ($edge) avoids fatal corrupt wording"
        assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#155: malformed components edge ($edge) leaves manifest byte-identical"
    done

    # Real rollback parity for one edge (last loop case: numeric component
    # plus malformed components): fails every component and keeps the record.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/real.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#155: real rollback fails on invalid legacy component + malformed components (rc=1)"
    assert_eq "CUSTOM" "$(cat "$target")" "#155: real rollback keeps the invalid-component record's target untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#155: real rollback keeps the invalid-component record"
    assert_eq "[123]|123|True" "$(manifest_shared_summary "$sandbox" "$target")" "#155: real rollback keeps the malformed record unchanged"
    assert_contains "malformed record (component is not a non-empty string)" "$(cat "$sandbox/real.txt")" "#155: real rollback reports component validation before components parsing"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#155: real rollback leaves the malformed manifest byte-identical"

    # target_comp "all" also validates the legacy component first: missing
    # legacy component still fails every component before "components"
    # parsing, so it is not attributed as a components-malformed failure.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/all.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [{
    "target": sys.argv[2], "components": [123],
    "was_existing": True, "backup_path": ""
}], "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "#155: invalid legacy component all-rollback preview succeeds (rc=0)"
    assert_contains "component is not a non-empty string" "$(cat "$sandbox/out.txt")" "#155: all previews invalid legacy component failure"
    assert_contains "would fail a real rollback for every component and be kept" "$(cat "$sandbox/out.txt")" "#155: all invalid legacy component fails every component"
    assert_not_contains "components is not a list of non-empty strings" "$(cat "$sandbox/out.txt")" "#155: all does not reach malformed components after invalid legacy component"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#155: all invalid-component preview avoids fatal corrupt wording"

    # Standalone invalid/missing legacy component with valid components:
    # previewable per-record failure for every component, not fatal corrupt.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/nocomp.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    python3 - "$manifest" "$target" << 'EOF'
import json, sys
json.dump({"version": "2.0", "records": [{
    "target": sys.argv[2], "components": ["demo"],
    "was_existing": True, "backup_path": ""
}], "services": [], "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#155: missing legacy component preview succeeds (rc=0)"
    assert_contains "component is not a non-empty string" "$(cat "$sandbox/out.txt")" "#155: missing legacy component preview names the malformed field"
    assert_contains "would fail a real rollback for every component and be kept" "$(cat "$sandbox/out.txt")" "#155: missing legacy component previews as failure for every component"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/out.txt")" "#155: missing legacy component avoids fatal wording"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/out.txt")" "#155: missing legacy component avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#155: missing legacy component preview leaves manifest byte-identical"
}

# ---------------------------------------------------------------------------
# 156. preview effective-key duplicate parity: a drifted baseline (old key)
#      plus a live-collision record without a baseline are NOT duplicate
#      targets in real rollback after protective baseline fill in memory;
#      preview mirrors that (drift refusal for A, no duplicate label for B),
#      mutates nothing, and real rollback drifts A, restores/drops B, rc=1
# ---------------------------------------------------------------------------
test_preview_effective_key_duplicate_parity() {
    local sandbox manifest target backup_a backup_b stale rc counts
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    target="$sandbox/etc/demo.conf"
    backup_a="$sandbox/backups/manual/a-demo.conf"
    backup_b="$sandbox/backups/manual/b-demo.conf"
    stale="$sandbox/etc/old-demo.conf"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/manifest"
    echo "CUSTOM" > "$target"
    echo "ORIGINAL-A" > "$backup_a"
    echo "ORIGINAL-B" > "$backup_b"
    python3 - "$manifest" "$target" "$backup_a" "$backup_b" "$stale" << 'EOF'
import json, sys
mp, target, backup_a, backup_b, stale = sys.argv[1:6]
records = [
    {"target": target, "component": "demo", "components": ["demo"],
     "was_existing": True, "backup_path": backup_a, "_canonical_key": stale},
    {"target": target, "component": "demo", "components": ["demo"],
     "was_existing": True, "backup_path": backup_b},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    cp "$target" "$sandbox/target.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/dry.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#156: dry-run effective-key collision preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: target $target changed from its _canonical_key baseline" "$(cat "$sandbox/dry.txt")" "#156: drifted-baseline record previews drift refusal"
    assert_contains "quarantined for manual review for drift" "$(cat "$sandbox/dry.txt")" "#156: drifted-baseline preview names would-be quarantine"
    assert_not_contains "duplicate record" "$(cat "$sandbox/dry.txt")" "#156: live-collision record with distinct effective keys is not previewed as duplicate"
    assert_not_contains "would be KEPT" "$(cat "$sandbox/dry.txt")" "#156: preview does not falsely classify the collision as kept"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/dry.txt")" "#156: effective-key preview avoids fatal corrupt wording"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/dry.txt")" "#156: effective-key preview avoids fatal-before-modifying wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#156: dry-run leaves manifest byte-identical (no baseline fill persisted)"
    assert_file_unchanged "$target" "$sandbox/target.before" "#156: dry-run leaves target untouched"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/real.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "1" "$rc" "#156: real rollback fails on the drifted record (rc=1)"
    assert_eq "ORIGINAL-B" "$(cat "$target")" "#156: real rollback restores the effective-key-distinct record's backup"
    assert_contains "changed during rollback" "$(cat "$sandbox/real.txt")" "#156: real rollback reports drift refusal"
    assert_not_contains "duplicate record for target" "$(cat "$sandbox/real.txt")" "#156: real rollback does not classify the effective-key-distinct pair as duplicates"
    counts="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["records"]; print(len(r), sum(1 for x in r if isinstance(x, dict) and isinstance(x.get("_rollback_quarantine"), dict) and x["_rollback_quarantine"].get("reason") == "drift"), sum(1 for x in r if isinstance(x, dict) and x.get("backup_path") == sys.argv[2]))' "$manifest" "$backup_a")"
    assert_eq "1 1 1" "$counts" "#156: real rollback keeps only the drifted record quarantined"
}

# ---------------------------------------------------------------------------
# 157. preview duplicate service/group scope: duplicate services for
#      another component are skipped by real rollback and stay silent in
#      preview (all still reports them); duplicate groups are never
#      processed by rollback_component, so preview emits only a neutral
#      manifest-validation note without claiming rollback refusal/failure,
#      and real rollback succeeds leaving groups untouched
# ---------------------------------------------------------------------------
test_preview_service_group_duplicate_scope() {
    local sandbox manifest rc
    # Cross-component duplicate services: target demo, duplicates under other.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
services = [
    {"name": "dup.service", "component": "other", "was_enabled": False, "was_active": False},
    {"name": "dup.service", "component": "other", "was_enabled": True, "was_active": True},
]
json.dump({"version": "2.0", "records": [], "services": services, "groups": []}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/dry.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#157: cross-component duplicate service preview succeeds (rc=0)"
    assert_not_contains "duplicate service record" "$(cat "$sandbox/dry.txt")" "#157: duplicate service for another component is not previewed as this component's refusal"
    assert_not_contains "fail the rollback" "$(cat "$sandbox/dry.txt")" "#157: cross-component duplicate service preview does not claim rollback failure"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#157: cross-component duplicate service preview leaves manifest byte-identical"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/all.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "all"
    ')"
    assert_eq "0" "$rc" "#157: duplicate service all-component preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: duplicate service record for component other name dup.service" "$(cat "$sandbox/all.txt")" "#157: duplicate service preview still reports when target_comp is all"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#157: duplicate service all-component preview leaves manifest byte-identical"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/real.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#157: real rollback ignores duplicate services for another component (rc=0)"
    assert_not_contains "duplicate service record" "$(cat "$sandbox/real.txt")" "#157: real rollback does not report the other-component duplicate"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#157: real rollback leaves the other-component duplicate services untouched"

    # Duplicate group records: rollback never processes groups; preview note
    # is neutral and real rollback succeeds leaving both copies untouched.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/manifest"
    python3 - "$manifest" << 'EOF'
import json, sys
groups = [
    {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": False},
    {"group": "cros-testgrp", "user": "testuser", "component": "demo", "was_member": True},
]
json.dump({"version": "2.0", "records": [], "services": [], "groups": groups}, open(sys.argv[1], "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/dry.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#157: duplicate group preview succeeds (rc=0)"
    assert_contains "Dry-run rollback preview: duplicate group record for component demo group cros-testgrp user testuser" "$(cat "$sandbox/dry.txt")" "#157: duplicate group preview emits the neutral note"
    assert_contains "rollback does not process groups" "$(cat "$sandbox/dry.txt")" "#157: duplicate group note states rollback does not process groups"
    assert_not_contains "a real rollback would refuse" "$(cat "$sandbox/dry.txt")" "#157: duplicate group note does not claim rollback refusal"
    assert_not_contains "fail the rollback" "$(cat "$sandbox/dry.txt")" "#157: duplicate group note does not claim rollback failure"
    assert_not_contains "manual repair" "$(cat "$sandbox/dry.txt")" "#157: duplicate group note does not claim rollback quarantine/manual repair"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/dry.txt")" "#157: duplicate group preview avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#157: duplicate group preview leaves manifest byte-identical"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/real.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#157: real rollback ignores duplicate groups (rc=0)"
    assert_not_contains "duplicate group record" "$(cat "$sandbox/real.txt")" "#157: real rollback never reports duplicate groups as rollback failures"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#157: real rollback leaves duplicate group records untouched"
}

# ---------------------------------------------------------------------------
# 158. preview path-unusable preemption: _path_unusable targets/backup_paths
#      are isolated as unpreviewable ValueError before quarantine, duplicate
#      and drift classification (no raw NUL stdout, no false refusal lines);
#      previewable records with malformed schema fields fail those real-loop
#      validations before quarantine too
# ---------------------------------------------------------------------------
test_preview_path_unusable_preemption() {
    local sandbox manifest rc
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
target_dup = f"{sb}/etc/dup\x00.conf"
target_quarantine = f"{sb}/etc/q\x00.conf"
target_drift = f"{sb}/etc/drift\x00.conf"
records = [
    {"target": target_dup, "component": "demo", "components": ["demo"],
     "was_existing": True, "backup_path": ""},
    {"target": target_dup, "component": "demo", "components": ["demo"],
     "was_existing": True, "backup_path": ""},
    {"target": target_quarantine, "component": "demo", "components": ["demo"],
     "was_existing": True, "backup_path": "",
     "_rollback_quarantine": {"reason": "duplicate", "key": target_quarantine}},
    {"target": target_drift, "component": "demo", "components": ["demo"],
     "was_existing": True, "backup_path": "",
     "_canonical_key": f"{sb}/etc/old-drift.conf"},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/dry.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#158: NUL-target preview succeeds (rc=0)"
    assert_contains "unpreviewable record (ValueError)" "$(cat "$sandbox/dry.txt")" "#158: NUL targets are isolated as unpreviewable ValueError"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/dry.txt")" "#158: NUL target failures are attributed to the component"
    assert_not_contains "duplicate record for target" "$(cat "$sandbox/dry.txt")" "#158: NUL duplicate targets are not classified as duplicates"
    assert_not_contains "quarantined record for target" "$(cat "$sandbox/dry.txt")" "#158: NUL quarantined targets are not classified as quarantine refusals"
    assert_not_contains "changed from its _canonical_key baseline" "$(cat "$sandbox/dry.txt")" "#158: NUL drifted targets are not classified as drift refusals"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/dry.txt")" "#158: NUL-target preview avoids fatal corrupt wording"
    assert_not_contains "before modifying any files" "$(cat "$sandbox/dry.txt")" "#158: NUL-target preview avoids fatal-before-modifying wording"
    if python3 -c 'import sys; sys.exit(0 if b"\x00" not in open(sys.argv[1], "rb").read() else 1)' "$sandbox/dry.txt"; then
        ok
    else
        fail "#158: NUL-target preview stdout contains no raw NUL bytes"
    fi
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#158: NUL-target preview leaves manifest byte-identical"

    # Quarantined record with non-boolean was_existing: real loop validates
    # was_existing before the quarantine marker, so preview isolates it as
    # unpreviewable rather than claiming a quarantine refusal.
    make_sandbox sandbox
    manifest="$sandbox/manifest/install-manifest.json"
    mkdir -p "$sandbox/etc" "$sandbox/manifest"
    python3 - "$manifest" "$sandbox" << 'EOF'
import json, sys
mp, sb = sys.argv[1:3]
target = f"{sb}/etc/qbad.conf"
record = {
    "target": target, "component": "demo", "components": ["demo"],
    "was_existing": 1, "backup_path": "",
    "_rollback_quarantine": {"reason": "duplicate", "key": target},
    "_canonical_key": target,
}
json.dump({"version": "2.0", "records": [record], "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$manifest" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/dry.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "#158: quarantined malformed-was_existing preview succeeds (rc=0)"
    assert_contains "unpreviewable record (ValueError)" "$(cat "$sandbox/dry.txt")" "#158: quarantined malformed was_existing fails schema validation first"
    assert_not_contains "quarantined record for target" "$(cat "$sandbox/dry.txt")" "#158: quarantined malformed was_existing is not previewed as quarantine refusal"
    assert_not_contains "corrupt or unreadable" "$(cat "$sandbox/dry.txt")" "#158: quarantined malformed was_existing preview avoids fatal corrupt wording"
    assert_file_unchanged "$manifest" "$sandbox/manifest.before" "#158: quarantined malformed was_existing preview leaves manifest byte-identical"
}

# ---------------------------------------------------------------------------
# Graphics/audio installer real-flow test helpers: sandbox sudo/systemctl
# stubs, strict systemctl query tokens (enabled/disabled with rc0/rc1,
# active/inactive with rc0/rc3, absent with rc4 not-found/inactive), and a
# runner for the real scripts/fix-graphics.sh with CROS_ENABLEMENT_* seams
# and the #42 mutation gate explicitly opted in.
# ---------------------------------------------------------------------------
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

write_noop_service_writer_sudo_stub() {
    # $1=sandbox — sudo python3 succeeds without running only the
    # manifest_add_service append writer (a rc0/no-record helper bug or
    # broken wrapper), simulating a capture that reports success without
    # persisting a service record. All other commands pass through.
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
    case "$*" in
        *'data["services"].append'*)
            exit 0
            ;;
    esac
fi
exec "$@"
EOF
    chmod +x "$1/stub/sudo"
}

write_failing_marker_cat_sudo_stub() {
    # $1=sandbox $2=pending marker path — sudo fails only
    # `cat <pending-marker>` (the durable pending-uninstall state read);
    # everything else passes through. Simulates a marker that exists as
    # a regular file but cannot be read.
    cat > "$1/stub/sudo" << EOF
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do
    case "\$1" in
        -n | -E | -H) shift ;;
        -u | --user) shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "\$1"; shift ;;
        *) break ;;
    esac
done
if [ "\${1:-}" = "cat" ] && [ "\${2:-}" = "$2" ]; then
    echo "stub sudo: simulated pending-marker read failure" >&2
    exit 1
fi
exec "\$@"
EOF
    chmod +x "$1/stub/sudo"
}

write_root_escalating_sudo_stub() {
    # $1=sandbox — sudo façade for unprivileged permission-hidden tests:
    # non-systemctl commands run through real sudo -n (so path_absent /
    # manifest_python sudo probes really run as root), while systemctl is
    # routed to the sandbox stateful stub as the invoking user.
    cat > "$1/stub/sudo" << EOF
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do
    case "\$1" in
        -n | -E | -H) shift ;;
        -u | --user) shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "\$1"; shift ;;
        *) break ;;
    esac
done
if [ "\${1:-}" = "systemctl" ]; then
    shift
    exec "$1/stub/systemctl" "\$@"
fi
exec /usr/bin/sudo -n "\$@"
EOF
    chmod +x "$1/stub/sudo"
}

setup_graphics_harness() {
    # $1=sandbox — dirs, a nomodeset GRUB file, an empty cmdline, and PATH
    # stubs for every privileged/display helper the real configure flow
    # can reach (sudo passthrough, systemctl/update-grub/initramfs and
    # the DPMS-cycle helpers).
    local sandbox="$1"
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
    # Query-aware systemctl stub with documented strict-query tokens: the
    # unit "exists" (cat succeeds) but is disabled (rc1 + token) and
    # inactive (rc3 + token), so strict manifest_add_service capture records
    # False|False; mutations (enable/disable/start/stop/daemon-reload)
    # succeed.
    cat > "$sandbox/stub/systemctl" << 'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    cat) exit 0 ;;
    is-enabled)
        echo disabled
        exit 1
        ;;
    is-active)
        echo inactive
        exit 3
        ;;
    is-failed | status) exit 1 ;;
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

set_graphics_systemd_state() {
    # $1=sandbox $2=exists $3=enabled $4=active — presence flags for the
    # stateful systemctl stub (all three are plain files under systemd/).
    local sandbox="$1" exists="$2" enabled="$3" active="$4" name
    mkdir -p "$sandbox/systemd"
    for name in exists enabled active; do
        rm -f "$sandbox/systemd/$name"
    done
    if [ "$exists" -eq 1 ]; then : > "$sandbox/systemd/exists"; fi
    if [ "$enabled" -eq 1 ]; then : > "$sandbox/systemd/enabled"; fi
    if [ "$active" -eq 1 ]; then : > "$sandbox/systemd/active"; fi
}

graphics_systemd_flags() {
    # $1=sandbox; prints "exists/enabled/active" as 0/1 flags.
    local sandbox="$1" flags="" name flag
    for name in exists enabled active; do
        if [ -f "$sandbox/systemd/$name" ]; then
            flag=1
        else
            flag=0
        fi
        flags="${flags:+$flags/}$flag"
    done
    printf '%s\n' "$flags"
}

assert_graphics_systemd_state() {
    # $1=sandbox $2=exists $3=enabled $4=active $5=message
    assert_eq "$2/$3/$4" "$(graphics_systemd_flags "$1")" "$5"
}

graphics_service_mutations() {
    # $1=sandbox; prints the unit-state mutation calls from the stateful
    # systemctl stub log (queries and daemon-reload are not mutations).
    grep -E '^(enable|disable|start|stop)( |$)' "$1/systemd/calls.log" 2> /dev/null || true
}

setup_graphics_harness_stateful() {
    # $1=sandbox — setup_graphics_harness plus a stateful systemctl stub.
    # Unit state lives in $sandbox/systemd/{exists,enabled,active}
    # (presence = true) and every call is appended to
    # $sandbox/systemd/calls.log. Defaults: unit exists, disabled,
    # inactive. Query verbs emit the documented rc+stdout tokens main's
    # systemctl_query_state requires (absent is rc4 not-found / rc4
    # inactive). The stub is reached through the sudo passthrough
    # (write_generic_sudo_stub) via PATH, so state mutations performed by
    # rollback and by the legacy cleanup are both observed. Optional
    # markers under $sandbox/systemd/: query_unknown makes both query
    # verbs return mismatched rc/token pairs that classify unknown while
    # leaving enable independent; daemon_reload_fail fails daemon-reload
    # with stderr; enable_fail fails enable with a conflicting-wants error.
    local sandbox="$1"
    setup_graphics_harness "$sandbox"
    mkdir -p "$sandbox/systemd"
    : > "$sandbox/systemd/calls.log"
    set_graphics_systemd_state "$sandbox" 1 0 0
    cat > "$sandbox/stub/systemctl" << EOF
#!/usr/bin/env bash
state_dir="$sandbox/systemd"
printf '%s\n' "\$*" >> "\$state_dir/calls.log"
case "\${1:-}" in
    cat)
        if [ -f "\$state_dir/exists" ]; then
            printf '[Unit]\nDescription=stateful systemctl stub\n'
            exit 0
        fi
        exit 1
        ;;
    is-enabled)
        if [ -f "\$state_dir/query_unknown" ]; then
            printf 'not-found\n'
            exit 0
        fi
        if [ ! -f "\$state_dir/exists" ]; then
            printf 'not-found\n'
            exit 4
        fi
        if [ -f "\$state_dir/enabled" ]; then
            printf 'enabled\n'
            exit 0
        fi
        printf 'disabled\n'
        exit 1
        ;;
    is-active)
        if [ -f "\$state_dir/query_unknown" ]; then
            printf 'inactive\n'
            exit 0
        fi
        if [ ! -f "\$state_dir/exists" ]; then
            printf 'inactive\n'
            exit 4
        fi
        if [ -f "\$state_dir/active" ]; then
            printf 'active\n'
            exit 0
        fi
        printf 'inactive\n'
        exit 3
        ;;
    is-failed)
        exit 1
        ;;
    status)
        if [ -f "\$state_dir/active" ]; then exit 0; fi
        exit 1
        ;;
    enable)
        # Model real systemd: enabling a unit systemd cannot see fails.
        if [ ! -f "\$state_dir/exists" ]; then
            echo "Failed to enable unit: Unit file chell-cdclk-fix.service does not exist." >&2
            exit 1
        fi
        # Optional failure injection (e.g. a conflicting wants symlink).
        if [ -f "\$state_dir/enable_fail" ]; then
            echo "Failed to enable unit: simulated wants-symlink conflict" >&2
            exit 1
        fi
        : > "\$state_dir/enabled"
        ;;
    disable)
        if [ "\${2:-}" = "--now" ]; then
            rm -f "\$state_dir/enabled" "\$state_dir/active"
        else
            rm -f "\$state_dir/enabled"
        fi
        ;;
    start)
        : > "\$state_dir/active"
        ;;
    stop)
        rm -f "\$state_dir/active"
        ;;
    daemon-reload)
        if [ -f "\$state_dir/daemon_reload_fail" ]; then
            echo "Failed to reload systemd: simulated reload failure" >&2
            exit 1
        fi
        :
        ;;
    *)
        :
        ;;
esac
EOF
    chmod +x "$sandbox/stub/systemctl"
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
        CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="$sandbox/" \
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

seed_graphics_corrupt_unrelated_record() {
    # $1=sandbox — seed a manifest whose only file record has a malformed
    # "components" value (a string) for an unrelated target. Scoped file
    # writers tolerate it; the global service-state validation rejects it.
    local sandbox="$1"
    sudo mkdir -p "$sandbox/manifest"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
data = {"version": "2.0", "records": [
    {"target": target, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""}
], "services": [], "groups": []}
json.dump(data, open(mp, "w"), indent=2)
EOF
}

repair_graphics_unrelated_record() {
    # $1=sandbox — turn the seeded unrelated malformed record's
    # "components" into a valid owner list.
    local sandbox="$1"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
data = json.load(open(mp))
for r in data["records"]:
    if isinstance(r, dict) and r.get("target") == target:
        r["components"] = ["audio"]
json.dump(data, open(mp, "w"), indent=2)
EOF
}

# ---------------------------------------------------------------------------
# 159. graphics skip-path dependency registration (fix-graphics.sh else
#     branch sequence): power deployed the modprobe file first, graphics
#     finds correct content and registers as dependency co-owner only
#     because the file is already tracked; a power-only uninstall then
#     keeps the file. An untracked correct file stays unclaimed.
# ---------------------------------------------------------------------------
test_shared_graphics_skip_registration() {
    local sandbox
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"

    # Power deploys first (file absent at backup time).
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/shared.conf" "power"
    '
    echo "CUSTOM-POWER" > "$sandbox/etc/shared.conf"

    # Graphics skip-path sequence, mirroring fix-graphics.sh: content is
    # already correct, so no deploy — register dependency ownership only
    # if the target is already tracked (register_dependency_if_tracked
    # returns rc0 when registered; rc1 untracked stays unclaimed).
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        register_rc=0
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics" || register_rc=$?
        [ "$register_rc" -eq 0 ]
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
    make_sandbox sandbox
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "CUSTOM-USER" > "$sandbox/etc/shared.conf"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        register_rc=0
        register_dependency_if_tracked "$2/etc/shared.conf" "graphics" || register_rc=$?
        [ "$register_rc" -eq 1 ]
    '

    assert_eq "CUSTOM-USER" "$(cat "$sandbox/etc/shared.conf")" "graphics skip untracked: user file untouched"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "graphics skip untracked: no manifest record must be created"; fi
}

# ---------------------------------------------------------------------------
# 160. real graphics skip branch with an unrelated malformed record:
#     power sole owner + unrelated malformed "components" must not block
#     graphics dependency registration; a power-only rollback then keeps
#     the file
# ---------------------------------------------------------------------------
test_graphics_real_skip_unrelated_malformed() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    # Pre-create the service file AND a matching service-state record, and
    # report the unit as enabled, so the default flow skips
    # install_autofix_service (step 4 re-enters when the file/record is
    # missing OR the unit is not enabled). This test proves scoped dependency
    # registration with an unrelated malformed owners record; service-state
    # capture intentionally aborts on globally untrusted ownership (covered
    # by #184), and a missing record or disabled unit now triggers that
    # re-capture (covered by #190/#192), which would otherwise end the run
    # before the assertions.
    : > "$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    set_graphics_systemd_state "$sandbox" 1 1 0
    local target="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    seed_power_modprobe "$sandbox"
    assert_eq '["power"]|power|False' "$(manifest_shared_summary "$sandbox" "$target")" "real graphics skip setup: power sole owner"

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/unrelated.conf" "$sandbox/etc/systemd/system/chell-cdclk-fix.service" << 'EOF'
import json, sys
mp, unrelated, service = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(mp))
d["records"].append({"target": unrelated, "component": "audio", "components": "power", "was_existing": True, "backup_path": ""})
d.setdefault("services", []).append({
    "name": "chell-cdclk-fix.service", "component": "graphics",
    "was_enabled": False, "was_active": False,
})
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
# 161. real graphics skip branch corrupt-for-target (matching malformed
#     "components", and a non-object record): registration is fatal
#     BEFORE the GRUB edit (modprobe block runs first) — rc!=0, no
#     success line, GRUB and manifest byte-identical, owners unchanged
# ---------------------------------------------------------------------------
test_graphics_real_corrupt_for_target_preflight() {
    local sandbox target rc mode
    for mode in malformed nondict; do
        make_sandbox sandbox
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
# 162. real graphics skip branch, untracked correct-content file: rc=0,
#     no record created for the shared target, file stays user-owned
# ---------------------------------------------------------------------------
test_graphics_real_untracked_correct_unclaimed() {
    local sandbox
    make_sandbox sandbox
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
# 163. real graphics deploy branch: shared target absent — deployed
#     content equals power's modprobe.d file, sole-owner graphics record
# ---------------------------------------------------------------------------
test_graphics_real_deploy_branch() {
    local sandbox
    make_sandbox sandbox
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
# 164. real graphics transient registration write failure: stub sudo
#     fails the manifest writer (python3) for the registration call —
#     rc!=0, no success, GRUB/manifest untouched; stub removed, rerun
#     succeeds and appends graphics as co-owner (retry proof)
# ---------------------------------------------------------------------------
test_graphics_real_transient_write_failure_retry() {
    local sandbox
    make_sandbox sandbox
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
# 165. real graphics uninstall failure: tracked service/script records
#     with missing backups — rc!=0, no success line, neither file is
#     deleted by the fallback, records retained for retry
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_failure_keeps_files() {
    local sandbox
    make_sandbox sandbox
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
# 166. real graphics uninstall success: tracked service (was_existing)
#     restored from backup, tracked script (new) removed, rc=0; and the
#     untracked fallback still removes files no manifest records
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_success() {
    local sandbox
    make_sandbox sandbox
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
    make_sandbox sandbox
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
# 167. audio deploy_wireplumber (sourced, real function): a manifest-write
#     failure in the aware/back-up step makes it return nonzero; with the
#     stub removed it deploys both configs (the suspend config to the
#     CHELL_SHARED_WP_SUSPEND_TARGET sandbox path) and returns 0
# ---------------------------------------------------------------------------
test_audio_deploy_wireplumber_failure() {
    local sandbox
    make_sandbox sandbox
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
    assert_eq "NOMANIFEST" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf")" "audio deploy_wireplumber failure mid-state: no manifest created (AVS target has no record)"
    assert_eq "NOMANIFEST" "$(manifest_shared_summary "$sandbox" "$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf")" "audio deploy_wireplumber failure mid-state: no manifest created (suspend target has no record)"

    write_generic_sudo_stub "$sandbox"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" "$snippet")"
    assert_eq "0" "$rc" "audio deploy_wireplumber success: rc=0 after stub removal"
    assert_file_unchanged "$sandbox/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf" "$REPO_ROOT/power/wireplumber/50-disable-suspend.conf" "audio deploy_wireplumber success: suspend config deployed to the shared target"
    assert_file_unchanged "$sandbox/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf" "$REPO_ROOT/audio/wireplumber/50-avs-chell.conf" "audio deploy_wireplumber success: AVS config deployed beside it"
}

# ---------------------------------------------------------------------------
# 168. drift guard: runtime-derived (lib defaults, no hardcoded paths in
#     the guard) — each installer must deploy the shared targets via the
#     CHELL_SHARED_* constants, and no installer may carry a literal
#     shared-target path: a one-sided edit that changes a lib default
#     (or reintroduces a literal) makes the literal reappear here
# ---------------------------------------------------------------------------
test_shared_target_drift_guard() {
    local sandbox
    make_sandbox sandbox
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
# 169. real graphics uninstall retry after partial rollback failure: the
#     GRUB record's backup is missing on run 1 (its rollback fails) while
#     the service/script rollbacks succeed and their records are dropped
#     (rollback persists successes). On run 1 the pending-uninstall
#     marker retains the then-tracked targets, so run 2 must not
#     fallback-rm the restored service/script originals.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_retry_partial_failure() {
    local sandbox
    make_sandbox sandbox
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
    assert_contains "was tracked when a previous uninstall attempt started (pending marker)" "$(cat "$sandbox/out.txt")" "uninstall retry run 2: pre-existing marker branch protects the restored originals"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$grub_file")" "uninstall retry run 2: GRUB record dropped"
    if [ ! -e "$marker" ]; then ok; else fail "uninstall retry run 2: pending-uninstall marker cleared on success"; fi
}

# ---------------------------------------------------------------------------
# 170. real graphics uninstall with a missing lib/backup.sh (logger only):
#     rc!=0, no success line, pre-existing service/script files intact
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_missing_lib() {
    local sandbox
    make_sandbox sandbox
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
        CROS_ENABLEMENT_ALLOWED_PREFIXES="$sandbox/" \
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
# 171. real graphics --dry-run previews: (a) skip-branch corrupt-for-target
#     previews with a warning instead of aborting (rc=0, GRUB/manifest
#     byte-identical); (b) deploy-branch absent target previews without
#     deploying anything
# ---------------------------------------------------------------------------
test_graphics_real_dry_run_previews() {
    local sandbox
    make_sandbox sandbox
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

    make_sandbox sandbox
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
# 172. real graphics deploy branch with a failing manifest writer (stub
#     sudo python3): the aware failure aborts BEFORE the GRUB edit —
#     rc!=0, no success, GRUB byte-identical, target absent, no record
# ---------------------------------------------------------------------------
test_graphics_real_deploy_aware_failure_pre_grub() {
    local sandbox
    make_sandbox sandbox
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
    assert_eq "NOMANIFEST" "$(manifest_shared_summary "$sandbox" "$target")" "deploy-branch aware failure: no manifest/record created for the shared target"
}

# ---------------------------------------------------------------------------
# 173. real graphics with a corrupt GRUB record (malformed "components"):
#     the modprobe skip branch registers graphics first (owners become
#     [power, graphics] — a pinned side effect), then the GRUB aware
#     backup aborts before the sed (rc!=0, GRUB byte-identical). After
#     fixing the GRUB record, a rerun succeeds and strips GRUB with
#     owners unchanged.
# ---------------------------------------------------------------------------
test_graphics_real_grub_corrupt_post_modprobe_retry() {
    local sandbox
    make_sandbox sandbox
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
# 174. real graphics uninstall with the pending-uninstall marker path
#     pre-created as a directory: the marker write fails while tracked
#     service/script targets are at stake, so the uninstall must abort
#     BEFORE rollback — rc!=0, no success line, records and CUSTOM
#     files untouched (rollback never ran)
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_marker_write_failure_aborts() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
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
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "marker-is-a-directory uninstall: no service mutation before the abort"
}

# ---------------------------------------------------------------------------
# 175. real graphics uninstall with a non-dict sibling record: every
#      trackedness query returns rc>1 (corrupt-for-every-query), so BOTH
#      script/service paths must still enter the pending marker. The
#      partial rollback restores the tracked originals and drops their
#      records, then fails on the non-dict record. After repairing the
#      manifest, the retry's rc=1 queries must not fallback-delete the
#      restored originals; success clears the marker.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_nondict_partial_repair_retry() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    cp "$service_file" "$sandbox/service.original"
    cp "$script_file" "$sandbox/script.original"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/systemd/system/chell-cdclk-fix.service" "graphics"
        backup_file_manifest_aware "$2/usr-local-bin/chell-cdclk-fix.sh" "graphics"
    '
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"
    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"].append(None)
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#175: non-dict-sibling run 1 rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#175: run 1 no success line"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#175: run 1 service original restored byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#175: run 1 script original restored byte-identical"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$service_file")" "#175: run 1 service record dropped by persisted partial rollback"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$script_file")" "#175: run 1 script record dropped by persisted partial rollback"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "#175: run 1 only the non-dict record remains"
    run_sandboxed "$sandbox" '
        python3 -c "import json,sys; print(json.dumps(json.load(open(sys.argv[1]))[\"records\"]))" "$2/manifest/install-manifest.json"
    ' > "$sandbox/records.txt"
    assert_eq "[null]" "$(cat "$sandbox/records.txt")" "#175: run 1 manifest records are exactly [null]"
    if [ -f "$marker" ]; then ok; else fail "#175: run 1 pending-uninstall marker retained"; fi
    local marker_body
    marker_body="$(cat "$marker")"
    assert_contains "$service_file" "$marker_body" "#175: marker records the unknown-trackedness service path"
    assert_contains "$script_file" "$marker_body" "#175: marker records the unknown-trackedness script path"

    sudo python3 - "$sandbox/manifest/install-manifest.json" << 'EOF'
import json, sys
mp = sys.argv[1]
d = json.load(open(mp))
d["records"] = [r for r in d["records"] if isinstance(r, dict)]
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#175: repaired retry rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#175: repaired retry success line present"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#175: repaired retry service original still byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#175: repaired retry script original still byte-identical"
    assert_contains "it was tracked when a previous uninstall attempt started" "$(cat "$sandbox/out.txt")" "#175: repaired retry leaves originals via the pending marker"
    if [ ! -e "$marker" ]; then ok; else fail "#175: repaired retry clears the pending-uninstall marker"; fi
}

# ---------------------------------------------------------------------------
# 176. real graphics double uninstall: a normal success drops the records,
#      restores the originals and clears the marker; a second --uninstall
#      then sees rc=1 untracked originals, but the manifest is still
#      present, so the fallback must leave them intact (idempotence). The
#      stateful systemctl stub proves the restored unit state (1/1)
#      survives the repeat, which the previous unconditional pre-disable
#      undid.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_double_idempotent() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    cp "$service_file" "$sandbox/service.original"
    cp "$script_file" "$sandbox/script.original"
    set_graphics_systemd_state "$sandbox" 1 1 1

    run_sandboxed "$sandbox" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        manifest_add_service "chell-cdclk-fix.service" "graphics"
        backup_file_manifest_aware "$2/etc/systemd/system/chell-cdclk-fix.service" "graphics"
        backup_file_manifest_aware "$2/usr-local-bin/chell-cdclk-fix.sh" "graphics"
    '
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#176: first uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#176: first uninstall success line present"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#176: first uninstall service original restored byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#176: first uninstall script original restored byte-identical"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$service_file")" "#176: first uninstall service record dropped"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$script_file")" "#176: first uninstall script record dropped"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#176: first uninstall service state record dropped"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#176: first uninstall restores the recorded 1/1 unit state"
    if [ ! -e "$marker" ]; then ok; else fail "#176: first uninstall clears the pending marker"; fi

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#176: second uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#176: second uninstall success line present"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#176: second uninstall service original still byte-identical (not fallback-deleted)"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#176: second uninstall script original still byte-identical (not fallback-deleted)"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#176: second uninstall leaves the restored 1/1 unit state unchanged"
    assert_contains "untracked in a present install manifest" "$(cat "$sandbox/out.txt")" "#176: second uninstall logs the manifest-present leave-in-place reason"
    if [ ! -e "$marker" ]; then ok; else fail "#176: second uninstall leaves no pending marker"; fi
}

# ---------------------------------------------------------------------------
# 177. real graphics uninstall with an existing pending marker that cannot
#      be read: abort BEFORE rollback (a read failure must not be treated
#      as empty state and overwritten) — rc!=0, no success line, CUSTOM
#      files and records untouched, marker byte-identical.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_marker_read_failure_aborts() {
    local sandbox
    make_sandbox sandbox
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
    printf '%s\n%s\n' "$service_file" "$script_file" > "$marker"
    cp "$marker" "$sandbox/marker.before"

    local before_count
    before_count="$(manifest_record_count "$sandbox")"
    write_failing_marker_cat_sudo_stub "$sandbox" "$marker"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#177: marker-read-failure uninstall rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#177: no success line"
    assert_contains "Could not read pending-uninstall marker" "$(cat "$sandbox/out.txt")" "#177: error names the unreadable pending marker"
    assert_contains "aborting before rollback" "$(cat "$sandbox/out.txt")" "#177: error states the abort happens before rollback"
    assert_eq "CUSTOM SERVICE" "$(cat "$service_file")" "#177: service file untouched (rollback never ran)"
    assert_eq "CUSTOM SCRIPT" "$(cat "$script_file")" "#177: script file untouched (rollback never ran)"
    assert_eq "$before_count" "$(manifest_record_count "$sandbox")" "#177: record count unchanged (rollback never ran)"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$service_file")" "#177: service record retained unchanged"
    assert_eq '["graphics"]|graphics|True' "$(manifest_shared_summary "$sandbox" "$script_file")" "#177: script record retained unchanged"
    assert_file_unchanged "$marker" "$sandbox/marker.before" "#177: pending marker byte-identical (not overwritten)"
}

# ---------------------------------------------------------------------------
# 178. real graphics uninstall with a present manifest that has no
#      script/service records and no marker: the untracked files must be
#      left in place (they may be restored originals or of unknown
#      ownership), rc=0, success line present, info line explains why.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_manifest_present_untracked_kept() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local unrelated_file="$sandbox/etc/unrelated.conf"
    mkdir -p "$(dirname "$script_file")"
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"
    python3 - "$sandbox/manifest/install-manifest.json" "$unrelated_file" << 'EOF'
import json, sys
mp, unrelated = sys.argv[1], sys.argv[2]
records = [
    {"target": unrelated, "component": "audio", "components": ["audio"], "was_existing": False, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#178: manifest-present untracked uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#178: success line present (unknown not set for manifest-present untracked)"
    assert_contains "untracked in a present install manifest" "$(cat "$sandbox/out.txt")" "#178: info explains the leave-in-place reason"
    assert_contains "not fallback-deleting" "$(cat "$sandbox/out.txt")" "#178: info states the fallback does not delete"
    assert_eq "CUSTOM SERVICE" "$(cat "$service_file")" "#178: untracked service kept (not fallback-deleted)"
    assert_eq "CUSTOM SCRIPT" "$(cat "$script_file")" "#178: untracked script kept (not fallback-deleted)"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$service_file")" "#178: no service record existed or was created"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$script_file")" "#178: no script record existed or was created"
    assert_eq '["audio"]|audio|False' "$(manifest_shared_summary "$sandbox" "$unrelated_file")" "#178: unrelated record left untouched"
}

# ---------------------------------------------------------------------------
# 179. real graphics repeat uninstall with a stateful systemctl stub: a
#      pre-existing enabled+active unit is recorded 1/1 by --install-service
#      and restored by the first --uninstall. The record is dropped and the
#      marker cleared; a second --uninstall must not disable/stop the
#      restored unit (no recorded state remains to restore again).
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_repeat_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    cp "$service_file" "$sandbox/service.original"
    cp "$script_file" "$sandbox/script.original"
    set_graphics_systemd_state "$sandbox" 1 1 1

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#179: install-service rc=0"
    assert_eq "True|True" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#179: install captures the 1/1 unit baseline"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#179: first uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#179: first uninstall success line present"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#179: first uninstall service original restored byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#179: first uninstall script original restored byte-identical"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$service_file")" "#179: first uninstall service file record dropped"
    assert_eq "NORECORD" "$(manifest_shared_summary "$sandbox" "$script_file")" "#179: first uninstall script file record dropped"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#179: first uninstall service state record dropped"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#179: first uninstall restores the recorded 1/1 unit state"
    if [ ! -e "$marker" ]; then ok; else fail "#179: first uninstall clears the pending marker"; fi

    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#179: second uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#179: second uninstall success line present"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#179: second uninstall service original still byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#179: second uninstall script original still byte-identical"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#179: second uninstall leaves the restored 1/1 unit state unchanged"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#179: second uninstall performs no enable/disable/start/stop"
    assert_contains "daemon-reload" "$(cat "$sandbox/systemd/calls.log")" "#179: second uninstall still logs daemon-reload (stateful log active)"
}

# ---------------------------------------------------------------------------
# 180. real graphics partial failure, then repair/retry, with a stateful
#      systemctl stub: a missing-backup graphics record makes run 1 fail.
#      Main's deferred service restore is gated by the file failure, so the
#      True|True service state record is retained and the 1/1 unit is left
#      untouched. The marker is retained. After repairing the manifest, run
#      2 succeeds, applies the deferred enable/start, drops the record and
#      leaves the 1/1 unit state intact. A still-broken retry (run 2 without
#      repair) must fail while leaving the unit and record at 1/1 too.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_partial_repair_retry_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    local failing_target="$sandbox/etc/graphics-partial-fail.conf"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    cp "$service_file" "$sandbox/service.original"
    cp "$script_file" "$sandbox/script.original"
    set_graphics_systemd_state "$sandbox" 1 1 1

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#180: install-service rc=0"
    assert_eq "True|True" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#180: install captures the 1/1 unit baseline"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$failing_target" "$sandbox" << 'EOF'
import json, sys
mp, target, sandbox = sys.argv[1:4]
d = json.load(open(mp))
d["records"].append({"target": target, "component": "graphics", "components": ["graphics"],
                     "was_existing": True, "backup_path": sandbox + "/backups/missing-graphics-partial"})
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#180: partial-failure run 1 rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#180: partial-failure run 1 no success line"
    assert_contains "Graphics rollback failed" "$(cat "$sandbox/out.txt")" "#180: partial-failure run 1 logs the rollback error"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#180: partial-failure run 1 service original restored byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#180: partial-failure run 1 script original restored byte-identical"
    assert_contains "not applying deferred service actions" "$(cat "$sandbox/out.txt")" "#180: partial-failure run 1 gates deferred service restore on file failure"
    assert_eq "True|True" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#180: partial-failure run 1 retains the service state record while deferred restore is gated"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#180: partial-failure run 1 leaves the recorded 1/1 unit state intact"
    if [ -f "$marker" ]; then ok; else fail "#180: partial-failure run 1 retains the pending marker"; fi

    sudo python3 - "$sandbox/manifest/install-manifest.json" "$failing_target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"] = [r for r in d["records"] if not (isinstance(r, dict) and r.get("target") == target)]
json.dump(d, open(mp, "w"), indent=2)
EOF
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#180: repaired retry run 2 rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#180: repaired retry run 2 success line present"
    assert_file_unchanged "$service_file" "$sandbox/service.original" "#180: repaired retry run 2 service original still byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.original" "#180: repaired retry run 2 script original still byte-identical"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#180: repaired retry run 2 drops the service state record after deferred restore"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#180: repaired retry run 2 leaves the restored 1/1 unit state unchanged"
    assert_eq "enable chell-cdclk-fix.service
start chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#180: repaired retry run 2 applies deferred restore enable/start"
    if [ ! -e "$marker" ]; then ok; else fail "#180: repaired retry run 2 clears the pending marker"; fi

    # Still-broken retry variant: run 2 keeps failing (missing backup not
    # repaired) but the pre-rollback policy must still leave the restored
    # 1/1 unit alone.
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    marker="$sandbox/manifest/graphics-uninstall-pending"
    failing_target="$sandbox/etc/graphics-partial-fail.conf"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    set_graphics_systemd_state "$sandbox" 1 1 1
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#180 still-broken: install-service rc=0"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$failing_target" "$sandbox" << 'EOF'
import json, sys
mp, target, sandbox = sys.argv[1:4]
d = json.load(open(mp))
d["records"].append({"target": target, "component": "graphics", "components": ["graphics"],
                     "was_existing": True, "backup_path": sandbox + "/backups/missing-graphics-partial"})
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#180 still-broken: run 1 rc must be nonzero (rc=$rc)"; fi
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#180 still-broken: run 1 restored 1/1 unit state"
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#180 still-broken: run 2 rc must stay nonzero (rc=$rc)"; fi
    assert_contains "Graphics rollback failed" "$(cat "$sandbox/out.txt")" "#180 still-broken: run 2 logs the rollback error"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#180 still-broken: failing run 2 leaves the restored 1/1 unit state unchanged"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#180 still-broken: failing run 2 performs no enable/disable/start/stop"
    if [ -f "$marker" ]; then ok; else fail "#180 still-broken: failing run 2 retains the pending marker"; fi
}

# ---------------------------------------------------------------------------
# 181. real graphics marker-read abort with a stateful systemctl stub: an
#      unreadable pending marker aborts before rollback, so the unit, its
#      manifest service record, the files and the manifest bytes all stay
#      untouched and no service mutation is attempted.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_marker_read_abort_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    local marker="$sandbox/manifest/graphics-uninstall-pending"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    set_graphics_systemd_state "$sandbox" 1 1 1

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#181: install-service rc=0"
    assert_eq "True|True" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#181: install captures the 1/1 unit baseline"

    printf '%s\n%s\n' "$service_file" "$script_file" > "$marker"
    cp "$marker" "$sandbox/marker.before"
    cp "$service_file" "$sandbox/service.before"
    cp "$script_file" "$sandbox/script.before"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    : > "$sandbox/systemd/calls.log"
    write_failing_marker_cat_sudo_stub "$sandbox" "$marker"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#181: marker-read abort rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#181: marker-read abort no success line"
    assert_contains "Could not read pending-uninstall marker" "$(cat "$sandbox/out.txt")" "#181: marker-read abort error names the unreadable marker"
    assert_graphics_systemd_state "$sandbox" 1 1 1 "#181: marker-read abort leaves the 1/1 unit state unchanged"
    assert_eq "True|True" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#181: marker-read abort retains the service state record"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#181: marker-read abort leaves the manifest byte-identical"
    assert_file_unchanged "$service_file" "$sandbox/service.before" "#181: marker-read abort leaves the service file byte-identical"
    assert_file_unchanged "$script_file" "$sandbox/script.before" "#181: marker-read abort leaves the script file byte-identical"
    assert_file_unchanged "$marker" "$sandbox/marker.before" "#181: marker-read abort leaves the pending marker byte-identical"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#181: marker-read abort performs no enable/disable/start/stop"
}

# ---------------------------------------------------------------------------
# 182. real graphics baseline matrix with a stateful systemctl stub:
#      enabled/active baselines 1/1, 1/0, 0/1, 0/0 with the unit existing
#      (exists fixed 1). --install-service captures the baseline (then
#      enables the unit); the first --uninstall restores it, and a second
#      --uninstall leaves it unchanged without attempting any service
#      mutation.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_baseline_matrix_stateful() {
    local baseline enabled active sandbox service_file script_file rc
    for baseline in "1/1" "1/0" "0/1" "0/0"; do
        enabled="${baseline%/*}"
        active="${baseline#*/}"
        make_sandbox sandbox
        setup_graphics_harness_stateful "$sandbox"
        service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
        script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
        mkdir -p "$(dirname "$script_file")"
        printf 'ORIGINAL SERVICE\n' > "$service_file"
        printf 'ORIGINAL SCRIPT\n' > "$script_file"
        cp "$service_file" "$sandbox/service.original"
        cp "$script_file" "$sandbox/script.original"
        set_graphics_systemd_state "$sandbox" 1 "$enabled" "$active"

        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
        assert_eq "0" "$rc" "#182 ($baseline): install-service rc=0"
        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
        assert_eq "0" "$rc" "#182 ($baseline): first uninstall rc=0"
        assert_file_unchanged "$service_file" "$sandbox/service.original" "#182 ($baseline): first uninstall service original restored"
        assert_file_unchanged "$script_file" "$sandbox/script.original" "#182 ($baseline): first uninstall script original restored"
        assert_graphics_systemd_state "$sandbox" 1 "$enabled" "$active" "#182 ($baseline): first uninstall restores the recorded baseline"

        : > "$sandbox/systemd/calls.log"
        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
        assert_eq "0" "$rc" "#182 ($baseline): second uninstall rc=0"
        assert_graphics_systemd_state "$sandbox" 1 "$enabled" "$active" "#182 ($baseline): second uninstall leaves the baseline unchanged"
        assert_eq "" "$(graphics_service_mutations "$sandbox")" "#182 ($baseline): second uninstall performs no enable/disable/start/stop"
    done
}

# ---------------------------------------------------------------------------
# 183. real graphics legacy cleanup with a stateful systemctl stub: no
#      manifest, untracked custom script/service files, unit enabled — the
#      legacy-only path disables/stops the unit before fallback-removing
#      the files, then reports success.
# ---------------------------------------------------------------------------
test_graphics_real_uninstall_legacy_service_cleanup_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    mkdir -p "$(dirname "$script_file")"
    printf 'CUSTOM SERVICE\n' > "$service_file"
    printf 'CUSTOM SCRIPT\n' > "$script_file"
    set_graphics_systemd_state "$sandbox" 1 1 0
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "#183: legacy cleanup starts without a manifest"; fi

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#183: legacy cleanup uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#183: legacy cleanup success line present"
    if [ ! -e "$service_file" ]; then ok; else fail "#183: legacy cleanup removes the untracked service file"; fi
    if [ ! -e "$script_file" ]; then ok; else fail "#183: legacy cleanup removes the untracked script file"; fi
    assert_contains "disable --now chell-cdclk-fix.service" "$(cat "$sandbox/systemd/calls.log")" "#183: legacy cleanup disables/stops through the stateful stub"
    if [ -n "$(graphics_service_mutations "$sandbox" | grep -E '^(disable|stop)( |$)')" ]; then ok; else fail "#183: legacy cleanup logs a disable/stop mutation"; fi
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#183: legacy cleanup clears enabled+active via disable --now"
}

# ---------------------------------------------------------------------------
# 184. --install-service with an unrelated malformed components record:
#      the unit file is written and daemon-reload runs, then
#      manifest_add_service fails global validation so the unit state
#      cannot be captured. The install must abort BEFORE any state query or
#      enable: rc!=0, only daemon-reload in the systemctl log, unit state
#      unchanged, no service record, and the unrelated record preserved.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_corrupt_manifest_aborts() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    seed_graphics_corrupt_unrelated_record "$sandbox"
    local unrelated="$sandbox/etc/unrelated.conf"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#184: install-service with a corrupt unrelated record rc must be nonzero (rc=$rc)"; fi
    assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#184: error says it refuses to enable without a record"
    assert_contains "install manifest" "$(cat "$sandbox/out.txt")" "#184: error names the install manifest"
    assert_contains "corrupt install manifest" "$(cat "$sandbox/out.txt")" "#184: underlying lib validation error is visible"
    assert_contains --install-service "$(cat "$sandbox/out.txt")" "#184: error tells the user how to retry"
    assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#184: no false enable success line"
    assert_eq "daemon-reload" "$(cat "$sandbox/systemd/calls.log")" "#184: reload precedes the failed capture and no query/enable runs"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#184: no unit-state mutation after a failed capture"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#184: unit state stays disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#184: no service record captured"
    assert_eq '"power"|audio|True' "$(manifest_shared_summary "$sandbox" "$unrelated")" "#184: unrelated malformed record preserved unchanged"
}

# ---------------------------------------------------------------------------
# 185. --install-service control with a valid manifest and a pre-existing
#      disabled/inactive unit: rc=0, the record captures false/false, and
#      only enable runs. --uninstall restores disabled/inactive, drops the
#      record and removes the installed files.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_control_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#185: install-service with a valid manifest rc=0"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#185: service record captures disabled/inactive"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#185: install only enables the unit"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#185: unit becomes enabled but stays inactive"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#185: uninstall rc=0"
    assert_contains "Graphics fix uninstalled." "$(cat "$sandbox/out.txt")" "#185: uninstall success line present"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#185: uninstall restores disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#185: uninstall drops the service record"
    if [ ! -e "$service_file" ]; then ok; else fail "#185: uninstall removes the installed service file"; fi
    if [ ! -e "$script_file" ]; then ok; else fail "#185: uninstall removes the installed script file"; fi
}

# ---------------------------------------------------------------------------
# 186. repair/retry: the corrupt-manifest install run fails with the unit
#      untouched; after repairing the unrelated record, --install-service
#      captures the true disabled/inactive state (not a poisoned "enabled"
#      from the failed run) and enables the unit. --uninstall restores the
#      recorded baseline.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_repair_retry_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    seed_graphics_corrupt_unrelated_record "$sandbox"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#186: corrupt install run rc must be nonzero (rc=$rc)"; fi
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#186: failed run leaves the unit disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#186: failed run records no service state"

    repair_graphics_unrelated_record "$sandbox"
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#186: repaired retry rc=0"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#186: repaired retry records the true disabled/inactive state"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#186: repaired retry enables the unit exactly once"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#186: repaired retry enables the unit"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#186: uninstall after repair rc=0"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#186: uninstall restores disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#186: uninstall drops the service record"
}

# ---------------------------------------------------------------------------
# 187. unit invisible to systemd (stateful stub: exists=0, is-enabled
#      rc4 not-found, is-active rc4 inactive; enable fails) with a valid
#      manifest: main strict capture records the documented absent state
#      as False|False, then the checked enable fails loudly. No false
#      success, unit unchanged.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_unit_invisible_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    set_graphics_systemd_state "$sandbox" 0 0 0
    printf '{"version": "2.0", "records": [], "services": [], "groups": []}\n' > "$sandbox/manifest/install-manifest.json"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#187: unit-invisible install rc must be nonzero (rc=$rc)"; fi
    assert_contains "Failed to enable chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#187: error names the failed enable"
    assert_contains "unavailable to systemd" "$(cat "$sandbox/out.txt")" "#187: error explains the unit is unavailable"
    assert_contains "Unit file chell-cdclk-fix.service does not exist" "$(cat "$sandbox/out.txt")" "#187: enable stderr is preserved"
    assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#187: no false enable success line"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#187: invisible unit records the documented absent baseline (not-found/inactive tokens)"
    assert_graphics_systemd_state "$sandbox" 0 0 0 "#187: unit state stays invisible/disabled/inactive"
    assert_contains "enable chell-cdclk-fix.service" "$(cat "$sandbox/systemd/calls.log")" "#187: checked enable was attempted through systemd"
}

# ---------------------------------------------------------------------------
# 188. --dry-run --install-service with a corrupt manifest: the dry-run
#      early return makes this a pure preview — rc=0, no systemctl calls at
#      all, and the manifest stays byte-identical.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_dry_run_corrupt() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    seed_graphics_corrupt_unrelated_record "$sandbox"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --dry-run --install-service)"
    assert_eq "0" "$rc" "#188: dry-run install-service rc=0 despite the corrupt manifest"
    assert_contains "Would install" "$(cat "$sandbox/out.txt")" "#188: dry-run preview is logged"
    assert_eq "" "$(cat "$sandbox/systemd/calls.log")" "#188: dry-run performs no systemctl calls"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#188: dry-run leaves the manifest byte-identical"
}

# ---------------------------------------------------------------------------
# 189. Default configure flow with an unrelated malformed components record
#      and an absent service file: the service-state capture step must abort
#      the flow (rc!=0, no completion line, no enable). The repair/retry
#      behavior after this abort is covered by #190.
# ---------------------------------------------------------------------------
test_graphics_real_default_flow_corrupt_capture_aborts() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    seed_graphics_corrupt_unrelated_record "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"

    if [ ! -e "$service_file" ]; then ok; else fail "#189: service file must be absent before the run"; fi

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    if [ "$rc" -ne 0 ]; then ok; else fail "#189: default flow with a corrupt unrelated record rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "#189: no completion line after the capture abort"
    assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#189: capture abort message present"
    assert_eq "" "$(grep -E '^(enable|start)( |$)' "$sandbox/systemd/calls.log" || true)" "#189: unit never enabled/started after the capture abort"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#189: no service record captured"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#189: unit state unchanged disabled/inactive"
}

# ---------------------------------------------------------------------------
# 190. Default-flow repair/retry after a capture failure: run 1 writes the
#      unit file, then aborts on the corrupt unrelated record (no service
#      record, no enable). After repairing the manifest, a plain default
#      rerun must re-enter the service step because the file exists but has
#      no matching service record: capture False|False, enable, and reach
#      the completion line. Uninstall restores disabled/inactive and
#      removes the installer-created files, proving the re-entry preserved
#      the first-install baseline instead of re-backing-up the installed
#      unit as an "original".
# ---------------------------------------------------------------------------
test_graphics_real_default_flow_repair_retry_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    seed_graphics_corrupt_unrelated_record "$sandbox"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"

    if [ ! -e "$service_file" ]; then ok; else fail "#190: service file must be absent before run 1"; fi

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    if [ "$rc" -ne 0 ]; then ok; else fail "#190: run 1 default flow rc must be nonzero (rc=$rc)"; fi
    assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "#190: run 1 has no completion line"
    assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#190: run 1 capture abort message present"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#190: run 1 records no service state"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#190: run 1 leaves the unit disabled/inactive"
    if [ -f "$service_file" ]; then ok; else fail "#190: run 1 leaves the written unit file behind (the recovery gap)"; fi

    repair_graphics_unrelated_record "$sandbox"
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#190: repaired default rerun rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "#190: repaired rerun reaches the completion line"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#190: repaired rerun captures disabled/inactive"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#190: repaired rerun enables the unit exactly once"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#190: repaired rerun enables the unit"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#190: uninstall after repair rc=0"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#190: uninstall restores disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#190: uninstall drops the service record"
    if [ ! -e "$service_file" ] && [ ! -e "$script_file" ]; then ok; else fail "#190: uninstall removes the installer-created files (baseline was absent)"; fi
}

# ---------------------------------------------------------------------------
# 191. Default-flow retry after an enable failure: --install-service with a
#      valid manifest and a unit systemd cannot see writes the unit file,
#      captures the documented absent query state as False|False (main
#      strict capture), and then fails the checked enable. Once systemd
#      can see the unit, a plain default rerun re-enters because the unit
#      is not enabled, keeps the first captured False|False baseline
#      (manifest_add_service first record wins), enables, and completes.
#      Uninstall restores disabled/inactive and drops the record.
# ---------------------------------------------------------------------------
test_graphics_real_default_flow_enable_retry_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    set_graphics_systemd_state "$sandbox" 0 0 0
    printf '{"version": "2.0", "records": [], "services": [], "groups": []}\n' > "$sandbox/manifest/install-manifest.json"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#191: invisible-unit install-service rc must be nonzero (rc=$rc)"; fi
    assert_contains "Failed to enable chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#191: first run reports the failed enable"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#191: first run records the absent-unit baseline (not-found/inactive tokens)"
    assert_graphics_systemd_state "$sandbox" 0 0 0 "#191: first run leaves the unit invisible"
    if [ -f "$service_file" ]; then ok; else fail "#191: first run leaves the written unit file behind"; fi

    # systemd can now see the unit (still disabled/inactive)
    set_graphics_systemd_state "$sandbox" 1 0 0
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#191: default rerun after the unit becomes visible rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "#191: rerun reaches the completion line"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#191: rerun keeps the first captured disabled/inactive baseline"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#191: rerun enables the unit exactly once"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#191: rerun enables the unit"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#191: uninstall rc=0"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#191: uninstall restores disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#191: uninstall drops the service record"
}

# ---------------------------------------------------------------------------
# 192. Default-flow retry after a successful capture but a failed enable
#      (N2): --install-service with a visible disabled unit records
#      False|False, then enable fails (simulated conflicting wants
#      symlink). File and record now exist, so a plain default rerun must
#      still re-enter because the unit is not enabled; it retries the
#      enable, keeps the original False|False baseline (manifest_add_service
#      first record wins, tracked files are not re-backed-up) and reaches
#      the completion line. Uninstall restores that baseline.
# ---------------------------------------------------------------------------
test_graphics_real_default_flow_enable_failure_retry_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    set_graphics_systemd_state "$sandbox" 1 0 0
    printf '{"version": "2.0", "records": [], "services": [], "groups": []}\n' > "$sandbox/manifest/install-manifest.json"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"

    : > "$sandbox/systemd/enable_fail"
    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#192: enable-failure install-service rc must be nonzero (rc=$rc)"; fi
    assert_contains "Failed to enable chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#192: first run reports the failed enable"
    assert_contains "simulated wants-symlink conflict" "$(cat "$sandbox/out.txt")" "#192: enable stderr is preserved"
    assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#192: first run has no false enable success line"
    assert_contains "enable chell-cdclk-fix.service" "$(cat "$sandbox/systemd/calls.log")" "#192: first run attempts the checked enable"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#192: first run retains the captured service record"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#192: first run leaves the unit disabled"
    if [ -f "$service_file" ]; then ok; else fail "#192: first run leaves the written unit file behind"; fi

    rm -f "$sandbox/systemd/enable_fail"
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
    assert_eq "0" "$rc" "#192: default rerun after clearing the enable failure rc=0"
    assert_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "#192: rerun reaches the completion line"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#192: rerun preserves the original service baseline (first record wins)"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#192: rerun retries the enable exactly once"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#192: rerun enables the unit"
    assert_eq "0" "$(find "$sandbox/backups" -type f -name 'chell-cdclk-fix.service' 2> /dev/null | wc -l)" "#192: rerun does not re-back-up the installer-created unit file"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#192: uninstall rc=0"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#192: uninstall restores the captured disabled/inactive baseline"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#192: uninstall drops the service record"
    if [ ! -e "$service_file" ] && [ ! -e "$script_file" ]; then ok; else fail "#192: uninstall removes the installer-created files (baseline was absent)"; fi
}

# ---------------------------------------------------------------------------
# 193. Default configure flow dry-run with an unrelated malformed components
#      record: the step-4 preview must not abort or mutate, and no service
#      mutation may be attempted despite the corrupt manifest.
# ---------------------------------------------------------------------------
test_graphics_real_default_flow_dry_run_corrupt() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    seed_graphics_corrupt_unrelated_record "$sandbox"
    local grub_file="$sandbox/etc/default/grub"
    local modprobe_file="$sandbox/etc/modprobe.d/99-hp-chell-power.conf"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    # Pre-create the unit file so step 4 must consult
    # manifest_service_record_state on the corrupt manifest (no matching
    # service record -> rc1 -> the ! clause enters the dry-run preview
    # branch) instead of short-circuiting on the missing-file test.
    printf 'PREEXISTING SERVICE\n' > "$service_file"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    cp "$grub_file" "$sandbox/grub.before"
    cp "$service_file" "$sandbox/service.before"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --dry-run)"
    assert_eq "0" "$rc" "#193: default dry-run rc=0 despite the corrupt manifest"
    assert_contains "Would install chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#193: service re-entry is previewed"
    assert_eq "" "$(grep -E '^(daemon-reload|enable|disable|start|stop)( |$)' "$sandbox/systemd/calls.log" || true)" "#193: no mutating systemctl calls in dry-run"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "#193: manifest byte-identical"
    assert_file_unchanged "$grub_file" "$sandbox/grub.before" "#193: GRUB file unchanged by dry-run"
    if [ ! -e "$modprobe_file" ]; then ok; else fail "#193: modprobe target not created by dry-run"; fi
    assert_file_unchanged "$service_file" "$sandbox/service.before" "#193: service file byte-identical"
    if [ ! -e "$script_file" ]; then ok; else fail "#193: script file not created by dry-run"; fi
}

# ---------------------------------------------------------------------------
# 194. Permission-hidden manifest dir (root-owned 0700) hides the manifest
#      and pending marker from raw unprivileged [ -f ], while the manifest
#      layer reads them via sudo -n. Repeat and marker-protected uninstalls
#      must still use the sudo-aware presence checks: restored originals
#      stay byte-identical, unit state is untouched, and no legacy
#      disable/stop mutation happens.
# ---------------------------------------------------------------------------
test_graphics_uninstall_permission_hidden_manifest_dir() {
    if [ "$(id -u)" -eq 0 ]; then
        skip "permission-hidden manifest dir (root bypasses DAC)"
        return 0
    fi
    local sandbox rc
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    write_root_escalating_sudo_stub "$sandbox"
    set_graphics_systemd_state "$sandbox" 1 1 1
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out-install.txt" --install-service)"
    assert_eq "0" "$rc" "#194: install-service succeeds with the root-escalating sudo shim"
    assert_eq "True|True" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#194: install-service captures enabled/active baseline"
    cp "$service_file" "$sandbox/service.after-install"
    cp "$script_file" "$sandbox/script.after-install"

    # Hide the manifest directory (and root-owned manifest inside) from the
    # unprivileged caller.
    as_root chown root:root "$sandbox/manifest"
    as_root chmod 700 "$sandbox/manifest"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out1.txt" --uninstall)"
    assert_eq "0" "$rc" "#194: first uninstall succeeds under a permission-hidden manifest dir"
    assert_eq "1/1/1" "$(graphics_systemd_flags "$sandbox")" "#194: first uninstall restores the recorded unit state"
    assert_eq "ORIGINAL SERVICE" "$(cat "$service_file")" "#194: first uninstall restores the original service file"
    assert_eq "ORIGINAL SCRIPT" "$(cat "$script_file")" "#194: first uninstall restores the original script file"

    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out2.txt" --uninstall)"
    assert_eq "0" "$rc" "#194: repeat uninstall succeeds under a permission-hidden manifest dir"
    assert_eq "ORIGINAL SERVICE" "$(cat "$service_file")" "#194: repeat uninstall keeps the restored service original"
    assert_eq "ORIGINAL SCRIPT" "$(cat "$script_file")" "#194: repeat uninstall keeps the restored script original"
    assert_eq "1/1/1" "$(graphics_systemd_flags "$sandbox")" "#194: repeat uninstall leaves the restored unit state untouched"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#194: repeat uninstall performs no legacy disable/stop mutation"

    # Hidden pending marker: files restored by a previous (broken) attempt
    # are untracked and the manifest is absent, but the root-owned marker
    # inside the 0700 dir must still be found via the sudo-aware probe and
    # keep the originals from being fallback-deleted or the unit disabled.
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    write_root_escalating_sudo_stub "$sandbox"
    set_graphics_systemd_state "$sandbox" 1 1 1
    service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    mkdir -p "$(dirname "$script_file")"
    printf 'ORIGINAL SERVICE\n' > "$service_file"
    printf 'ORIGINAL SCRIPT\n' > "$script_file"
    as_root chown root:root "$sandbox/manifest"
    as_root chmod 700 "$sandbox/manifest"
    as_root bash -c "printf '%s\n' '$service_file' '$script_file' > '$sandbox/manifest/graphics-uninstall-pending'"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out3.txt" --uninstall)"
    assert_eq "0" "$rc" "#194: uninstall with a hidden marker succeeds"
    assert_eq "ORIGINAL SERVICE" "$(cat "$service_file")" "#194: hidden marker protects the restored service original"
    assert_eq "ORIGINAL SCRIPT" "$(cat "$script_file")" "#194: hidden marker protects the restored script original"
    assert_eq "1/1/1" "$(graphics_systemd_flags "$sandbox")" "#194: hidden marker keeps the restored unit state untouched"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#194: hidden marker uninstall performs no service mutation"
}

# ---------------------------------------------------------------------------
# 195. --install-service with strict state queries unknown while enable
#      would independently succeed (stateful stub exists=1 plus
#      query_unknown: rc/token mismatches classify unknown, enable itself
#      is unaffected). Run 1 must fail at capture without calling enable:
#      rc!=0, no success line, no mutation, no service record, baseline
#      state unchanged. After clearing query_unknown, rerun captures the
#      true baseline, enables once, and uninstall restores that baseline.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_query_unknown_enable_independent_stateful() {
    local baseline enabled active sandbox rc expected_enabled expected_active
    for baseline in "0/1" "1/1"; do
        enabled="${baseline%/*}"
        active="${baseline#*/}"
        make_sandbox sandbox
        setup_graphics_harness_stateful "$sandbox"
        set_graphics_systemd_state "$sandbox" 1 "$enabled" "$active"
        printf '{"version": "2.0", "records": [], "services": [], "groups": []}\n' > "$sandbox/manifest/install-manifest.json"
        local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
        local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
        : > "$sandbox/systemd/query_unknown"

        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
        if [ "$rc" -ne 0 ]; then ok; else fail "#195 ($baseline): query-unknown install-service rc must be nonzero (rc=$rc)"; fi
        assert_contains "Cannot determine enable/active state of chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#195 ($baseline): capture reports the unclassifiable query"
        assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#195 ($baseline): capture abort refuses enable"
        assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#195 ($baseline): no false enable success line"
        assert_not_contains "service-state record is missing or unusable" "$(cat "$sandbox/out.txt")" "#195 ($baseline): abort comes from capture rc!=0, not the postcondition"
        assert_eq "" "$(graphics_service_mutations "$sandbox")" "#195 ($baseline): enable would succeed independently but is never called"
        assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#195 ($baseline): no poisoned service record captured"
        assert_graphics_systemd_state "$sandbox" 1 "$enabled" "$active" "#195 ($baseline): unit state stays at the original baseline"
        assert_eq "daemon-reload" "$(head -n 1 "$sandbox/systemd/calls.log")" "#195 ($baseline): daemon-reload runs before the state queries"
        assert_contains "is-enabled chell-cdclk-fix.service" "$(cat "$sandbox/systemd/calls.log")" "#195 ($baseline): is-enabled query was attempted"
        assert_contains "is-active chell-cdclk-fix.service" "$(cat "$sandbox/systemd/calls.log")" "#195 ($baseline): is-active query was attempted"

        rm -f "$sandbox/systemd/query_unknown"
        : > "$sandbox/systemd/calls.log"
        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
        assert_eq "0" "$rc" "#195 ($baseline): rerun with classifiable queries rc=0"
        assert_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#195 ($baseline): rerun reports success"
        expected_enabled=False
        expected_active=False
        [ "$enabled" -eq 1 ] && expected_enabled=True
        [ "$active" -eq 1 ] && expected_active=True
        assert_eq "$expected_enabled|$expected_active" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#195 ($baseline): rerun records the true baseline"
        assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#195 ($baseline): rerun enables the unit exactly once"
        assert_graphics_systemd_state "$sandbox" 1 1 "$active" "#195 ($baseline): rerun enables the unit without starting it"

        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
        assert_eq "0" "$rc" "#195 ($baseline): uninstall rc=0"
        assert_graphics_systemd_state "$sandbox" 1 "$enabled" "$active" "#195 ($baseline): uninstall restores the recorded baseline"
        assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#195 ($baseline): uninstall drops the service record"
        if [ ! -e "$service_file" ] && [ ! -e "$script_file" ]; then ok; else fail "#195 ($baseline): uninstall removes the installer-created files"; fi
    done
}

# ---------------------------------------------------------------------------
# 196. Caller-side required-record postcondition: manifest_add_service
#      reports rc=0 without persisting a service record (noop writer sudo
#      stub). install_autofix_service must detect the missing record and
#      abort before enable: rc!=0, no success line, no mutation, state
#      unchanged, no service record. Restoring the real writer and rerunning
#      captures False|False, enables once, and uninstall restores 1/0/0.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_postcondition_missing_record_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    set_graphics_systemd_state "$sandbox" 1 0 0
    printf '{"version": "2.0", "records": [], "services": [], "groups": []}\n' > "$sandbox/manifest/install-manifest.json"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    write_noop_service_writer_sudo_stub "$sandbox"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#196: noop service writer install-service rc must be nonzero (rc=$rc)"; fi
    assert_contains "service-state record is missing or unusable after capture" "$(cat "$sandbox/out.txt")" "#196: caller postcondition detects the missing record"
    assert_not_contains "Could not record chell-cdclk-fix.service state" "$(cat "$sandbox/out.txt")" "#196: manifest_add_service itself returned rc=0; the caller postcondition caught it"
    assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#196: postcondition refusal names enable"
    assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#196: no false enable success line"
    assert_eq "" "$(graphics_service_mutations "$sandbox")" "#196: enable is never called without a persisted baseline"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#196: no service record exists"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#196: unit state stays disabled/inactive"
    assert_eq "daemon-reload" "$(head -n 1 "$sandbox/systemd/calls.log")" "#196: reload happened before the capture"
    assert_contains "is-enabled chell-cdclk-fix.service" "$(cat "$sandbox/systemd/calls.log")" "#196: capture queried is-enabled before the writer no-op"
    if [ -f "$service_file" ] && [ -f "$script_file" ]; then ok; else fail "#196: written unit/script files remain tracked for the repair rerun"; fi

    write_generic_sudo_stub "$sandbox"
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#196: rerun with the real writer rc=0"
    assert_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#196: rerun reports success"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#196: rerun records the true baseline"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#196: rerun enables the unit exactly once"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#196: rerun enables the unit"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#196: uninstall rc=0"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#196: uninstall restores the original disabled/inactive baseline"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#196: uninstall drops the service record"
    if [ ! -e "$service_file" ] && [ ! -e "$script_file" ]; then ok; else fail "#196: uninstall removes the installer-created files"; fi
}

# ---------------------------------------------------------------------------
# 197. Matching malformed or duplicate service records for the graphics
#      unit are never accepted as a baseline: --install-service aborts at
#      capture before any state query or enable, reports the untrusted
#      record, leaves unit state and the raw matching service entries
#      untouched, and never prints success.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_malformed_matching_record_aborts() {
    local variant sandbox rc before_entries after_entries
    for variant in string_enabled null_enabled missing_active duplicate_valid; do
        make_sandbox sandbox
        setup_graphics_harness_stateful "$sandbox"
        set_graphics_systemd_state "$sandbox" 1 0 0
        python3 - "$sandbox/manifest/install-manifest.json" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
base = {
    "name": "chell-cdclk-fix.service",
    "component": "graphics",
    "was_enabled": False,
    "was_active": False,
}
if variant == "string_enabled":
    services = [dict(base, was_enabled="false")]
elif variant == "null_enabled":
    services = [dict(base, was_enabled=None)]
elif variant == "missing_active":
    services = [{k: v for k, v in base.items() if k != "was_active"}]
elif variant == "duplicate_valid":
    services = [base, dict(base, was_enabled=True, was_active=True)]
else:
    raise SystemExit("unknown variant")
json.dump({"version": "2.0", "records": [], "services": services, "groups": []}, open(mp, "w"), indent=2)
EOF
        before_entries="$(manifest_service_entries_raw "$sandbox/manifest/install-manifest.json" "chell-cdclk-fix.service" "graphics")"
        if [ "$before_entries" != "[]" ]; then ok; else fail "#197 ($variant): seeded matching service entries must be present before the run"; fi

        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
        if [ "$rc" -ne 0 ]; then ok; else fail "#197 ($variant): install-service with an untrusted matching service record rc must be nonzero (rc=$rc)"; fi
        assert_contains "Cannot trust the recorded service state" "$(cat "$sandbox/out.txt")" "#197 ($variant): capture reports the untrusted matching record"
        assert_contains "Could not record chell-cdclk-fix.service state" "$(cat "$sandbox/out.txt")" "#197 ($variant): capture abort names the service record"
        assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#197 ($variant): capture abort refuses enable"
        assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#197 ($variant): no false enable success line"
        assert_eq "daemon-reload" "$(cat "$sandbox/systemd/calls.log")" "#197 ($variant): reload precedes capture; no state query or enable runs"
        assert_eq "" "$(graphics_service_mutations "$sandbox")" "#197 ($variant): no unit-state mutation"
        assert_graphics_systemd_state "$sandbox" 1 0 0 "#197 ($variant): unit state stays unchanged"
        after_entries="$(manifest_service_entries_raw "$sandbox/manifest/install-manifest.json" "chell-cdclk-fix.service" "graphics")"
        assert_eq "$before_entries" "$after_entries" "#197 ($variant): matching malformed/duplicate entries are preserved unchanged"
    done
}

# ---------------------------------------------------------------------------
# 198. Checked daemon-reload: a failed reload after writing the unit aborts
#      before any state query or enable, preserves the reload stderr, prints
#      no success line, leaves state untouched and records no service state.
#      Clearing the reload failure and rerunning captures False|False,
#      enables once, and uninstall restores 1/0/0.
# ---------------------------------------------------------------------------
test_graphics_real_install_service_reload_failure_aborts_stateful() {
    local sandbox
    make_sandbox sandbox
    setup_graphics_harness_stateful "$sandbox"
    set_graphics_systemd_state "$sandbox" 1 0 0
    printf '{"version": "2.0", "records": [], "services": [], "groups": []}\n' > "$sandbox/manifest/install-manifest.json"
    local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
    local script_file="$sandbox/usr-local-bin/chell-cdclk-fix.sh"
    : > "$sandbox/systemd/daemon_reload_fail"

    local rc
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    if [ "$rc" -ne 0 ]; then ok; else fail "#198: failed daemon-reload install-service rc must be nonzero (rc=$rc)"; fi
    assert_contains "Failed to reload systemd" "$(cat "$sandbox/out.txt")" "#198: installer reports the failed reload"
    assert_contains "refusing to capture its state or enable it" "$(cat "$sandbox/out.txt")" "#198: reload failure refuses capture and enable"
    assert_contains "simulated reload failure" "$(cat "$sandbox/out.txt")" "#198: daemon-reload stderr is preserved"
    assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#198: no false enable success line"
    assert_eq "daemon-reload" "$(cat "$sandbox/systemd/calls.log")" "#198: failed reload stops before queries and enable"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#198: unit state stays disabled/inactive"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#198: no service record captured"
    if [ -f "$service_file" ] && [ -f "$script_file" ]; then ok; else fail "#198: written unit/script files remain tracked after the failed reload"; fi

    rm -f "$sandbox/systemd/daemon_reload_fail"
    : > "$sandbox/systemd/calls.log"
    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --install-service)"
    assert_eq "0" "$rc" "#198: rerun after fixing daemon-reload rc=0"
    assert_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#198: rerun reports success"
    assert_eq "False|False" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#198: rerun records the true baseline"
    assert_eq "enable chell-cdclk-fix.service" "$(graphics_service_mutations "$sandbox")" "#198: rerun enables the unit exactly once"
    assert_graphics_systemd_state "$sandbox" 1 1 0 "#198: rerun enables the unit"

    rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt" --uninstall)"
    assert_eq "0" "$rc" "#198: uninstall rc=0"
    assert_graphics_systemd_state "$sandbox" 1 0 0 "#198: uninstall restores the original baseline"
    assert_eq "NOSERVICE" "$(manifest_service_state "$sandbox" "chell-cdclk-fix.service")" "#198: uninstall drops the service record"
    if [ ! -e "$service_file" ] && [ ! -e "$script_file" ]; then ok; else fail "#198: uninstall removes the installer-created files"; fi
}

# ---------------------------------------------------------------------------
# 199. Default-flow step-4 skip gate must validate the matching service
#      record, not merely its presence: with an existing unit file and an
#      already-enabled unit, malformed or duplicate matching graphics
#      service records must not be treated as an already-configured
#      service. The flow re-enters install_autofix_service and fails fast
#      (rc!=0, no completion line, no enable/disable/start/stop mutation,
#      raw service entries and unit state preserved).
# ---------------------------------------------------------------------------
test_graphics_real_default_flow_untrusted_service_record_stateful() {
    local variant sandbox rc before_entries after_entries
    for variant in string_enabled null_enabled missing_active duplicate_valid; do
        make_sandbox sandbox
        setup_graphics_harness_stateful "$sandbox"
        set_graphics_systemd_state "$sandbox" 1 1 0
        local service_file="$sandbox/etc/systemd/system/chell-cdclk-fix.service"
        printf 'EXISTING SERVICE\n' > "$service_file"
        python3 - "$sandbox/manifest/install-manifest.json" "$variant" << 'EOF'
import json, sys
mp, variant = sys.argv[1:3]
base = {
    "name": "chell-cdclk-fix.service",
    "component": "graphics",
    "was_enabled": False,
    "was_active": False,
}
if variant == "string_enabled":
    services = [dict(base, was_enabled="false")]
elif variant == "null_enabled":
    services = [dict(base, was_enabled=None)]
elif variant == "missing_active":
    services = [{k: v for k, v in base.items() if k != "was_active"}]
elif variant == "duplicate_valid":
    services = [base, dict(base, was_enabled=True, was_active=True)]
else:
    raise SystemExit("unknown variant")
json.dump({"version": "2.0", "records": [], "services": services, "groups": []}, open(mp, "w"), indent=2)
EOF
        before_entries="$(manifest_service_entries_raw "$sandbox/manifest/install-manifest.json" "chell-cdclk-fix.service" "graphics")"
        if [ "$before_entries" != "[]" ]; then ok; else fail "#199 ($variant): seeded matching service entries must be present before the run"; fi

        rc="$(run_real_graphics_capture "$sandbox" "$sandbox/out.txt")"
        if [ "$rc" -ne 0 ]; then ok; else fail "#199 ($variant): default flow with an already-enabled unit and untrusted service record rc must be nonzero (rc=$rc)"; fi
        assert_not_contains "Graphics configuration and verification completed." "$(cat "$sandbox/out.txt")" "#199 ($variant): no completion line on the untrusted service record"
        assert_contains "Cannot trust the recorded service state" "$(cat "$sandbox/out.txt")" "#199 ($variant): capture reports the untrusted matching record"
        assert_contains "Could not record chell-cdclk-fix.service state" "$(cat "$sandbox/out.txt")" "#199 ($variant): capture abort names the service record"
        assert_contains "refusing to enable" "$(cat "$sandbox/out.txt")" "#199 ($variant): capture abort refuses enable"
        assert_not_contains "Enabled chell-cdclk-fix.service" "$(cat "$sandbox/out.txt")" "#199 ($variant): no false enable success line"
        assert_eq "daemon-reload" "$(cat "$sandbox/systemd/calls.log")" "#199 ($variant): step 4 re-enters and reload runs; no state query or enable"
        assert_eq "" "$(graphics_service_mutations "$sandbox")" "#199 ($variant): no unit-state mutation"
        assert_graphics_systemd_state "$sandbox" 1 1 0 "#199 ($variant): unit state stays unchanged enabled/inactive"
        after_entries="$(manifest_service_entries_raw "$sandbox/manifest/install-manifest.json" "chell-cdclk-fix.service" "graphics")"
        assert_eq "$before_entries" "$after_entries" "#199 ($variant): matching malformed/duplicate entries are preserved unchanged"
    done
}

# ---------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------
run_test test_restore_existing
run_test test_remove_new_file
run_test test_double_install
run_test test_scope_protection
run_test test_symlink_restore
run_test test_meson_plan
run_test test_service_manifest
run_test test_group_manifest
run_test test_legacy_manifest
run_test test_group_reinstall_first_wins
run_test test_service_reinstall_first_wins
run_test test_group_remove_keeps_record_on_failure
run_test test_backup_cp_failure
run_test test_missing_original_restores
run_test test_missing_original_no_backup
run_test test_corrupt_manifest_writers
run_test test_manifest_has_target_corrupt_vs_absent
run_test test_rollback_per_record_isolation
run_test test_rollback_zero_match_warns
run_test test_meson_plan_failure
run_test test_dry_run_corrupt_policy
run_test test_dry_run_rollback_missing_target
run_test test_recorded_backup_deleted
run_test test_dir_restore_atomic
run_test test_malformed_types_isolation
run_test test_service_restore_failure
run_test test_present_target_no_backup
run_test test_dry_run_rollback_structural_corrupt
run_test test_was_existing_variants
run_test test_record_identifier_variants
run_test test_service_flag_variants
run_test test_group_flag_variants
run_test test_fast_path_malformed_record
run_test test_remove_group_corrupt_manifest
run_test test_non_regular_manifest
run_test test_broken_symlink_manifest
run_test test_unreadable_manifest_retry
run_test test_backup_cleanup_on_manifest_failure
run_test test_group_snapshot_without_override
run_test test_rollback_manifest_write
run_test test_group_remove_success
run_test test_backup_staging_failure
run_test test_backup_timestamp_collision
run_test test_reinstall_missing_backup_fails_closed
run_test test_meson_plan_retry
run_test test_meson_plan_lists_and_filter
run_test test_meson_plan_invalid_destinations
run_test test_restore_preserves_metadata
run_test test_restore_metadata_failure_keeps_record
run_test test_backup_staging_error_branches
run_test test_relative_path_absent
run_test test_service_restore_honesty
run_test test_service_restore_ordering
run_test test_ec_uninstall_preflight
run_test test_ec_uninstall_happy_path
run_test test_ec_group_ordering
run_test test_audio_wireplumber_failure
run_test test_rollback_match_warning
run_test test_rollback_glob_escape
run_test test_rollback_backup_path_containment
run_test test_rollback_legacy_glob_containment
run_test test_group_remove_stale_record
run_test test_manifest_matching_malformed_refused
run_test test_service_capture_classification
run_test test_service_deferred_gating
run_test test_capture_timeout_validation
run_test test_ec_battery_capture_gates_enable
run_test test_power_capture_gates_enable
run_test test_audio_uninstall_tristate
run_test test_deferred_gate_scope_skips
run_test test_duplicate_file_records_readers
run_test test_reader_rc_protocol_and_dryrun_entries
run_test test_group_existing_record_skips_query
run_test test_duplicate_file_rollback
run_test test_duplicate_service_group_rollback
run_test test_duplicate_writers_and_readers
run_test test_duplicate_validate_preflight_and_controls
run_test test_duplicate_tolerant_counting
run_test test_alias_duplicate_targets
run_test test_alias_writer_and_slashed_targets
run_test test_remove_group_malformed_record
run_test test_rollback_parent_symlink_drift
run_test test_nul_and_unencodable_path_records
run_test test_unusable_service_group_names
run_test test_rollback_baseline_cross_component
run_test test_rollback_manifest_replace_failure
run_test test_baseline_consumers
run_test test_baseline_canonical_cross_and_writer_guards
run_test test_rollback_baseline_parent_dir_transition
run_test test_rollback_baseline_parent_transition_writefault
run_test test_list_populated
run_test test_list_empty
run_test test_list_no_manifest
run_test test_list_corrupt_manifest
run_test test_list_zero_byte_manifest
run_test test_list_records_not_list
run_test test_list_top_level_array
run_test test_list_missing_records
run_test test_list_mixed_valid_then_nonobject_record
run_test test_list_bad_field_types
run_test test_list_legacy_record_without_optional_fields
run_test test_list_surrogate_and_controls_escaped
run_test test_list_services_groups_wrong_type
run_test test_list_invalid_utf8_manifest
run_test test_list_nonregular_manifest
run_test test_list_no_python_fallback
run_test test_list_backup_ls_failure
run_test test_list_raw_utf8_ascii_locale
run_test test_list_write_failures
run_test test_list_bom_manifest
run_test test_shared_target_constants
run_test test_components_schema_validation
run_test test_non_object_record_global_rejection
run_test test_manifest_unique_temp_and_mode
run_test test_writer_modes_and_legacy_compat
run_test test_writer_merge_retain_noop
run_test test_writer_require_existing
run_test test_writer_force_refresh_preserves_owners
run_test test_register_dependency_if_tracked_matrix
run_test test_manifest_has_service_presence
run_test test_service_group_global_components_validation
run_test test_writer_scoped_validation_preservation
run_test test_writer_legacy_shapes_dedup_and_alias
run_test test_duplicate_valid_records_refusal
run_test test_service_group_global_preflight_before_queries
run_test test_rollback_shared_existing_matrix
run_test test_rollback_shared_new_file_first_last
run_test test_rollback_shared_same_component_idempotent
run_test test_rollback_shared_force_refresh_preserves_owners
run_test test_rollback_shared_legacy_manifest_controls
run_test test_rollback_legacy_shared_wp_dual
run_test test_rollback_legacy_shared_modprobe_dual
run_test test_rollback_legacy_shared_single_controls
run_test test_rollback_legacy_shared_counterpart_first
run_test test_rollback_legacy_shared_all_exempt
run_test test_rollback_legacy_shared_evidence_modes
run_test test_rollback_legacy_shared_out_of_scope
run_test test_rollback_legacy_shared_malformed_components
run_test test_rollback_legacy_shared_service_skip_evidence
run_test test_rollback_legacy_shared_canonical_alias
run_test test_rollback_malformed_components_gates_deferred_services
run_test test_rollback_shared_release_preserves_baseline_fields
run_test test_rollback_shared_all_and_partial_sequence
run_test test_rollback_duplicate_shared_records_quarantined
run_test test_rollback_shared_quarantine_and_drift_preempt_release
run_test test_rollback_shared_release_persists_mode_owner_no_temp
run_test test_rollback_owner_aware_baseline_selection
run_test test_preview_mixed_fixture_parity
run_test test_preview_unattributed_only_real_rc0
run_test test_preview_nondict_record_isolated
run_test test_preview_bad_target_backup_path
run_test test_preview_nul_target_isolation
run_test test_preview_high_surrogate_target_isolation
run_test test_preview_high_surrogate_coowner_isolation
run_test test_preview_absent_manifest
run_test test_preview_structural_fatal_wording
run_test test_preview_fatal_schema_category_warnings
run_test test_preview_duplicate_refusal_not_kept
run_test test_preview_quarantine_and_drift_refusal
run_test test_preview_legacy_materialization
run_test test_preview_out_of_scope_note
run_test test_preview_nondict_service
run_test test_preview_malformed_components_attribution_edge
run_test test_preview_effective_key_duplicate_parity
run_test test_preview_service_group_duplicate_scope
run_test test_preview_path_unusable_preemption
run_test test_shared_graphics_skip_registration
run_test test_graphics_real_skip_unrelated_malformed
run_test test_graphics_real_corrupt_for_target_preflight
run_test test_graphics_real_untracked_correct_unclaimed
run_test test_graphics_real_deploy_branch
run_test test_graphics_real_transient_write_failure_retry
run_test test_graphics_real_uninstall_failure_keeps_files
run_test test_graphics_real_uninstall_success
run_test test_audio_deploy_wireplumber_failure
run_test test_shared_target_drift_guard
run_test test_graphics_real_uninstall_retry_partial_failure
run_test test_graphics_real_uninstall_missing_lib
run_test test_graphics_real_dry_run_previews
run_test test_graphics_real_deploy_aware_failure_pre_grub
run_test test_graphics_real_grub_corrupt_post_modprobe_retry
run_test test_graphics_real_uninstall_marker_write_failure_aborts
run_test test_graphics_real_uninstall_nondict_partial_repair_retry
run_test test_graphics_real_uninstall_double_idempotent
run_test test_graphics_real_uninstall_marker_read_failure_aborts
run_test test_graphics_real_uninstall_manifest_present_untracked_kept
run_test test_graphics_real_uninstall_repeat_stateful
run_test test_graphics_real_uninstall_partial_repair_retry_stateful
run_test test_graphics_real_uninstall_marker_read_abort_stateful
run_test test_graphics_real_uninstall_baseline_matrix_stateful
run_test test_graphics_real_uninstall_legacy_service_cleanup_stateful
run_test test_graphics_real_install_service_corrupt_manifest_aborts
run_test test_graphics_real_install_service_control_stateful
run_test test_graphics_real_install_service_repair_retry_stateful
run_test test_graphics_real_install_service_unit_invisible_stateful
run_test test_graphics_real_install_service_dry_run_corrupt
run_test test_graphics_real_default_flow_corrupt_capture_aborts
run_test test_graphics_real_default_flow_repair_retry_stateful
run_test test_graphics_real_default_flow_enable_retry_stateful
run_test test_graphics_real_default_flow_enable_failure_retry_stateful
run_test test_graphics_real_default_flow_dry_run_corrupt
run_test test_graphics_uninstall_permission_hidden_manifest_dir
run_test test_graphics_real_install_service_query_unknown_enable_independent_stateful
run_test test_graphics_real_install_service_postcondition_missing_record_stateful
run_test test_graphics_real_install_service_malformed_matching_record_aborts
run_test test_graphics_real_install_service_reload_failure_aborts_stateful
run_test test_graphics_real_default_flow_untrusted_service_record_stateful

echo ""
echo "rollback tests: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" -eq 0 ] || exit 1
