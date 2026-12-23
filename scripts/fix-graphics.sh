#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Fix nomodeset trap and CDCLK / FIFO underrun for HP Chromebook 13 G1 (chell / Skylake HD515)
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../lib/logger.sh
source "$ROOT_DIR/lib/logger.sh" 2> /dev/null || true
# shellcheck source=../lib/backup.sh
source "$ROOT_DIR/lib/backup.sh" 2> /dev/null || true

GRUB_FILE="${CROS_ENABLEMENT_GRUB_FILE:-/etc/default/grub}"
CMDLINE_FILE="${CROS_ENABLEMENT_CMDLINE_FILE:-/proc/cmdline}"
CDCLK_SERVICE_FILE="${CROS_ENABLEMENT_CDCLK_SERVICE_FILE:-/etc/systemd/system/chell-cdclk-fix.service}"
CDCLK_SCRIPT_FILE="${CROS_ENABLEMENT_CDCLK_SCRIPT_FILE:-/usr/local/bin/chell-cdclk-fix.sh}"
# Older backup libraries and standalone workers lack the shared constant.
MODPROBE_CONF="${CROS_GRAPHICS_MODPROBE_CONF:-${CHELL_SHARED_MODPROBE_TARGET:-${CROS_ENABLEMENT_MODPROBE_TARGET:-}}}"
if [ -n "$MODPROBE_CONF" ]; then
    export CHELL_SHARED_MODPROBE_TARGET="$MODPROBE_CONF"
fi

# Resolve syscheck with the same fallback as scripts/c640-ec-control.sh:
# repo checkout ($ROOT_DIR/lib) first, then the installed layout
# (/usr/local/lib/c640-ec). Each candidate is considered on syscheck.sh
# alone, regardless of a logger.sh pairing (logger above is sourced
# tolerantly and independently). Unlike c640-ec-control this does not
# abort when no lib dir is found: runtime --cycle-dpms* paths are exempt
# from (must not be gated by) the #42 mutation gate, and the fallback
# loggers below make them work with zero libraries (#39). Mutating paths
# fail closed in graphics_require_mutation_allowed and
# graphics_require_backup_libs below.
SYSCHECK_LIB_DIR=""
for cand in "$ROOT_DIR/lib" "/usr/local/lib/c640-ec"; do
    if [ -f "$cand/syscheck.sh" ]; then
        SYSCHECK_LIB_DIR="$cand"
        break
    fi
done
if [ -n "$SYSCHECK_LIB_DIR" ]; then
    # shellcheck source=lib/syscheck.sh
    source "$SYSCHECK_LIB_DIR/syscheck.sh" 2> /dev/null || true
fi

# Self-contained runtime fallback (#39): the installed worker
# (/usr/local/bin/chell-cdclk-fix.sh) has no sibling lib/ directory, so
# --cycle-dpms* must work with zero libraries. Define minimal log_*
# helpers ONLY when the real ones could not be loaded; checkout runs keep
# the real logger verbatim. Mutating paths additionally require the real
# backup/manifest helpers (graphics_require_backup_libs below) and fail
# closed without them -- fallback logging must never mask a missing
# manifest layer on an install/uninstall path.
if [ "$(type -t log_info 2> /dev/null)" != "function" ]; then
    log_info() {
        printf '[INFO] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_success 2> /dev/null)" != "function" ]; then
    log_success() {
        printf '[OK] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_warn 2> /dev/null)" != "function" ]; then
    log_warn() {
        printf '[WARN] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_error 2> /dev/null)" != "function" ]; then
    log_error() {
        printf '[FAIL] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_dryrun 2> /dev/null)" != "function" ]; then
    log_dryrun() {
        printf '[DRY-RUN] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_section 2> /dev/null)" != "function" ]; then
    log_section() {
        printf '\n=== %s ===\n' "$*" >&2
    }
fi

# Fail-closed mutation gate (#42) for the install paths of this script.
# --cycle-dpms* runtime paths never call this. When lib/syscheck.sh could
# not be loaded at all, mutating paths are blocked instead of silently
# proceeding — even under --dry-run, because the tier cannot be evaluated
# (unlike the normal DRY_RUN warn-and-bypass when syscheck is loaded).
graphics_require_mutation_allowed() {
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        if command -v log_error > /dev/null 2>&1; then
            log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        else
            echo "ERROR: syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system." >&2
        fi
        return 1
    fi
    syscheck_require_mutation_allowed graphics
}

# Fail-closed backup/manifest guard for mutating paths (#39/#41). The
# installed worker copy has no lib/backup.sh, so installer/uninstall
# entry points require the checkout copy of the backup/manifest helpers
# BEFORE any mutation (file copy, rm, service enable). Runtime
# --cycle-dpms* paths never call this. Callers invoke it only when an
# actual (non-dry-run) mutation is about to run.
graphics_require_backup_libs() {
    local context="${1:-mutate the system}"
    local missing=""
    local fn
    for fn in backup_file_manifest_aware manifest_has_target manifest_add_entry manifest_add_service manifest_service_record_state manifest_unit_teardown_state systemctl_query_state rollback_component "${@:2}"; do
        if [ "$(type -t "$fn" 2> /dev/null)" != "function" ]; then
            missing="$missing $fn"
        fi
    done
    if [ -z "$MODPROBE_CONF" ]; then
        missing="$missing CHELL_SHARED_MODPROBE_TARGET"
    fi
    if [ -n "$missing" ]; then
        log_error "lib/backup.sh helpers unavailable (missing:$missing); refusing to $context from this copy. Re-run from a full repo checkout so backup/manifest tracking is available."
        return 1
    fi
    return 0
}

# R2 (round 3 finding 2) + Stage B (round 4 finding 2): symlink-safe
# atomic writes. A named pipe, directory or device at a destination (or
# at our staging path) must never be written through: `cat > fifo` would
# block and a device would be clobbered. Regular symlinks ARE allowed,
# including dangling ones: cp -a backs up the link itself and a
# same-directory `mv -fT` replaces the link, leaving its referent
# untouched. A symlink to a DIRECTORY is NOT allowed: plain `mv -f src
# link-to-dir` moves src INTO the directory (the link's referent)
# instead of replacing the link, so the staged bytes land in an
# unexpected place and the link survives. `-T` treats the destination
# as a plain file and replaces the link itself; it is a GNU coreutils /
# uutils option (already relied upon in scripts/sysreport.sh) and
# busybox is not relied upon here. We also refuse directory symlinks
# UPFRONT as defence in depth, so the rename is never asked to clean up
# one. This predicate therefore rejects any existing path that is
# neither a regular file nor a symlink, and any symlink whose referent
# is a directory. The "Refusing to replace" prefix and "not a regular
# file" phrase are kept for the install-smoke S4 fifo check.
graphics_refuse_nonregular() {
    local path="$1"
    local what="$2"
    if { [ -e "$path" ] || [ -L "$path" ]; } && { { [ ! -f "$path" ] && [ ! -L "$path" ]; } || { [ -L "$path" ] && [ -d "$path" ]; }; }; then
        log_error "Refusing to replace $what $path: it exists and is not a regular file or symlink, or is a symlink to a directory; remove it manually and re-run."
        return 1
    fi
    return 0
}

# PID-suffixed staging path in the destination's own directory, so the
# final `mv -fT` is an atomic same-filesystem rename (same directory =>
# one filesystem; distinct concurrent PIDs never collide with each
# other or with a live destination). The deterministic $$ name (rather
# than mktemp) keeps the hermetic log-only sudo stub's staging path
# reproducible -- that stub never materialises the file, so a random
# mktemp name would make its log lines unpredictable. The destination
# directories here are root-owned, which is why staging, the rename and
# the stale-name sweep all run through sudo. `-T` is GNU/uutils (see
# scripts/sysreport.sh), not an assumed busybox feature.
graphics_staging_path() {
    local dest="$1"
    local dest_dir
    dest_dir="$(dirname "$dest")"
    printf '%s\n' "${dest_dir}/.chell-cdclk.tmp.$$"
}

graphics_prepare_atomic_tmp() {
    local tmp="$1"
    graphics_refuse_nonregular "$tmp" "staging file" || return 1
    if [ -e "$tmp" ] || [ -L "$tmp" ]; then
        # Stale staging file (or a symlink planted at that name) from an
        # interrupted run: remove the NAME, not the referent. `sudo rm
        # -f` only sweeps regular files and symlinks; a directory or a
        # symlink-to-directory planted at the deterministic staging name
        # is refused by graphics_refuse_nonregular above, so rm -f is
        # never asked to remove a directory here.
        if ! sudo rm -f "$tmp"; then
            log_error "Failed to remove stale staging file $tmp; aborting."
            return 1
        fi
    fi
    return 0
}

# Write stdin to a staging file, chmod it, then atomically rename over
# dest. Every step is guarded; every failure after the staging file may
# exist is cleaned up (`sudo rm -f || true`). Callers invoke this under
# `|| rc=$?` with errexit suppressed, so all returns are explicit.
graphics_atomic_write_file() {
    local dest="$1"
    local mode="$2"
    local dest_dir
    dest_dir="$(dirname "$dest")"
    local tmp
    tmp="$(graphics_staging_path "$dest")"
    local rc=0

    if ! sudo mkdir -p "$dest_dir"; then
        log_error "Failed to create $dest_dir for $dest; aborting."
        return 1
    fi
    graphics_prepare_atomic_tmp "$tmp" || return 1

    sudo tee -- "$tmp" > /dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_error "Failed to write staging file $tmp for $dest; aborting."
        sudo rm -f "$tmp" || true
        return 1
    fi
    if ! sudo chmod "$mode" "$tmp"; then
        log_error "Failed to chmod staging file $tmp for $dest; aborting."
        sudo rm -f "$tmp" || true
        return 1
    fi
    if ! sudo mv -fT "$tmp" "$dest"; then
        log_error "Failed to move staging file $tmp to $dest; aborting."
        sudo rm -f "$tmp" || true
        return 1
    fi
    # Stage B (round 4 finding 2): verify the replace landed as a regular
    # file. -T never dereferences a directory symlink at dest, and the
    # upfront refusal already rejected one, so this catches a link (or
    # other non-regular path) replanted between that refusal and the
    # rename. Hermetic-safe: the log-only sudo stub never materialises
    # dest, so fail only on an actual symlink or an existing non-regular
    # path -- NOT a strict [ ! -f ] (which would fail every stubbed
    # test). The staged bytes were already moved to dest on this path,
    # so do NOT rm dest or tmp: abort without a success claim and let
    # the operator inspect.
    if [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -f "$dest" ]; }; then
        log_error "Post-install verification failed: $dest is not a regular file after atomic replace (possibly replanted concurrently); staged content was moved there. Inspect manually and re-run; aborting without success claim."
        return 1
    fi
    return 0
}

# Same sequence from a source file. Keep the combined -Dm flag: the
# hermetic installer pins match its exact log form (`install -Dm755`).
graphics_atomic_install_file() {
    local src="$1"
    local dest="$2"
    local mode="$3"
    local dest_dir
    dest_dir="$(dirname "$dest")"
    local tmp
    tmp="$(graphics_staging_path "$dest")"

    if ! sudo mkdir -p "$dest_dir"; then
        log_error "Failed to create $dest_dir for $dest; aborting."
        return 1
    fi
    graphics_prepare_atomic_tmp "$tmp" || return 1
    if ! sudo install -Dm"$mode" "$src" "$tmp"; then
        log_error "Failed to install $src to staging file $tmp for $dest; aborting."
        sudo rm -f "$tmp" || true
        return 1
    fi
    if ! sudo mv -fT "$tmp" "$dest"; then
        log_error "Failed to move staging file $tmp to $dest; aborting."
        sudo rm -f "$tmp" || true
        return 1
    fi
    # Same hermetic-safe post-check as graphics_atomic_write_file: -T
    # prevents a directory symlink from redirecting the staged bytes,
    # and this catches any non-regular path replanted at dest after the
    # upfront refusal. Do NOT rm dest/tmp here -- the staged content was
    # already moved to dest, so abort without a success claim only.
    if [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -f "$dest" ]; }; then
        log_error "Post-install verification failed: $dest is not a regular file after atomic replace (possibly replanted concurrently); staged content was moved there. Inspect manually and re-run; aborting without success claim."
        return 1
    fi
    return 0
}

# Verify the backup recorded by the lib actually exists before any
# overwrite. BACKUP_LAST_PATH is set by lib/backup.sh's backup_file
# ONLY when the target existed; an empty value means there was nothing
# to back up, not a failure. This checks a missing backup copy; a
# partial/truncated existing copy remains a lib/#54 residual.
graphics_backup_checked() {
    local target="$1"
    local component="$2"
    local bp=""
    BACKUP_LAST_PATH=""
    if ! backup_file_manifest_aware "$target" "$component"; then
        return 1
    fi
    bp="${BACKUP_LAST_PATH:-}"
    if [ -n "$bp" ]; then
        # A root-private snapshot may be hidden from the installer user.
        # Only confirmed presence permits the overwrite.
        local probe_rc=0
        graphics_path_absent "$bp" || probe_rc=$?
        if [ "$probe_rc" -ne 1 ]; then
            log_error "Backup verification failed for $target: cannot confirm the backup at $bp (probe rc=$probe_rc); aborting before overwriting $target."
            return 1
        fi
    fi
    return 0
}

# Ensure a manifest record exists for a target (merged #54 contract):
# capture manifest_has_target's rc instead of treating every nonzero
# as "absent" -- rc 0 = tracked, rc 1 = absent, rc > 1 = corrupt/
# unreadable manifest (ownership UNKNOWN), which must abort rather
# than silently re-record. stderr is deliberately NOT redirected:
# the lib's own corrupt-manifest diagnostic stays visible and this
# helper adds its own contextual log_error. The rc > 1 branch is the
# live corrupt/unreadable contract of the merged #54 lib/backup.sh
# (bash callers see rc 2 for both; its python helper distinguishes
# rc 2 corrupt / rc 3 unreadable); uninstall/install gates abort on
# a corrupt manifest before any mutation. (Pre-#40 libs folded
# corrupt JSON to rc 1; out of scope here.) Between-backup-and-
# ensure window: an rc > 1
# (rc=2) arising after backup but before this ensure aborts after
# that file's install/write already happened (honest abort rc 1,
# no success claim); install preflight narrows the
# starting-corrupt case. Callers run under `|| return 1` / `|| exit 1`
# (errexit suppressed inside), so every failure is checked here.
graphics_ensure_manifest_entry() {
    local target="$1"
    local existed="$2"
    local rc=0
    manifest_has_target "$target" || rc=$?
    if [ "$rc" -gt 1 ]; then
        log_error "manifest corrupt/unreadable (manifest_has_target rc=$rc for $target); aborting."
        return 1
    fi
    if [ "$rc" -eq 1 ]; then
        if ! manifest_add_entry "$target" "graphics" "$existed"; then
            log_error "Failed to record $target in the manifest; aborting."
            return 1
        fi
    fi
    return 0
}

# Manifest path resolution for the service-state helpers below:
# $MANIFEST_FILE when set (real lib/backup.sh and the test stub lib
# both define it), else $MANIFEST_DIR/install-manifest.json (the real
# lib defines MANIFEST_DIR from CROS_ENABLEMENT_MANIFEST_DIR), else
# the env/default directory. This mirrors the lib's own resolution
# without depending on the lib vars having been loaded into this copy.
graphics_manifest_file() {
    printf '%s\n' "${MANIFEST_FILE:-${MANIFEST_DIR:-${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}}/install-manifest.json}"
}

# Only an lstat ENOENT proves that a recovery file is absent. A
# permission-hidden entry must still gate legacy cleanup and install.
# 0 absent, 1 present (including dangling links), 2 unverifiable.
graphics_path_absent() {
    local path="$1" result="" probe='
import os, sys
try:
    os.lstat(sys.argv[1])
except FileNotFoundError:
    print("absent")
except OSError:
    sys.exit(1)
else:
    print("present")
'
    if [ -e "$path" ] || [ -L "$path" ]; then
        return 1
    fi
    if ! result="$(python3 -c "$probe" "$path" 2> /dev/null)"; then
        [ "${DRY_RUN:-0}" != "1" ] && [ "${2:-}" != "direct" ] || return 2
        result="$(sudo -n python3 -c "$probe" "$path" 2> /dev/null)" || return 2
    fi
    case "$result" in
        absent) return 0 ;;
        present) return 1 ;;
        *) return 2 ;;
    esac
}

# A hidden file and a truly absent file in an unsearchable directory
# both require a privileged reader. Never infer absence from sudo's
# exit status. Keep dry-run local and free of sudo calls.
graphics_state_reader() {
    local file="$1"
    shift
    if [ ! -r "$file" ] && [ "${DRY_RUN:-0}" != "1" ] \
        && ! graphics_path_absent "$file" direct && sudo -n true 2> /dev/null; then
        sudo -n python3 - "$file" "$@"
    else
        python3 - "$file" "$@"
    fi
}

graphics_clear_recovery_file() {
    local file="$1"
    graphics_path_absent "$file" && return 0
    if rm -f "$file" 2> /dev/null && graphics_path_absent "$file"; then
        return 0
    fi
    sudo rm -f "$file" && graphics_path_absent "$file"
}

# Capture the originally recorded chell-cdclk-fix.service state and
# the unit file record from the manifest BEFORE rollback consumes
# them (#60 P1 Stage 3). Prints key=value lines for the bash caller:
# svc_record=0 and unit_record=0 when the manifest is absent, else
# svc_was_enabled/svc_was_active (only when a graphics service record
# for chell-cdclk-fix.service exists) and unit_was_existing (only
# when a record for the unit target exists; unit record: first
# match wins; service records: duplicate/malformed -> rc4 below).
# Exit 3 = manifest unparseable, not a regular file, or unstat-able
# (PermissionError/other OSError; a lexisting FIFO/directory/dangling
# symlink is corrupt, never absent, and is never opened; only an
# lstat FileNotFoundError proves absence), exit 4 = a matching record
# is malformed
# (was_enabled/was_active/was_existing not boolean) or the service
# record is duplicated (more than one matching graphics
# chell-cdclk-fix.service record).
graphics_capture_manifest_service_state() {
    local manifest_file="$1"
    local target_service_file="$2"
    local capture_rc=0
    graphics_state_reader "$manifest_file" "$target_service_file" << 'PYEOF' || capture_rc=$?
import json, os, sys

manifest_path, service_file = sys.argv[1], sys.argv[2]
try:
    os.lstat(manifest_path)
except FileNotFoundError:
    print("svc_record=0")
    print("unit_record=0")
    sys.exit(0)
except OSError:
    sys.exit(3)
if not os.path.isfile(manifest_path):
    sys.exit(3)
try:
    with open(manifest_path) as f:
        data = json.load(f)
except Exception:
    sys.exit(3)
if not isinstance(data, dict):
    sys.exit(3)
services = data.get("services", [])
records = data.get("records", [])
if not isinstance(services, list) or not isinstance(records, list):
    sys.exit(4)
svc_matches = [
    svc for svc in services
    if isinstance(svc, dict)
    and svc.get("name") == "chell-cdclk-fix.service"
    and svc.get("component") == "graphics"
]
for svc in svc_matches:
    if type(svc.get("was_enabled")) is not bool or type(svc.get("was_active")) is not bool:
        sys.exit(4)
if len(svc_matches) > 1:
    sys.exit(4)
svc_record = 0
svc_enabled = 0
svc_active = 0
if svc_matches:
    svc = svc_matches[0]
    svc_record = 1
    svc_enabled = 1 if svc["was_enabled"] else 0
    svc_active = 1 if svc["was_active"] else 0
unit_record = 0
unit_existing = 0
for rec in records:
    if isinstance(rec, dict) and rec.get("target") == service_file:
        if unit_record or rec.get("component") != "graphics" or rec.get("components", []) not in ([], ["graphics"]):
            sys.exit(4)
        if type(rec.get("was_existing")) is not bool:
            sys.exit(4)
        unit_record = 1
        unit_existing = 1 if rec["was_existing"] else 0
print(f"svc_record={svc_record}")
if svc_record:
    print(f"svc_was_enabled={svc_enabled}")
    print(f"svc_was_active={svc_active}")
print(f"unit_record={unit_record}")
if unit_record:
    print(f"unit_was_existing={unit_existing}")
PYEOF
    return "$capture_rc"
}

# Standalone and older installations may lack the backup library helper.
# Match lib/backup.sh by locking the parent directory until Python exits,
# before even reading the ownership and mode for the replacement.
# WARNING (heredoc expansion): the standalone writers below use UNQUOTED
# <<PYEOF heredocs expanding ${_GRAPHICS_MANIFEST_LOCK_PY}. Their embedded
# Python (and this lock body) must NEVER contain a literal dollar sign
# or backtick: the shell would expand/substitute it before Python runs.
# Keep both characters out of those bodies (tests/manifest-lock-test.sh
# asserts this statically); do not add them to strings here.
read -r -d '' _GRAPHICS_MANIFEST_LOCK_PY << 'PY' || true
import os, sys
_LOCK_FDS = []
def lock_manifest(mp):
    import fcntl, time
    try:
        fd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        deadline = time.monotonic() + 5
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                _LOCK_FDS.append(fd)
                return True
            except BlockingIOError:
                left = deadline - time.monotonic()
                if left <= 0:
                    sys.exit(f"Error: timed out waiting for manifest lock on {mp}")
                time.sleep(min(0.05, left))
    except OSError as exc:
        sys.exit(f"Error: cannot acquire manifest lock on {mp}: {exc}")

lock_manifest(sys.argv[1])
PY

# Reinsert (append-if-absent) the graphics service record for
# chell-cdclk-fix.service with the given enabled/active values
# (#60 P1 Stage 3). Rollback consumes the manifest service record,
# so when rollback or the post-rollback apply fails this durable
# record lets a retry re-apply the same desired state onto the
# restored unit. Existing records/groups/other services are
# preserved; the write is atomic (tmp + replace) preserving the
# existing manifest's mode and ownership (stat-ed before the write
# and applied to the tmp file, like the #54 save_or_exit pattern).
# A sole matching record that is boolean-valid is left in place
# with no rewrite; duplicate matching records or a malformed sole
# match are refused (return 1 before any write, file untouched).
# The manifest must already exist and parse; returns 1 otherwise
# (callers log_warn with the values so they are not silently lost).
# Writes directly when the file and its directory are writable,
# else via sudo. Retained (with append-if-absent semantics) for
# the install-time baseline write in the next stage; uninstall
# paths use graphics_upsert_service_record below instead.
graphics_reinsert_service_record() {
    local enabled="${1:-0}"
    local active="${2:-0}"
    local manifest_file=""
    manifest_file="$(graphics_manifest_file)"
    if [ ! -f "$manifest_file" ] && { graphics_path_absent "$manifest_file" || ! sudo -n test -f "$manifest_file"; }; then
        return 1
    fi
    local -a py_runner=(python3)
    if [ ! -w "$manifest_file" ] || [ ! -w "$(dirname "$manifest_file")" ] || [ ! -r "$(dirname "$manifest_file")" ]; then
        py_runner=(sudo python3)
    fi
    local reinsert_rc=0
    # WARNING: unquoted <<PYEOF below -- embedded Python must never contain $ or backticks (see _GRAPHICS_MANIFEST_LOCK_PY note).
    "${py_runner[@]}" - "$manifest_file" "$enabled" "$active" << PYEOF || reinsert_rc=$?
${_GRAPHICS_MANIFEST_LOCK_PY}
import json, stat

mp, enabled, active = sys.argv[1:4]
try:
    before = os.stat(mp)
except Exception:
    sys.exit(1)
try:
    with open(mp) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
services = data.setdefault("services", [])
if not isinstance(services, list):
    sys.exit(1)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("groups", [])
found = [
    svc for svc in services
    if isinstance(svc, dict)
    and svc.get("name") == "chell-cdclk-fix.service"
    and svc.get("component") == "graphics"
]
if len(found) > 1:
    sys.exit(1)
if found:
    if type(found[0].get("was_enabled")) is not bool or type(found[0].get("was_active")) is not bool:
        sys.exit(1)
    sys.exit(0)
services.append({
    "name": "chell-cdclk-fix.service",
    "component": "graphics",
    "was_enabled": enabled == "1",
    "was_active": active == "1",
})
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.chmod(tmp, stat.S_IMODE(before.st_mode))
try:
    os.chown(tmp, before.st_uid, before.st_gid)
except OSError:
    pass
os.replace(tmp, mp)
PYEOF
    return "$reinsert_rc"
}

# Upsert (update-in-place or append) the graphics service record for
# chell-cdclk-fix.service with the given enabled/active values. A
# sole matching name+component entry is updated in place (other
# keys and its position are preserved); when no entry matches, the
# canonical entry is appended. Duplicate matching records are
# refused rather than dropped. The write is atomic (tmp + replace)
# and preserves the existing manifest's mode and ownership (stat-ed
# before the write and applied to the tmp file, like the #54
# save_or_exit pattern). Returns 1 when the manifest is absent,
# unparseable, not a dict/list-shaped manifest, the matched entry
# is malformed (was_enabled/was_active not boolean), or more than
# one entry matches; the file is left untouched in those cases
# (every refusal happens before the tmp write). Uses the same python
# runner selection as graphics_reinsert_service_record above
# (direct when the file and its directory are writable, else sudo).
graphics_upsert_service_record() {
    local enabled="${1:-0}"
    local active="${2:-0}"
    local manifest_file=""
    manifest_file="$(graphics_manifest_file)"
    if [ ! -f "$manifest_file" ] && { graphics_path_absent "$manifest_file" || ! sudo -n test -f "$manifest_file"; }; then
        return 1
    fi
    local -a py_runner=(python3)
    if [ ! -w "$manifest_file" ] || [ ! -w "$(dirname "$manifest_file")" ] || [ ! -r "$(dirname "$manifest_file")" ]; then
        py_runner=(sudo python3)
    fi
    local upsert_rc=0
    # WARNING: unquoted <<PYEOF below -- embedded Python must never contain $ or backticks (see _GRAPHICS_MANIFEST_LOCK_PY note).
    "${py_runner[@]}" - "$manifest_file" "$enabled" "$active" << PYEOF || upsert_rc=$?
${_GRAPHICS_MANIFEST_LOCK_PY}
import json, stat

mp, enabled, active = sys.argv[1:4]
try:
    before = os.stat(mp)
except Exception:
    sys.exit(1)
try:
    with open(mp) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
services = data.setdefault("services", [])
if not isinstance(services, list):
    sys.exit(1)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("groups", [])
found = [
    i for i, svc in enumerate(services)
    if isinstance(svc, dict)
    and svc.get("name") == "chell-cdclk-fix.service"
    and svc.get("component") == "graphics"
]
if len(found) > 1:
    sys.exit(1)
if found:
    first = services[found[0]]
    if type(first.get("was_enabled")) is not bool or type(first.get("was_active")) is not bool:
        sys.exit(1)
    first["was_enabled"] = enabled == "1"
    first["was_active"] = active == "1"
else:
    services.append({
        "name": "chell-cdclk-fix.service",
        "component": "graphics",
        "was_enabled": enabled == "1",
        "was_active": active == "1",
    })
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.chmod(tmp, stat.S_IMODE(before.st_mode))
try:
    os.chown(tmp, before.st_uid, before.st_gid)
except OSError:
    pass
os.replace(tmp, mp)
PYEOF
    return "$upsert_rc"
}

# List retained graphics file-record targets still in the manifest
# after rollback_component "graphics" returns (Stage R6-2, round-6
# P2): prints each deduped target (one per line, manifest order
# preserved) for records whose component is "graphics", and exits 1
# when any such record remains. Records-only by design: a retained
# deferred service record already implies rollback_component returned
# nonzero (the lib deferred-service gate), so this detector only has
# to distinguish scope-skipped file records, which alone leave
# rollback at rc 0 while the component is incompletely restored.
# Component-scoped: other components' retained records never count.
# Exit 0 (no output) when no graphics record remains or the manifest
# is absent (lstat FileNotFoundError only). Exit 2 when the manifest
# cannot be trusted: it is unstat-able (PermissionError/other OSError),
# lstats but is not a regular file, is unparseable, is
# not a dict, its records value is not a list, or a graphics record's
# target is not a non-empty string (fail closed: the caller must not
# claim completion on an unverifiable manifest; the fallback direct
# python likewise cannot prove absence in an unsearchable dir
# (lstat EACCES -> exit 2), including a truly absent file there
# when elevated access is unavailable).
graphics_retained_graphics_records() {
    local manifest_file=""
    manifest_file="$(graphics_manifest_file)"
    local retained_rc=0
    graphics_state_reader "$manifest_file" << 'PYEOF' || retained_rc=$?
import json, os, sys

manifest_path = sys.argv[1]
try:
    os.lstat(manifest_path)
except FileNotFoundError:
    sys.exit(0)
except OSError:
    sys.exit(2)
if not os.path.isfile(manifest_path):
    sys.exit(2)
try:
    with open(manifest_path) as f:
        data = json.load(f)
except Exception:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
records = data.get("records", [])
if not isinstance(records, list):
    sys.exit(2)
seen = set()
targets = []
for rec in records:
    if not isinstance(rec, dict):
        sys.exit(2)
    owners = rec.get("components", [])
    if not isinstance(owners, list) or any(not isinstance(owner, str) for owner in owners):
        sys.exit(2)
    if rec.get("component") != "graphics" and "graphics" not in owners:
        continue
    target = rec.get("target")
    if not isinstance(target, str) or not target:
        sys.exit(2)
    if target not in seen:
        seen.add(target)
        targets.append(target)
for target in targets:
    print(target)
sys.exit(1 if targets else 0)
PYEOF
    return "$retained_rc"
}

# Vendor-unit probe (Stage R2, finding 2): a vendor-shipped
# chell-cdclk-fix.service in a system unit directory means the unit
# is NOT installer-created even when the /etc unit record says
# was_existing=0, so svc-record contradictions against such a unit
# are genuine original state and must not be sanitized away.
# Probe dirs default to the standard system dirs and are
# overridable (space-separated) via CROS_GRAPHICS_VENDOR_UNIT_DIRS
# as a test seam. The ${VAR-default} form (no colon) means an
# explicitly empty override yields an empty probe list (the loop
# below no-ops and returns 1), while unset yields the defaults.
# Returns 0 when any probe dir contains the unit
# (-e or a dangling symlink -L), 1 otherwise. Errexit-safe: every
# test is in a condition context at the call sites.
graphics_vendor_unit_present() {
    local vendor_dirs="${CROS_GRAPHICS_VENDOR_UNIT_DIRS-/usr/lib/systemd/system /lib/systemd/system /run/systemd/system /usr/local/lib/systemd/system}"
    local -a vendor_dir_list=()
    read -r -a vendor_dir_list <<< "$vendor_dirs"
    local vendor_dir=""
    for vendor_dir in "${vendor_dir_list[@]}"; do
        if [ -e "$vendor_dir/chell-cdclk-fix.service" ] || [ -L "$vendor_dir/chell-cdclk-fix.service" ]; then
            return 0
        fi
    done
    return 1
}

# Remove the sole matching graphics service record for
# chell-cdclk-fix.service from the manifest (Stage R2, finding 2),
# preserving everything else (other keys, sibling
# services/records/groups, manifest mode and ownership via the
# same stat-preserve tmp+replace pattern as the upsert helper).
# Duplicate matching records or a malformed sole match are
# refused rather than removed en masse. Uses the same python
# runner selection as graphics_upsert_service_record (direct when
# the file and its directory are writable, else sudo). Returns 1
# when the manifest is absent, unparseable, not a dict, its
# services value is not a list, no matching entry exists, more
# than one entry matches, or the sole match is malformed
# (was_enabled/was_active not boolean); the file is left untouched
# on every load/filter failure (every refusal happens before the
# tmp write).
graphics_remove_service_record() {
    local manifest_file=""
    manifest_file="$(graphics_manifest_file)"
    if [ ! -f "$manifest_file" ] && { graphics_path_absent "$manifest_file" || ! sudo -n test -f "$manifest_file"; }; then
        return 1
    fi
    local -a py_runner=(python3)
    if [ ! -w "$manifest_file" ] || [ ! -w "$(dirname "$manifest_file")" ] || [ ! -r "$(dirname "$manifest_file")" ]; then
        py_runner=(sudo python3)
    fi
    local remove_rc=0
    # WARNING: unquoted <<PYEOF below -- embedded Python must never contain $ or backticks (see _GRAPHICS_MANIFEST_LOCK_PY note).
    "${py_runner[@]}" - "$manifest_file" << PYEOF || remove_rc=$?
${_GRAPHICS_MANIFEST_LOCK_PY}
import json, stat

mp = sys.argv[1]
try:
    before = os.stat(mp)
except Exception:
    sys.exit(1)
try:
    with open(mp) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
services = data.get("services")
if not isinstance(services, list):
    sys.exit(1)
found = [
    svc for svc in services
    if isinstance(svc, dict)
    and svc.get("name") == "chell-cdclk-fix.service"
    and svc.get("component") == "graphics"
]
if len(found) != 1:
    sys.exit(1)
if type(found[0].get("was_enabled")) is not bool or type(found[0].get("was_active")) is not bool:
    sys.exit(1)
kept = [
    svc for svc in services
    if not (
        isinstance(svc, dict)
        and svc.get("name") == "chell-cdclk-fix.service"
        and svc.get("component") == "graphics"
    )
]
if len(kept) == len(services):
    sys.exit(1)
data["services"] = kept
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.chmod(tmp, stat.S_IMODE(before.st_mode))
try:
    os.chown(tmp, before.st_uid, before.st_gid)
except OSError:
    pass
os.replace(tmp, mp)
PYEOF
    return "$remove_rc"
}

# Pending-regeneration marker (#60 P1): install/uninstall edit or
# restore "$GRUB_FILE" and then regenerate the boot configuration.
# If regeneration fails, that failure must not be forgotten on the next
# run just because rollback consumed the manifest records (uninstall)
# or nomodeset is no longer present in /proc/cmdline|grub (install).
# Record the pending regeneration in a marker file BEFORE editing the
# GRUB file (install) / before rollback (uninstall), and clear it only
# after a successful regeneration. All helpers are errexit-safe: they
# are called from functions whose callers dispatch with `|| exit 1` /
# `|| return 1`, which suppresses set -e inside the callee, so every
# failing command is checked explicitly and every path returns an
# explicit status.
graphics_pending_regen_file() {
    printf '%s\n' "${MANIFEST_DIR:-${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}}/graphics-${1:-regen}.pending"
}

graphics_pending_regen_exists() {
    ! graphics_path_absent "$(graphics_pending_regen_file "${1:-}")"
}

graphics_pending_regen_write() {
    local pending_file
    local pending_dir
    local pending_tmp
    pending_file="$(graphics_pending_regen_file "${1:-}")"
    pending_dir="$(dirname "$pending_file")"
    pending_tmp="${pending_file}.tmp.$$"
    if ! mkdir -p "$pending_dir" 2> /dev/null; then
        if ! sudo mkdir -p "$pending_dir"; then
            log_error "Failed to create pending-regeneration directory $pending_dir; aborting before editing the boot configuration."
            return 1
        fi
    fi
    # Refuse a non-regular destination or staging name upfront (real
    # directory, FIFO, or directory symlink): a plain rename would move
    # the staged file INTO a directory destination instead of replacing
    # it and then report success on the directory's existence. Regular
    # files, symlinks to regular files, and dangling symlinks are
    # allowed -- the rename below replaces the link itself.
    if ! graphics_refuse_nonregular "$pending_file" "pending GRUB/boot regeneration marker"; then
        log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
        return 1
    fi
    if ! graphics_refuse_nonregular "$pending_tmp" "staging file"; then
        log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
        return 1
    fi
    if [ -w "$pending_dir" ]; then
        # Sweep a stale staging NAME first (regular file or symlink):
        # writing through a planted symlink at the predictable tmp
        # name would scribble on its referent instead of the stage.
        if [ -e "$pending_tmp" ] || [ -L "$pending_tmp" ]; then
            if ! rm -f "$pending_tmp" 2> /dev/null; then
                log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
                return 1
            fi
        fi
        if ! printf '%s\n' "pending" > "$pending_tmp" 2> /dev/null; then
            rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
        if ! mv -fT "$pending_tmp" "$pending_file" 2> /dev/null; then
            rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
    else
        if ! graphics_path_absent "$pending_tmp"; then
            if ! sudo rm -f "$pending_tmp"; then
                log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
                return 1
            fi
        fi
        if ! sudo tee "$pending_tmp" <<< "pending" > /dev/null; then
            sudo rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
        if ! sudo mv -fT "$pending_tmp" "$pending_file"; then
            sudo rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
    fi
    # Hermetic-safe success check (mirrors the atomic writers): fail
    # only on an actual symlink or an existing non-regular path -- the
    # log-only sudo stub may never materialise the destination.
    if [ -L "$pending_file" ] || { [ -e "$pending_file" ] && [ ! -f "$pending_file" ]; }; then
        log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
        return 1
    fi
    return 0
}

graphics_pending_regen_clear() {
    local pending_file
    pending_file="$(graphics_pending_regen_file "${1:-}")"
    graphics_clear_recovery_file "$pending_file" && return 0
    # Clear failure is a warning only, never fatal: the marker stays in
    # place, the caller still reports success, and a later run simply
    # re-runs regeneration idempotently before clearing again.
    log_warn "Failed to clear pending GRUB/boot regeneration marker $pending_file; it will be retried (idempotent regeneration) on the next default graphics install/uninstall run."
    return 0
}

# Uninstall provenance tombstone (#60 round-7 P2): a partial or
# interrupted uninstall may restore an original worker/unit and let
# rollback consume its manifest record while a sibling graphics
# record remains. Per-invocation tracked flags alone cannot tell a
# later retry that the now-untracked file is a restored original, so
# legacy cleanup (CROS_GRAPHICS_REMOVE_UNTRACKED=1) is permitted only
# on a positively identified legacy-only first uninstall (see the
# eligibility computation in uninstall_graphics). This marker records
# that a managed uninstall was attempted; it is never cleared by an
# uninstall (clearing it on success would let a second opt-in
# uninstall delete the preserved originals), and a fully successful
# install clears it (a fresh install re-establishes managed state).
# Helpers clone the pending-regeneration marker pattern above.
graphics_uninstall_provenance_file() {
    printf '%s\n' "${MANIFEST_DIR:-${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}}/graphics-uninstall-provenance.pending"
}

graphics_uninstall_provenance_exists() {
    ! graphics_path_absent "$(graphics_uninstall_provenance_file)"
}

graphics_uninstall_provenance_write() {
    local provenance_file
    local provenance_dir
    local provenance_tmp
    provenance_file="$(graphics_uninstall_provenance_file)"
    provenance_dir="$(dirname "$provenance_file")"
    provenance_tmp="${provenance_file}.tmp.$$"
    if ! mkdir -p "$provenance_dir" 2> /dev/null; then
        if ! sudo mkdir -p "$provenance_dir"; then
            log_error "Failed to create uninstall provenance directory $provenance_dir; aborting before rollback."
            return 1
        fi
    fi
    # Refuse a non-regular destination or staging name upfront (real
    # directory, FIFO, or directory symlink), exactly as the
    # pending-regeneration writer does: callers invoke this helper only
    # when the path is not already a regular file or symlink, so a
    # planted directory/FIFO reaches this refusal and aborts.
    if ! graphics_refuse_nonregular "$provenance_file" "uninstall provenance marker"; then
        log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
        return 1
    fi
    if ! graphics_refuse_nonregular "$provenance_tmp" "staging file"; then
        log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
        return 1
    fi
    if [ -w "$provenance_dir" ]; then
        # Sweep a stale staging NAME first (regular file or symlink).
        if [ -e "$provenance_tmp" ] || [ -L "$provenance_tmp" ]; then
            if ! rm -f "$provenance_tmp" 2> /dev/null; then
                log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
                return 1
            fi
        fi
        if ! printf '%s\n' "managed" > "$provenance_tmp" 2> /dev/null; then
            rm -f "$provenance_tmp" 2> /dev/null || true
            log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
            return 1
        fi
        if ! mv -fT "$provenance_tmp" "$provenance_file" 2> /dev/null; then
            rm -f "$provenance_tmp" 2> /dev/null || true
            log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
            return 1
        fi
    else
        if ! graphics_path_absent "$provenance_tmp"; then
            if ! sudo rm -f "$provenance_tmp"; then
                log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
                return 1
            fi
        fi
        if ! sudo tee "$provenance_tmp" <<< "managed" > /dev/null; then
            sudo rm -f "$provenance_tmp" 2> /dev/null || true
            log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
            return 1
        fi
        if ! sudo mv -fT "$provenance_tmp" "$provenance_file"; then
            sudo rm -f "$provenance_tmp" 2> /dev/null || true
            log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
            return 1
        fi
    fi
    # Hermetic-safe success check: fail only on an actual symlink or an
    # existing non-regular path (the log-only sudo stub may never
    # materialise the destination).
    if [ -L "$provenance_file" ] || { [ -e "$provenance_file" ] && [ ! -f "$provenance_file" ]; }; then
        log_error "Failed to record uninstall provenance in $provenance_file; aborting before rollback."
        return 1
    fi
    return 0
}

graphics_uninstall_provenance_clear() {
    local provenance_file
    provenance_file="$(graphics_uninstall_provenance_file)"
    graphics_clear_recovery_file "$provenance_file" && return 0
    # Clear failure is a warning only, never fatal: the tombstone stays
    # in place, so legacy cleanup stays ineligible until a later fully
    # successful install clears it. (No guidance here suggests removing
    # the tombstone to re-enable the legacy-cleanup opt-in.)
    log_warn "Failed to clear uninstall provenance $provenance_file; the tombstone remains and will be retried on the next fully successful graphics install."
    return 0
}

# Interruption-safe service-state journal (Stage R1, round 3 finding 1):
# uninstall records the derived desired chell-cdclk-fix.service state BEFORE
# quiesce/rollback/rm/post-apply, and a retry resumes from it even after
# rollback has consumed the manifest records (an in-manifest record alone
# cannot survive that consumption). This is a SINGLE-LINE JSON file with
# exactly these keys: version (int 1), unit (chell-cdclk-fix.service),
# desired_enabled/desired_active/sanitize_delete (strict booleans), and
# source (manifest-service-record|fresh-install-default|
# explicit-legacy-cleanup). Read is strict (version skew, missing/extra
# keys or wrong types => rc 2 => abort before any mutation); clear is
# warn-only rc 0 so a retry re-runs the idempotent post-apply. Install
# paths enforce fail-closed via graphics_check_uninstall_journal: a valid
# or malformed pending journal blocks install until the pending uninstall
# is completed or explicitly discarded (the only install-side mutation is
# that explicit discard rm). A valid journal is authoritative over a fresh
# manifest capture on the uninstall retry.
# Durability caveat: process-interruption-safe (operator kill/retry); NOT
# power-loss durable -- no fsync here or in the manifest/unit writes.
# Recovery is at-least-once for unit side effects; boolean enabled/active
# state converges.
graphics_pending_service_state_file() {
    printf '%s\n' "${MANIFEST_DIR:-${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}}/graphics-service-state.pending.json"
}

graphics_pending_service_state_exists() {
    ! graphics_path_absent "$(graphics_pending_service_state_file)"
}

graphics_pending_service_state_write() {
    local enabled="${1:-}"
    local active="${2:-}"
    local source="${3:-}"
    local sanitize_delete="${4:-}"
    # Prevalidate every value in bash: the JSON is then emitted with
    # fixed syntax and needs no escaping.
    case "$enabled" in
        0 | 1) ;;
        *)
            log_error "Invalid desired_enabled='$enabled' for pending service-state journal; refusing to write."
            return 1
            ;;
    esac
    case "$active" in
        0 | 1) ;;
        *)
            log_error "Invalid desired_active='$active' for pending service-state journal; refusing to write."
            return 1
            ;;
    esac
    case "$sanitize_delete" in
        0 | 1) ;;
        *)
            log_error "Invalid sanitize_delete='$sanitize_delete' for pending service-state journal; refusing to write."
            return 1
            ;;
    esac
    case "$source" in
        manifest-service-record | fresh-install-default | explicit-legacy-cleanup) ;;
        *)
            log_error "Invalid source='$source' for pending service-state journal; refusing to write."
            return 1
            ;;
    esac
    # The 0/1 args are bash-side booleans; the JSON schema requires
    # strict JSON booleans, so translate them before emitting the line.
    local enabled_json="false"
    local active_json="false"
    local sanitize_json="false"
    if [ "$enabled" = "1" ]; then
        enabled_json="true"
    fi
    if [ "$active" = "1" ]; then
        active_json="true"
    fi
    if [ "$sanitize_delete" = "1" ]; then
        sanitize_json="true"
    fi
    local pending_file
    local pending_dir
    local pending_tmp
    pending_file="$(graphics_pending_service_state_file)"
    pending_dir="$(dirname "$pending_file")"
    pending_tmp="${pending_file}.tmp.$$"
    if ! mkdir -p "$pending_dir" 2> /dev/null; then
        if ! sudo mkdir -p "$pending_dir"; then
            log_error "Failed to create pending service-state journal directory $pending_dir; aborting before quiesce/rollback."
            return 1
        fi
    fi
    # Refuse a non-regular destination or staging name upfront (real
    # directory, FIFO, or directory symlink): a plain rename would move
    # the staged file INTO a directory destination instead of replacing
    # it and then report success on the directory's existence. Regular
    # files, symlinks to regular files, and dangling symlinks are
    # allowed -- the rename below replaces the link itself.
    if ! graphics_refuse_nonregular "$pending_file" "pending service-state journal"; then
        log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
        return 1
    fi
    if ! graphics_refuse_nonregular "$pending_tmp" "staging file"; then
        log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
        return 1
    fi
    if [ -w "$pending_dir" ]; then
        # Sweep a stale staging NAME first (regular file or symlink):
        # writing through a planted symlink at the predictable tmp
        # name would scribble on its referent instead of the stage.
        if [ -e "$pending_tmp" ] || [ -L "$pending_tmp" ]; then
            if ! rm -f "$pending_tmp" 2> /dev/null; then
                log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
                return 1
            fi
        fi
        if ! printf '{"version":1,"unit":"chell-cdclk-fix.service","desired_enabled":%s,"desired_active":%s,"source":"%s","sanitize_delete":%s}\n' "$enabled_json" "$active_json" "$source" "$sanitize_json" > "$pending_tmp" 2> /dev/null; then
            rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
            return 1
        fi
        if ! mv -fT "$pending_tmp" "$pending_file" 2> /dev/null; then
            rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
            return 1
        fi
    else
        if ! graphics_path_absent "$pending_tmp"; then
            if ! sudo rm -f "$pending_tmp"; then
                log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
                return 1
            fi
        fi
        local journal_json
        if ! printf -v journal_json '{"version":1,"unit":"chell-cdclk-fix.service","desired_enabled":%s,"desired_active":%s,"source":"%s","sanitize_delete":%s}' "$enabled_json" "$active_json" "$source" "$sanitize_json" \
            || ! sudo tee "$pending_tmp" <<< "$journal_json" > /dev/null; then
            sudo rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
            return 1
        fi
        if ! sudo mv -fT "$pending_tmp" "$pending_file"; then
            sudo rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
            return 1
        fi
    fi
    # Hermetic-safe success check (mirrors the atomic writers): fail
    # only on an actual symlink or an existing non-regular path -- the
    # log-only sudo stub may never materialise the destination.
    if [ -L "$pending_file" ] || { [ -e "$pending_file" ] && [ ! -f "$pending_file" ]; }; then
        log_error "Failed to record pending service-state journal $pending_file; aborting before quiesce/rollback."
        return 1
    fi
    return 0
}

graphics_pending_service_state_read() {
    local pending_file
    pending_file="$(graphics_pending_service_state_file)"
    local read_rc=0
    graphics_state_reader "$pending_file" << 'PYEOF' || read_rc=$?
import json, os, sys

pending_path = sys.argv[1]
try:
    os.lstat(pending_path)
except FileNotFoundError:
    sys.exit(42)  # reserved for proven absence; sudo failures can return 1
except OSError:
    sys.exit(2)
if not os.path.isfile(pending_path):
    sys.exit(2)
try:
    with open(pending_path) as f:
        state = json.load(f)
except Exception:
    sys.exit(2)
expected = {
    "version", "unit", "desired_enabled", "desired_active",
    "source", "sanitize_delete",
}
if not isinstance(state, dict) or set(state.keys()) != expected:
    sys.exit(2)
if type(state["version"]) is not int or state["version"] != 1:
    sys.exit(2)
if type(state["unit"]) is not str or state["unit"] != "chell-cdclk-fix.service":
    sys.exit(2)
if type(state["desired_enabled"]) is not bool or type(state["desired_active"]) is not bool:
    sys.exit(2)
if type(state["sanitize_delete"]) is not bool:
    sys.exit(2)
if state["source"] not in ("manifest-service-record", "fresh-install-default", "explicit-legacy-cleanup"):
    sys.exit(2)
print(f"desired_enabled={1 if state['desired_enabled'] else 0}")
print(f"desired_active={1 if state['desired_active'] else 0}")
print(f"source={state['source']}")
print(f"sanitize_delete={1 if state['sanitize_delete'] else 0}")
PYEOF
    case "$read_rc" in
        0) return 0 ;;
        42) return 1 ;;
        *) return 2 ;;
    esac
}

graphics_pending_service_state_clear() {
    local pending_file
    pending_file="$(graphics_pending_service_state_file)"
    graphics_clear_recovery_file "$pending_file" && return 0
    # Clear failure is a warning only: recovery is at-least-once. A kill
    # after a successful post-apply start but before this clear makes the
    # retry re-run the quiesce stop plus the oneshot start; only the final
    # enabled/active booleans converge -- there is no exactly-once
    # guarantee for the unit's side effects.
    log_warn "Failed to clear pending service-state journal $pending_file; it will be retried (idempotent service post-apply) on the next --uninstall."
    return 0
}

# Install-side gate for a pending uninstall journal (Stage A, round 4
# finding 1). An interrupted uninstall leaves a journal recording the
# original service state; installing over it would let a later uninstall
# resume from that stale state after new baseline writes. Fail closed:
# refuse a valid OR malformed journal before any install mutation. The
# only mutation here is the operator's explicit discard (rm); the helper
# never writes the journal itself. Dry-run previews read only existence
# and always return 0.
graphics_check_uninstall_journal() {
    local pending_file
    pending_file="$(graphics_pending_service_state_file)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if graphics_pending_service_state_exists; then
            log_dryrun "Would refuse install until the pending uninstall recorded in $pending_file is completed (or explicitly discarded with CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1); this preview mutates nothing."
        fi
        return 0
    fi
    if [ "${CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL:-0}" = "1" ]; then
        log_warn "Explicitly discarding the pending uninstall journal at $pending_file (CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1); the original state recorded there will NOT be restored by a later uninstall -- verify with 'systemctl is-enabled/is-active chell-cdclk-fix.service' if the original unit state matters."
        graphics_pending_service_state_clear
        if graphics_pending_service_state_exists; then
            log_error "Failed to discard the pending uninstall journal at $pending_file; refusing to install."
            return 1
        fi
        return 0
    fi
    local read_rc=0
    graphics_pending_service_state_read > /dev/null || read_rc=$?
    case "$read_rc" in
        0)
            log_error "pending uninstall journal exists at $pending_file; refusing to install; finish the pending uninstall (re-run --uninstall) or explicitly discard this journal with CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 before installing."
            return 1
            ;;
        1)
            # No journal: nothing pending, proceed.
            return 0
            ;;
        *)
            log_error "pending uninstall journal at $pending_file is unreadable/malformed (read rc=$read_rc); refusing to install; fix or remove it after verifying service state, or explicitly discard it with CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1."
            return 1
            ;;
    esac
}

# GRUB/boot regeneration shared by the install and uninstall paths (#41).
# Policy: a regeneration tool that exists but fails is an ERROR (rc 1) --
# the config file was already edited/restored, so claiming success would
# hide a stale boot configuration. No tool at all is unsupported on this
# system: WARN (rc 0) with instructions to regenerate manually. Callers
# must not invoke this under DRY_RUN (the boot-config wrapper also
# re-checks DRY_RUN defensively).
graphics_regenerate_grub() {
    local attempted=0
    if command -v update-grub > /dev/null 2>&1; then
        attempted=1
        if sudo update-grub; then
            return 0
        fi
        log_error "GRUB regeneration failed: 'update-grub' exited nonzero."
    fi
    if command -v grub-mkconfig > /dev/null 2>&1; then
        attempted=1
        if sudo grub-mkconfig -o /boot/grub/grub.cfg; then
            return 0
        fi
        log_error "GRUB regeneration failed: 'grub-mkconfig -o /boot/grub/grub.cfg' exited nonzero."
    fi
    if [ "$attempted" = "1" ]; then
        log_error "Bootloader configuration was edited/restored but NOT regenerated. Fix the GRUB error and regenerate manually (e.g. 'sudo update-grub'); pending regeneration is recorded and will be retried on the next default graphics install/uninstall run."
        return 1
    fi
    log_warn "GRUB regeneration unsupported: neither update-grub nor grub-mkconfig found; regenerate the bootloader configuration manually if this system uses GRUB."
    return 0
}

# Return 0 only when the modprobe target belongs to graphics.
graphics_modprobe_tracked() {
    local target="$MODPROBE_CONF"
    [ -n "$target" ] || return 2
    local rc=0
    manifest_has_target "$target" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    # Older standalone test stubs do not export the shared helper.
    if [ "$(type -t manifest_python)" != function ] || [ -z "${_MANIFEST_PY_HELPERS:-}" ]; then
        return 0
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
data = load_or_exit(sys.argv[1])
key = _target_key_safe(sys.argv[2])
if key is None:
    sys.exit(2)
for rec in data.get("records", []):
    if isinstance(rec, dict) and isinstance(rec.get("target"), str) and _target_key_safe(rec["target"]) == key:
        owners = rec.get("components", [])
        if not isinstance(owners, list) or any(not isinstance(owner, str) for owner in owners):
            sys.exit(2)
        sys.exit(0 if rec.get("component") == "graphics" or "graphics" in owners else 1)
sys.exit(1)
' "$MANIFEST_FILE" "$target"
}

graphics_regenerate_initramfs() {
    if command -v update-initramfs > /dev/null 2>&1; then
        if sudo update-initramfs -u; then
            return 0
        fi
        log_error "Initramfs regeneration failed: 'update-initramfs -u' exited nonzero. The edited/restored configuration was NOT baked into the initramfs; fix the error and re-run 'sudo update-initramfs -u'; pending regeneration is recorded and will be retried on the next default graphics install/uninstall run."
        return 1
    fi
    log_warn "Initramfs regeneration unsupported: update-initramfs not found; regenerate the initramfs manually if this system uses one."
    return 0
}

graphics_regenerate_boot_config() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u)"
        return 0
    fi
    local rc=0
    graphics_regenerate_grub || rc=1
    graphics_regenerate_initramfs || rc=1
    return "$rc"
}

get_cdclk_khz() {
    local f val
    # CROS_CDCLK_INFO_FILE is a test seam (mirroring CROS_DMI_DIR): when
    # set, only that file is read, letting tests force low/optimal CDCLK
    # fixtures without i915 debugfs. Unset in production.
    local -a cdclk_candidates
    if [ -n "${CROS_CDCLK_INFO_FILE:-}" ]; then
        cdclk_candidates=("$CROS_CDCLK_INFO_FILE")
    else
        cdclk_candidates=(
            /sys/kernel/debug/dri/0/i915_cdclk_info
            /sys/kernel/debug/dri/1/i915_cdclk_info
            /sys/kernel/debug/dri/*/i915_cdclk_info
        )
    fi
    for f in "${cdclk_candidates[@]}"; do
        [ -e "$f" ] || continue
        # Try direct cat first (works when running as root via sudo/service), fallback to sudo cat
        val="$(cat "$f" 2> /dev/null | awk '/Current CD clock frequency/ {print $5}')"
        if [ -z "$val" ] || [ "$val" = "0" ]; then
            val="$(sudo -n cat "$f" 2> /dev/null | awk '/Current CD clock frequency/ {print $5}')"
        fi
        if [ -n "$val" ] && [ "$val" -gt 0 ] 2> /dev/null; then
            echo "$val"
            return 0
        fi
    done
    echo "0"
}

cycle_dpms() {
    log_info "Attempting DPMS display cycle to trigger CDCLK elevation..."
    local gdm_bus=""
    local gdm_uid=""
    local gdm_pid=""
    # Robust GDM UID detection: try id(1) for known gdm accounts, then pgrep fallback
    gdm_uid="$(id -u gdm 2> /dev/null || id -u gdm-greeter 2> /dev/null || id -u gdm-greeter-2 2> /dev/null || echo "")"
    if [ -z "$gdm_uid" ]; then
        gdm_pid="$(pgrep -f 'gnome-shell --mode=gdm' 2> /dev/null | head -1 || true)"
        if [ -n "$gdm_pid" ]; then
            gdm_uid="$(ps -o uid= -p "$gdm_pid" 2> /dev/null | tr -d ' ' || echo "")"
        fi
    else
        gdm_pid="$(pgrep -u "$gdm_uid" gnome-shell 2> /dev/null | head -1 || true)"
    fi
    if [ -n "$gdm_uid" ]; then
        gdm_bus="unix:path=/run/user/${gdm_uid}/bus"

        if [ -e "/run/user/${gdm_uid}/bus" ]; then
            sudo -u "#${gdm_uid}" DBUS_SESSION_BUS_ADDRESS="$gdm_bus" \
                gdbus call --session --dest org.gnome.Mutter.DisplayConfig \
                --object-path /org/gnome/Mutter/DisplayConfig \
                --method org.freedesktop.DBus.Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode '<3>' > /dev/null 2>&1 || true
            sleep 1
            sudo -u "#${gdm_uid}" DBUS_SESSION_BUS_ADDRESS="$gdm_bus" \
                gdbus call --session --dest org.gnome.Mutter.DisplayConfig \
                --object-path /org/gnome/Mutter/DisplayConfig \
                --method org.freedesktop.DBus.Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode '<0>' > /dev/null 2>&1 || true
        fi
    fi

    # Fallback to VT toggle if DBus method wasn't available or CDCLK didn't change
    local cur_clk cur_vt
    cur_clk="$(get_cdclk_khz)"
    if [ -n "$cur_clk" ] && [ "$cur_clk" -lt 400000 ] 2> /dev/null; then
        log_info "DBus toggle not sufficient; using VT toggle fallback..."
        cur_vt="$(fgconsole 2> /dev/null || echo 1)"
        sudo chvt 2 2> /dev/null || true
        sleep 1
        sudo chvt "$cur_vt" 2> /dev/null || sudo chvt 1 2> /dev/null || true
    fi

    cur_clk="$(get_cdclk_khz)"
    if [ -n "$cur_clk" ] && [ "$cur_clk" -ge 400000 ] 2> /dev/null; then
        log_success "CDCLK successfully raised to ${cur_clk} kHz (>= 400 MHz threshold)."
    else
        log_warn "CDCLK is currently ${cur_clk} kHz."
    fi
}

install_autofix_service() {
    # Mutation gate (#42) for --install-service (and the default install
    # path, which also calls this): exact Chell only, unless
    # --allow-unverified or DRY_RUN. Missing helper fails closed.
    graphics_require_mutation_allowed || return 1
    log_section "Installing Chell CDCLK Auto-Fix Service"
    local service_file="$CDCLK_SERVICE_FILE"
    local installed_script="$CDCLK_SCRIPT_FILE"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Stage A (round 4 finding 1): preview the pending-uninstall
        # gate without reading, parsing or clearing anything.
        graphics_check_uninstall_journal
        log_dryrun "Would backup file: $installed_script (if exists)"
        log_dryrun "Would record in manifest: [graphics] $installed_script"
        log_dryrun "Would install portable copy $SCRIPT_DIR/fix-graphics.sh -> $installed_script"
        log_dryrun "Would backup file: $service_file (if exists)"
        log_dryrun "Would record in manifest: [graphics] $service_file"
        log_dryrun "Would record chell-cdclk-fix.service state in the manifest before overwriting $service_file"
        log_dryrun "Would install $service_file and enable chell-cdclk-fix.service"
        return 0
    fi

    # Mutating install requires the checkout backup/manifest helpers;
    # the installed worker copy alone must fail closed before any copy,
    # unit write, or enable is attempted (#39).
    graphics_require_backup_libs "install the CDCLK auto-fix service" || return 1

    # Stage A (round 4 finding 1): refuse to install over a pending
    # uninstall journal. Read-only except the operator's explicit
    # discard; fail closed before any backup/install mutation.
    graphics_check_uninstall_journal || return 1

    # Preflight (#54): probe manifest readability BEFORE the first
    # backup/install mutation. rc > 1 (corrupt/unreadable, ownership
    # unknown) aborts here, before `sudo install` can install a worker
    # the manifest can no longer describe. stderr deliberately NOT
    # redirected (see graphics_ensure_manifest_entry). rc=2 is live
    # under the merged #54 lib, so this is a real abort there.
    local probe_rc=0
    manifest_has_target "$service_file" || probe_rc=$?
    if [ "$probe_rc" -gt 1 ]; then
        log_error "manifest corrupt/unreadable (manifest_has_target rc=$probe_rc for $service_file); aborting before install."
        return 1
    fi

    # Parse/shape preflight (Stage R4): validate the manifest with
    # the capture helper BEFORE the first backup. Under the merged
    # #54 lib a corrupt/unreadable manifest returns rc > 1 from
    # manifest_has_target (above), and the uninstall/install gates
    # abort before any mutation. This preflight is belt-and-braces
    # there, and adds shape validation the probe cannot do
    # (non-list services/records abort with capture rc 4).
    # (Pre-#40 libs folded corrupt JSON to rc 1 and could RESET a
    # NOT-JSON manifest to empty while the install proceeded;
    # out of scope here.) Captured values
    # are discarded: the baseline block below re-captures after
    # these preflights and the non-regular refusals, but BEFORE
    # this run's worker/unit backups, so a unit_record=1 there
    # means a pre-existing record, not one this run just added.
    local preflight_manifest_file=""
    preflight_manifest_file="$(graphics_manifest_file)"
    local preflight_cap_rc=0
    graphics_capture_manifest_service_state "$preflight_manifest_file" "$service_file" > /dev/null || preflight_cap_rc=$?
    if [ "$preflight_cap_rc" -ne 0 ]; then
        log_error "install manifest corrupt/unreadable ($preflight_manifest_file, capture rc=$preflight_cap_rc); aborting before install."
        return 1
    fi

    # Refuse non-regular destinations UPFRONT, after the manifest
    # preflights but before ANY worker backup/install mutation. Both
    # paths are checked here so a fifo/device unit fails before the
    # worker is touched; symlinks (including dangling) are allowed.
    graphics_refuse_nonregular "$installed_script" "worker script" || return 1
    graphics_refuse_nonregular "$service_file" "unit file" || return 1

    # Record the durable FIRST-INSTALL baseline BEFORE this run
    # backs up or overwrites the worker or the unit (Stage R2,
    # finding 2, reordered for the merged #54 strict contract):
    # the state must be captured from the pre-existing unit before
    # we overwrite it, so rollback can restore the original
    # enable/active state on uninstall. Capturing BEFORE this
    # run's unit backup also means a unit_record=1 below is a
    # PRE-EXISTING record, never one this run just added.
    # Under the older lib the manifest_add_service `systemctl cat`
    # gate recorded no service record on a fresh install (no
    # pre-existing unit); a later reinstall then snapshotted the
    # installer-created enablement/active state as
    # the "original" state, and uninstall precedence (service record
    # over the fresh-install unit record) re-applied that installer
    # state forever. The merged #54 lib has no cat gate: it records
    # absent as was_enabled=false/was_active=false. Baseline-first
    # rationale: the FIRST record wins forever and a
    # refresh/reinstall never overwrites the original baseline
    # (both the legacy reinsert and the lib call below are
    # append-if-absent / first-wins no-ops when a record exists).
    # Failures here propagate (#39 honesty): abort before writing
    # the worker, the unit, or enabling anything. Determination:
    #   * service record already present: the baseline is already
    #     durable, so skip the legacy reinsert entirely (live
    #     queries must not abort or overwrite a recorded baseline);
    #   * legacy-proven ONLY (no service record, a PRE-EXISTING
    #     fresh-install unit record was_existing=0 captured above
    #     before this run's unit backup, and no vendor unit):
    #     explicit baseline disabled/inactive via the reinsert,
    #     even if the live installer unit would probe enabled;
    #   * ALL other cases: no direct systemctl probes here. The
    #     strict capture is delegated entirely to the merged lib's
    #     manifest_add_service (systemctl_query_state rc+token
    #     contract): a confirmed absent pair records false/false,
    #     while unknown/malformed/duplicate state fails closed
    #     with no new baseline written by this call (any
    #     pre-existing record is untouched). A bare nonzero rc is
    #     UNKNOWN, never disabled/inactive, and rc0 static/indirect
    #     are NOT enabled under that contract.
    local baseline_manifest_file=""
    baseline_manifest_file="$(graphics_manifest_file)"
    local cap_svc_record=0
    local cap_unit_record=0
    local cap_unit_was_existing=0
    local cap_output=""
    local cap_rc=0
    cap_output="$(graphics_capture_manifest_service_state "$baseline_manifest_file" "$service_file")" || cap_rc=$?
    if [ "$cap_rc" -ne 0 ]; then
        log_error "Failed to capture existing chell-cdclk-fix.service manifest state (capture rc=$cap_rc for $baseline_manifest_file); aborting before writing worker/unit."
        return 1
    fi
    local cap_bad=0
    local cap_seen_svc=0
    local cap_seen_svc_enabled=0
    local cap_seen_svc_active=0
    local cap_seen_unit=0
    local cap_seen_unit_existing=0
    local cap_key=""
    local cap_value=""
    while IFS='=' read -r cap_key cap_value || [ -n "$cap_key" ]; do
        case "$cap_value" in
            0 | 1) ;;
            *) cap_bad=1 ;;
        esac
        case "$cap_key" in
            svc_record)
                cap_seen_svc=1
                cap_svc_record="$cap_value"
                ;;
            svc_was_enabled)
                cap_seen_svc_enabled=1
                ;;
            svc_was_active)
                cap_seen_svc_active=1
                ;;
            unit_record)
                cap_seen_unit=1
                cap_unit_record="$cap_value"
                ;;
            unit_was_existing)
                cap_seen_unit_existing=1
                cap_unit_was_existing="$cap_value"
                ;;
            *) cap_bad=1 ;;
        esac
    done <<< "$cap_output"
    # Mirror the uninstall precapture seen-checks: the capture
    # python always prints the value lines when the corresponding
    # record line is 1; a missing value line means unknown/
    # truncated capture output, so fold it into cap_bad and abort
    # below (defence in depth).
    if [ "$cap_svc_record" = "1" ] && [ "$cap_seen_svc_enabled" -ne 1 ]; then
        cap_bad=1
    fi
    if [ "$cap_svc_record" = "1" ] && [ "$cap_seen_svc_active" -ne 1 ]; then
        cap_bad=1
    fi
    if [ "$cap_unit_record" = "1" ] && [ "$cap_seen_unit_existing" -ne 1 ]; then
        cap_bad=1
    fi
    if [ "$cap_bad" -ne 0 ] || [ "$cap_seen_svc" -ne 1 ] || [ "$cap_seen_unit" -ne 1 ]; then
        log_error "unexpected output while capturing existing chell-cdclk-fix.service manifest state from $baseline_manifest_file; aborting before writing worker/unit."
        return 1
    fi
    if [ "$cap_svc_record" = "1" ]; then
        log_info "chell-cdclk-fix.service baseline already recorded; not re-snapshotting on refresh"
    elif [ "$cap_svc_record" = "0" ] && [ "$cap_unit_record" = "1" ] && [ "$cap_unit_was_existing" = "0" ] && ! graphics_vendor_unit_present; then
        graphics_require_unique_unit || return 1
        # Legacy-proven only: a pre-existing fresh-install unit
        # record (was_existing=0, captured before this run's unit
        # backup) with no service record and no vendor unit proves
        # the installer created the unit, so the explicit
        # false/false baseline is retained. A reinsert failure
        # aborts here, before any worker/unit write.
        if ! graphics_reinsert_service_record 0 0; then
            log_error "Failed to record original chell-cdclk-fix.service baseline (was_enabled=0 was_active=0) in the manifest; aborting before writing worker/unit."
            return 1
        fi
    fi
    # Strict lib capture for every remaining case (and the
    # first-wins no-op when a record is already present, including
    # the svc-present and legacy-reinsert paths above): a
    # confirmed absent pair records false/false; unknown,
    # malformed or duplicate state returns 1 with no new
    # baseline written by this call, aborting before worker
    # backup, unit backup, unit write or enable. Any
    # pre-existing or legacy-proven record already in the
    # manifest is untouched by this call.
    if ! manifest_add_service "chell-cdclk-fix.service" "graphics"; then
        log_error "Failed to record chell-cdclk-fix.service state in the manifest; aborting before writing worker/unit; no new baseline written by this call (any pre-existing or legacy-proven record is untouched)."
        return 1
    fi
    if ! manifest_service_record_state "chell-cdclk-fix.service" "graphics"; then
        log_error "Cannot verify the saved chell-cdclk-fix.service baseline; refusing to deploy or enable without a valid service record."
        return 1
    fi
    # Install a portable copy so the service does not depend on the git checkout path.
    # The copy is self-contained for its --cycle-dpms* runtime (fallback
    # loggers above); it must not be run as an installer (guard above).
    local existed_script=0
    if [ -e "$installed_script" ] || [ -L "$installed_script" ]; then
        existed_script=1
    fi
    if ! graphics_backup_checked "$installed_script" "graphics"; then
        log_error "Failed to back up/record $installed_script in the manifest; aborting before install."
        return 1
    fi
    if ! graphics_atomic_install_file "${SCRIPT_DIR}/fix-graphics.sh" "$installed_script" 755; then
        log_error "Failed to install $installed_script; aborting."
        return 1
    fi
    # Ensure manifest records it (backup_file_manifest_aware may have already added, but ensure idempotent)
    graphics_ensure_manifest_entry "$installed_script" "$existed_script" || return 1

    local existed_service=0
    if [ -e "$service_file" ] || [ -L "$service_file" ]; then
        existed_service=1
    fi
    if ! graphics_backup_checked "$service_file" "graphics"; then
        log_error "Failed to back up/record $service_file in the manifest; aborting before writing the unit."
        return 1
    fi
    # NOTE (#51): do not order After=graphical.target -- this unit is
    # WantedBy=graphical.target, and targets implicitly order after
    # their Wants units, so After=<own target> is a reciprocal ordering
    # cycle. Depend only on the actual display-manager prerequisites.
    local write_rc=0
    graphics_atomic_write_file "$service_file" 644 << SERVICE_EOF || write_rc=$?
[Unit]
Description=HP Chromebook 13 G1 CDCLK Fastboot Fix
After=gdm.service display-manager.service
Wants=gdm.service display-manager.service
ConditionPathExists=/sys/kernel/debug

[Service]
Type=oneshot
ExecStartPre=/usr/bin/sleep 3
ExecStart=$installed_script --cycle-dpms-if-needed
RemainAfterExit=yes

[Install]
WantedBy=graphical.target
SERVICE_EOF
    if [ "$write_rc" -ne 0 ]; then
        log_error "Failed to write $service_file; aborting."
        return 1
    fi

    graphics_ensure_manifest_entry "$service_file" "$existed_service" || return 1
    # daemon-reload/enable failures below are propagated (#39
    # honesty): the success log is printed only after every step
    # (including the pre-write service-state snapshot above) succeeded.
    if ! sudo systemctl daemon-reload; then
        log_error "systemctl daemon-reload failed; chell-cdclk-fix.service was installed to $installed_script/$service_file but NOT enabled. Fix the error and re-run the installer."
        return 1
    fi
    if ! sudo systemctl enable chell-cdclk-fix.service; then
        log_error "systemctl enable chell-cdclk-fix.service failed; worker installed to $installed_script and unit written to $service_file, but the service is NOT enabled. Fix the error and re-run the installer."
        return 1
    fi
    # Fully successful install (daemon-reload + enable succeeded):
    # clear any uninstall-provenance tombstone warn-only. A fresh
    # managed install re-establishes provenance, so the tombstone is
    # no longer needed to protect possibly-restored originals. The
    # dry-run early return above never reaches this (no clear).
    graphics_uninstall_provenance_clear
    log_success "Enabled chell-cdclk-fix.service to automate CDCLK elevation on boot (installed to $installed_script)."
    return 0
}

write_pending_uninstall_marker() {
    # $1=pending marker path $2=content — write a unique same-directory
    # temp, set mode 0644, then atomically rename over the marker. On any
    # failure the temp is removed and the previous marker is left intact.
    local marker="$1" content="$2"
    local marker_dir tmp="" rc=0
    if [ -z "${MANIFEST_DIR:-}" ]; then
        return 1
    fi
    marker_dir="${marker%/*}"
    [ -n "$marker_dir" ] || marker_dir="."
    sudo mkdir -p "$MANIFEST_DIR" 2> /dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
        tmp="$(sudo mktemp -- "$marker_dir/.graphics-uninstall-pending.XXXXXX" 2> /dev/null)" || rc=$?
    fi
    if [ "$rc" -eq 0 ] && [ -z "$tmp" ]; then
        rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        sudo tee -- "$tmp" <<< "$content" > /dev/null 2> /dev/null || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        sudo chmod 0644 -- "$tmp" 2> /dev/null || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        sudo mv -fT -- "$tmp" "$marker" > /dev/null 2> /dev/null || rc=$?
    fi
    if [ "$rc" -ne 0 ] && [ -n "$tmp" ]; then
        sudo rm -f -- "$tmp" 2> /dev/null || true
    fi
    return "$rc"
}

graphics_require_unique_unit() {
    local unit=chell-cdclk-fix.service
    # A local unit may shadow a pre-existing service of the same name.
    # Without a baseline we cannot undo a stop/disable by name.
    local -a unit_dirs=(
        /etc/systemd/system.control /run/systemd/system.control
        /run/systemd/transient /run/systemd/generator.early
        /etc/systemd/system.attached /run/systemd/system /run/systemd/system.attached
        /run/systemd/generator /usr/local/lib/systemd/system
        /usr/lib/systemd/system /lib/systemd/system /run/systemd/generator.late
    )
    if [ -n "${CROS_GRAPHICS_VENDOR_UNIT_DIRS:-}" ]; then
        read -r -a unit_dirs <<< "$CROS_GRAPHICS_VENDOR_UNIT_DIRS"
    fi
    local paths fragment directory
    local -a manager_dirs
    if ! paths="$(timeout 10 systemctl show --property=UnitPath --value)" \
        || [[ "$paths" != /* || "$paths" == *$'\n'* || "$paths" == *\\* ]] \
        || ! fragment="$(timeout 10 systemctl show --property=FragmentPath --all "$unit")" \
        || [[ "$fragment" != "FragmentPath=$CDCLK_SERVICE_FILE" && "$fragment" != "FragmentPath=" ]]; then
        log_error "Cannot verify UnitPath or FragmentPath for $unit. Leaving service state and files intact."
        return 1
    fi
    read -r -a manager_dirs <<< "$paths"
    for directory in "${manager_dirs[@]}"; do
        if [[ "$directory" != /* ]]; then
            log_error "Cannot interpret systemd UnitPath. Leaving $unit intact."
            return 1
        fi
        [ "$directory" = "${CDCLK_SERVICE_FILE%/*}" ] || unit_dirs+=("$directory")
    done
    if ! sudo python3 - "$unit" "${unit_dirs[@]}" << 'PY'; then
import os, sys
for directory in sys.argv[2:]:
    path = os.path.join(directory, sys.argv[1])
    try:
        os.lstat(path)
    except FileNotFoundError:
        continue
    except OSError as error:
        print(f"Cannot inspect alternate unit {path}: {error}", file=sys.stderr)
        sys.exit(1)
    print(f"Found alternate unit {path}", file=sys.stderr)
    sys.exit(1)
PY
        log_error "Cannot rule out an alternate definition of $unit without a service baseline. Leaving service state, files and records intact. Verify the original unit and restore its baseline before retrying."
        return 1
    fi
}

uninstall_graphics() {
    log_section "Uninstalling Graphics Fix (graphics)"
    local installed_script="$CDCLK_SCRIPT_FILE"
    local service_file="$CDCLK_SERVICE_FILE"
    local grub_file="$GRUB_FILE"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        local dryrun_ownership_line="Would stop/disable/re-apply chell-cdclk-fix.service only if positive graphics service ownership is proven (service record, fresh-install unit record, or an eligible CROS_GRAPHICS_REMOVE_UNTRACKED=1 legacy cleanup with no unit record on a positively identified legacy-only first uninstall); otherwise the service is left completely untouched (including pending-regeneration retries)"
        # Existing recovery state disqualifies an initial legacy cleanup.
        # Keep probes read-only and never claim eligibility on uncertainty.
        local dryrun_preserve_suffix="(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)"
        if graphics_uninstall_provenance_exists || graphics_pending_service_state_exists \
            || graphics_pending_regen_exists || graphics_pending_regen_exists initramfs-regen \
            || ! graphics_path_absent "${MANIFEST_DIR:-}/graphics-uninstall-pending"; then
            dryrun_preserve_suffix="(legacy cleanup not eligible here: previously managed paths may be present; a real run would preserve and advise manual verification)"
        fi
        # The four path probes below do not cover unrelated graphics
        # records or a service-only manifest. Both rule out legacy cleanup;
        # unknown or malformed manifest state must not suggest it either.
        local dry_records_rc=0 dry_capture_rc=0 dry_capture=""
        graphics_retained_graphics_records > /dev/null || dry_records_rc=$?
        dry_capture="$(graphics_capture_manifest_service_state "$(graphics_manifest_file)" "$service_file")" || dry_capture_rc=$?
        if [ "$dry_records_rc" -ne 0 ] || [ "$dry_capture_rc" -ne 0 ] || printf '%s\n' "$dry_capture" | grep -qx 'svc_record=1'; then
            dryrun_preserve_suffix="(legacy cleanup not eligible here: previously managed paths may be present; a real run would preserve and advise manual verification)"
        fi
        # The preview reads the manifest above to determine eligibility.
        # Only check whether the separate recovery journal exists so a
        # malformed journal cannot abort the preview. Leave both untouched.
        if graphics_pending_service_state_exists; then
            dryrun_ownership_line="$dryrun_ownership_line; would also complete a pending interrupted uninstall recorded in $(graphics_pending_service_state_file)"
        fi
        log_dryrun "$dryrun_ownership_line"
        # Preview-only rc semantics (see the ownership pre-checks in the
        # real path below): rc 0 = tracked, 1 = untracked, > 1 =
        # manifest corrupt/unreadable so tracked status is UNKNOWN.
        # A dry run mutates nothing (never writes or clears the pending
        # regeneration marker), so rc > 1 warns and the preview
        # continues at rc 0, but it must NOT claim untracked-removal
        # or regeneration for paths whose ownership is unknown. The
        # real uninstall path aborts on rc > 1 instead. Untracked
        # worker/unit files are preserved by default in every preview
        # branch (never-rm-on-miss, #60 P1).
        if [ "$(type -t manifest_has_target 2> /dev/null)" = "function" ]; then
            local worker_rc=0
            local unit_rc=0
            local grub_rc=0
            local modprobe_rc=0
            manifest_has_target "$installed_script" || worker_rc=$?
            manifest_has_target "$service_file" || unit_rc=$?
            manifest_has_target "$grub_file" || grub_rc=$?
            graphics_modprobe_tracked || modprobe_rc=$?
            if [ "$worker_rc" != 1 ] || [ "$unit_rc" != 1 ] || [ "$grub_rc" != 1 ] || [ "$modprobe_rc" != 1 ]; then
                dryrun_preserve_suffix="(legacy cleanup not eligible here: previously managed paths may be present; a real run would preserve and advise manual verification)"
            fi
            if [ "$modprobe_rc" -eq 0 ]; then
                dryrun_preserve_suffix="(legacy cleanup not eligible: managed modprobe ownership requires preservation)"
            fi
            if [ "$worker_rc" -gt 1 ] || [ "$unit_rc" -gt 1 ] || [ "$grub_rc" -gt 1 ] || [ "$modprobe_rc" -gt 1 ]; then
                log_warn "manifest tracked status unknown (manifest corrupt/unreadable; manifest_has_target rc worker=$worker_rc unit=$unit_rc grub=$grub_rc); a real uninstall would abort before rollback/removal/regeneration"
                log_dryrun "Would preserve untracked $installed_script and $service_file $dryrun_preserve_suffix -- ownership unknown here, so no removal is claimed in this preview"
                log_dryrun "Would regenerate GRUB/boot configuration only if $grub_file is proven tracked -- ownership unknown here, so no regeneration is claimed in this preview"
            elif [ "$grub_rc" -eq 0 ]; then
                log_dryrun "Would regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u) after restoring $grub_file"
                log_dryrun "Would preserve untracked $installed_script and $service_file $dryrun_preserve_suffix"
            elif [ "$modprobe_rc" -eq 0 ]; then
                log_dryrun "Would regenerate initramfs for managed modprobe settings"
                log_dryrun "Would preserve untracked $installed_script and $service_file $dryrun_preserve_suffix"
            else
                graphics_pending_regen_exists || log_dryrun "Would regenerate GRUB/boot configuration only if $grub_file is manifest-tracked for graphics or pending regeneration is recorded (not tracked)"
                log_dryrun "Would preserve untracked $installed_script and $service_file $dryrun_preserve_suffix"
            fi
        else
            log_dryrun "Would regenerate GRUB/boot configuration only if $grub_file is manifest-tracked for graphics or pending regeneration is recorded (manifest helpers unavailable in this copy)"
            log_dryrun "Would preserve untracked $installed_script and $service_file $dryrun_preserve_suffix"
        fi
        if graphics_pending_regen_exists initramfs-regen; then
            log_dryrun "Would regenerate initramfs for pending regeneration from an earlier failed run"
        fi
        if graphics_pending_regen_exists; then
            log_dryrun "Would regenerate GRUB/boot configuration for pending regeneration from an earlier failed run"
        fi
        return 0
    fi

    # Uninstall requires the checkout backup/manifest helpers. Without
    # them there is no proven ownership record, so abort loudly rather
    # than rm-ing files that rollback may have just restored (#41).
    graphics_require_backup_libs "uninstall the graphics fix" || return 1

    # Resume an interrupted uninstall from the service-state journal
    # BEFORE the tracked gate, marker write, capture and any mutation.
    # A malformed journal is authoritative about nothing: abort here,
    # before any marker write or rollback, and tell the operator how to
    # clear it after verifying the live service manually. When valid it
    # makes the service owned regardless of what the manifest capture
    # says (rollback may already have consumed those records); the
    # capture vars below are intentionally left untouched because the
    # tracked flags / rm decisions still use them.
    local journal_file=""
    journal_file="$(graphics_pending_service_state_file)"
    local journal_loaded=0
    local journal_source=""
    local journal_sanitize_delete=0
    local journal_desired_enabled=0
    local journal_desired_active=0
    local journal_output=""
    local journal_rc=0
    journal_output="$(graphics_pending_service_state_read)" || journal_rc=$?
    if [ "$journal_rc" -eq 2 ]; then
        log_error "pending service-state journal $journal_file is malformed (schema/version/type check failed); refusing to guess chell-cdclk-fix.service state after an interrupted uninstall. Aborting before any rollback/removal/regeneration. Fix or remove $journal_file manually after verifying the service with 'systemctl is-enabled/is-active chell-cdclk-fix.service', then re-run --uninstall."
        return 1
    fi
    if [ "$journal_rc" -ne 0 ] && [ "$journal_rc" -ne 1 ]; then
        log_error "failed to read pending service-state journal $journal_file (rc=$journal_rc); aborting before rollback/removal/regeneration. Fix or remove it manually after verifying the service state, then re-run --uninstall."
        return 1
    fi
    if [ "$journal_rc" -eq 0 ]; then
        local journal_bad=0
        local journal_seen_enabled=0
        local journal_seen_active=0
        local journal_seen_source=0
        local journal_seen_sanitize=0
        local journal_key=""
        local journal_value=""
        while IFS='=' read -r journal_key journal_value || [ -n "$journal_key" ]; do
            case "$journal_key" in
                desired_enabled)
                    journal_seen_enabled=1
                    case "$journal_value" in
                        0 | 1) journal_desired_enabled="$journal_value" ;;
                        *) journal_bad=1 ;;
                    esac
                    ;;
                desired_active)
                    journal_seen_active=1
                    case "$journal_value" in
                        0 | 1) journal_desired_active="$journal_value" ;;
                        *) journal_bad=1 ;;
                    esac
                    ;;
                source)
                    journal_seen_source=1
                    case "$journal_value" in
                        manifest-service-record | fresh-install-default | explicit-legacy-cleanup) journal_source="$journal_value" ;;
                        *) journal_bad=1 ;;
                    esac
                    ;;
                sanitize_delete)
                    journal_seen_sanitize=1
                    case "$journal_value" in
                        0 | 1) journal_sanitize_delete="$journal_value" ;;
                        *) journal_bad=1 ;;
                    esac
                    ;;
                *) journal_bad=1 ;;
            esac
        done <<< "$journal_output"
        if [ "$journal_bad" -ne 0 ] || [ "$journal_seen_enabled" -ne 1 ] || [ "$journal_seen_active" -ne 1 ] || [ "$journal_seen_source" -ne 1 ] || [ "$journal_seen_sanitize" -ne 1 ]; then
            log_error "unexpected output while reading pending service-state journal $journal_file; refusing to guess service state after an interrupted uninstall. Aborting before any rollback/removal/regeneration. Fix or remove $journal_file manually after verifying the service state, then re-run --uninstall."
            return 1
        fi
        journal_loaded=1
        log_info "Resuming interrupted uninstall from pending service-state journal $journal_file (original source: $journal_source, desired_enabled=$journal_desired_enabled desired_active=$journal_desired_active sanitize_delete=$journal_sanitize_delete); the journal is authoritative over any fresh manifest capture for this service."
    fi

    # Provenance snapshots (#60 round-7 P2) BEFORE the tracked gate,
    # marker write and any rollback consumption: whether a previous
    # managed uninstall already left a tombstone, and whether a
    # pending regeneration already existed at entry. journal_loaded
    # (captured above) is the third entry snapshot.
    local provenance_file=""
    provenance_file="$(graphics_uninstall_provenance_file)"
    local provenance_preexists=0
    if graphics_uninstall_provenance_exists; then
        provenance_preexists=1
    fi
    local pending_regen_preexists=0
    if graphics_pending_regen_exists || graphics_pending_regen_exists initramfs-regen; then
        pending_regen_preexists=1
    fi

    # Positive service ownership + desired end-state variables are
    # shared with the journal branch below; svc_owned is set to 1 by a
    # valid journal before the derivation tree runs.
    local svc_owned=0
    local svc_journal_active=0
    if [ "$journal_loaded" = "1" ]; then
        svc_owned=1
        svc_journal_active=1
    fi

    # Determine manifest ownership BEFORE any disable/rollback/rm/regen
    # and before rollback consumes the records. manifest_has_target rc
    # semantics across backup.sh versions: 0 = tracked, 1 =
    # absent/untracked (the ba4d059 backup.sh also folds unreadable
    # manifests into 1), 2 = corrupt/malformed manifest record
    # (post-#40 backup.sh; this can fire for a malformed record owned
    # by ANOTHER component while rollback_component "graphics" would
    # still succeed by isolating that record). rc > 1 therefore means
    # ownership is UNKNOWN, not untracked: abort now rather than
    # treating just-restored was_existing originals as removable
    # fallback files (the #41 hazard) or skipping GRUB regen for a
    # tracked grub file. Forward+backward compatible: the old
    # backup.sh never returns 2 here, and a corrupt-JSON manifest
    # under it still fails loudly in rollback_component below.
    local worker_rc=0
    local unit_rc=0
    local grub_rc=0
    local modprobe_rc=0
    manifest_has_target "$installed_script" || worker_rc=$?
    manifest_has_target "$service_file" || unit_rc=$?
    manifest_has_target "$grub_file" || grub_rc=$?
    graphics_modprobe_tracked || modprobe_rc=$?
    if [ "$worker_rc" -gt 1 ] || [ "$unit_rc" -gt 1 ] || [ "$grub_rc" -gt 1 ] || [ "$modprobe_rc" -gt 1 ]; then
        log_error "manifest corrupt/unreadable (manifest_has_target rc worker=$worker_rc unit=$unit_rc grub=$grub_rc); cannot determine ownership, aborting uninstall before rollback/removal/regeneration. Fix the manifest and re-run --uninstall."
        return 1
    fi
    local worker_tracked=0
    local unit_tracked=0
    local grub_tracked=0
    local modprobe_tracked=0
    [ "$modprobe_rc" -eq 0 ] && modprobe_tracked=1
    if [ "$worker_rc" -eq 0 ]; then
        worker_tracked=1
    fi
    if [ "$unit_rc" -eq 0 ]; then
        unit_tracked=1
    fi
    if [ "$grub_rc" -eq 0 ]; then
        grub_tracked=1
    fi

    local pending_marker="${MANIFEST_DIR:-}/graphics-uninstall-pending"
    local preexisting_marker_entries=""
    # Same sudo-aware tri-state for the marker: a root-owned 0700 directory
    # hides it from raw [ -f ], which would overwrite earlier retry state.
    # Provably absent (0) = no prior marker; exists (1) = read via sudo,
    # read failure aborts; unknown (2) = cannot confirm existence, abort
    # before rolling back or rewriting the marker.
    if [ -n "${MANIFEST_DIR:-}" ]; then
        local marker_absent_rc=0
        graphics_path_absent "$pending_marker" || marker_absent_rc=$?
        case "$marker_absent_rc" in
            0) ;;
            1)
                if ! sudo test -f "$pending_marker" 2> /dev/null \
                    || sudo test -L "$pending_marker" 2> /dev/null; then
                    log_error "Could not read pending-uninstall marker $pending_marker (path is not a regular file or cannot be inspected); cannot read the pending-uninstall state, aborting before rollback. Fix or remove the marker path and rerun the uninstall."
                    return 1
                fi
                local marker_read_rc=0
                preexisting_marker_entries="$(sudo cat "$pending_marker" 2> /dev/null)" || marker_read_rc=$?
                if [ "$marker_read_rc" -ne 0 ]; then
                    log_error "Could not read pending-uninstall marker $pending_marker; cannot read the pending-uninstall state, aborting before rollback. Fix the marker permissions/sudo access and rerun the uninstall."
                    return 1
                fi
                ;;
            *)
                log_error "Could not determine pending-uninstall marker state at $pending_marker (manifest directory unreadable); cannot confirm the pending-uninstall state, aborting before rollback. Fix the manifest directory permissions/sudo access and rerun the uninstall."
                return 1
                ;;
        esac
    fi
    local marker_content="$preexisting_marker_entries"
    if [ "$worker_rc" -ne 1 ] && ! printf '%s\n' "$marker_content" | grep -Fxq -- "$CDCLK_SCRIPT_FILE"; then
        marker_content="${marker_content:+$marker_content
}$CDCLK_SCRIPT_FILE"
    fi
    if [ "$unit_rc" -ne 1 ] && ! printf '%s\n' "$marker_content" | grep -Fxq -- "$CDCLK_SERVICE_FILE"; then
        marker_content="${marker_content:+$marker_content
}$CDCLK_SERVICE_FILE"
    fi
    # Migrate older retry protection into the permanent provenance record.
    if [ -n "$preexisting_marker_entries" ]; then
        provenance_preexists=1
        if graphics_path_absent "$(graphics_manifest_file)"; then
            log_error "Graphics uninstall incomplete: cannot verify restoration without the manifest. Keeping $pending_marker and protected files. Recover the manifest before retrying."
            return 1
        fi
    fi

    # Detector snapshot at uninstall start (#60 round-7 P2): whether
    # any graphics file record is present BEFORE this run's rollback
    # can consume/restore siblings. rc2/other is unverifiable: abort
    # fail-closed here, before the marker write and any rollback.
    local records_at_start_present=0
    local detector_rc=0
    graphics_retained_graphics_records > /dev/null || detector_rc=$?
    if [ "$detector_rc" -eq 1 ]; then
        records_at_start_present=1
    elif [ "$detector_rc" -ne 0 ]; then
        log_error "cannot verify whether graphics records are present at uninstall start (detector rc=$detector_rc); aborting before rollback/removal/regeneration. Fix the manifest and re-run --uninstall."
        return 1
    fi

    # Pre-capture the ORIGINAL service/unit state from the manifest
    # before writing any retry markers or allowing quiesce/rollback to
    # consume or overwrite anything. Exit 3 (unparseable) and exit 4 (malformed or
    # duplicate service/unit record) abort before rollback; under the merged
    # #54 lib the tracked gate above returns rc > 1 for a corrupt/
    # unreadable manifest, and the uninstall/install gates abort
    # before any mutation, so this is additional safety.
    local svc_manifest_file=""
    svc_manifest_file="$(graphics_manifest_file)"
    local svc_record_present=0
    local svc_was_enabled=0
    local svc_was_active=0
    local svc_sanitized_fresh=0
    local unit_record_present=0
    local unit_was_existing=0
    local precapture_output=""
    local precapture_rc=0
    precapture_output="$(graphics_capture_manifest_service_state "$svc_manifest_file" "$service_file")" || precapture_rc=$?
    if [ "$precapture_rc" -eq 3 ]; then
        log_error "cannot parse manifest to capture service state; aborting before rollback. Fix the manifest at $svc_manifest_file and re-run --uninstall."
        return 1
    fi
    if [ "$precapture_rc" -eq 4 ]; then
        log_error "manifest service/unit record for chell-cdclk-fix.service is malformed or duplicate (was_enabled/was_active/was_existing must be boolean and exactly one matching graphics service record may exist); cannot capture service state; aborting before rollback. Fix the manifest at $svc_manifest_file (remove/merge duplicate graphics service records, keeping the true original) and re-run --uninstall."
        return 1
    fi
    if [ "$precapture_rc" -ne 0 ]; then
        log_error "failed to capture service state from manifest $svc_manifest_file (capture rc=$precapture_rc); aborting before rollback. Fix the manifest and re-run --uninstall."
        return 1
    fi
    local precapture_seen_svc=0
    local precapture_seen_svc_enabled=0
    local precapture_seen_svc_active=0
    local precapture_seen_unit=0
    local precapture_seen_unit_existing=0
    local precapture_bad=0
    local precapture_key=""
    local precapture_value=""
    while IFS='=' read -r precapture_key precapture_value || [ -n "$precapture_key" ]; do
        case "$precapture_value" in
            0 | 1) ;;
            *) precapture_bad=1 ;;
        esac
        case "$precapture_key" in
            svc_record)
                precapture_seen_svc=1
                svc_record_present="$precapture_value"
                ;;
            svc_was_enabled)
                precapture_seen_svc_enabled=1
                svc_was_enabled="$precapture_value"
                ;;
            svc_was_active)
                precapture_seen_svc_active=1
                svc_was_active="$precapture_value"
                ;;
            unit_record)
                precapture_seen_unit=1
                unit_record_present="$precapture_value"
                ;;
            unit_was_existing)
                precapture_seen_unit_existing=1
                unit_was_existing="$precapture_value"
                ;;
            *) precapture_bad=1 ;;
        esac
    done <<< "$precapture_output"
    # The capture python always prints the value lines when the
    # corresponding record line is 1; a missing value line means
    # unknown/truncated capture output, so fold it into
    # precapture_bad and abort below (defence in depth).
    if [ "$svc_record_present" = "1" ] && [ "$precapture_seen_svc_enabled" -ne 1 ]; then
        precapture_bad=1
    fi
    if [ "$svc_record_present" = "1" ] && [ "$precapture_seen_svc_active" -ne 1 ]; then
        precapture_bad=1
    fi
    if [ "$unit_record_present" = "1" ] && [ "$precapture_seen_unit_existing" -ne 1 ]; then
        precapture_bad=1
    fi
    if [ "$precapture_bad" -ne 0 ] || [ "$precapture_seen_svc" -ne 1 ] || [ "$precapture_seen_unit" -ne 1 ]; then
        log_error "unexpected output while capturing service state from manifest $svc_manifest_file; aborting before rollback. Fix the manifest and re-run --uninstall."
        return 1
    fi

    # Legacy-cleanup eligibility (#60 round-7 P2), opt-in-independent
    # and computed from PRE-SANITIZE captured values: cleanup may act
    # only on a positively identified legacy-only first uninstall --
    # no tombstone, journal, pending regeneration, tracked flag,
    # graphics record at start, or captured service/unit record.
    # Anything else may be a retry over restored originals.
    # Residual: state left by pre-tombstone code in consumed-all form
    # (no tombstone/journal/marker/records) is indistinguishable from
    # genuine legacy -- a one-time upgrade residual; new code always
    # writes the tombstone before any rollback consumption.
    local legacy_cleanup_eligible=0
    if [ "$provenance_preexists" = "0" ] && [ "$journal_loaded" = "0" ] && [ "$pending_regen_preexists" = "0" ] && [ "$worker_tracked" = "0" ] && [ "$unit_tracked" = "0" ] && [ "$grub_tracked" = "0" ] && [ "$modprobe_tracked" = "0" ] && [ "$records_at_start_present" = "0" ] && [ "$detector_rc" = "0" ] && [ "$svc_record_present" = "0" ] && [ "$unit_record_present" = "0" ]; then
        legacy_cleanup_eligible=1
    fi

    # Validate the tracked unit and all service records before any service
    # mutation. In particular, a foreign or malformed service entry cannot
    # be treated as a missing baseline for a created unit.
    if [ "$unit_tracked" = "1" ]; then
        local teardown_state_rc=0
        manifest_unit_teardown_state "$service_file" graphics chell-cdclk-fix.service || teardown_state_rc=$?
        if [ "$teardown_state_rc" -gt 1 ]; then
            log_error "Cannot safely determine graphics service teardown state: manifest/service state is ambiguous or corrupt; leaving files and records for retry."
            return 1
        fi
    fi

    # A unit with no original service baseline must not shadow another
    # systemd definition, including definitions on manager-specific paths.
    if { [ "$journal_loaded" = 1 ] && [ "$journal_source" != manifest-service-record ]; } \
        || { [ "$journal_loaded" = 0 ] && [ "$unit_record_present" = 1 ] && [ "$unit_was_existing" = 0 ] \
            && { [ "$svc_record_present" = 0 ] || ! graphics_vendor_unit_present; }; } \
        || { [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = 1 ] && [ "$legacy_cleanup_eligible" = 1 ]; }; then
        graphics_require_unique_unit || return 1
    fi

    # Provenance write #1 (#60 round-7 P2), before the marker write and
    # any rollback: if this invocation is, or may resume, a managed
    # uninstall, record the tombstone now so a later retry can never
    # mistake restored originals for legacy-untracked files. Callers
    # invoke the writer only when the path is not already a regular
    # file or symlink, so a planted directory/FIFO reaches its
    # non-regular refusal and aborts here, before rollback.
    if { [ "$provenance_preexists" = "1" ] || [ "$journal_loaded" = "1" ] || [ "$pending_regen_preexists" = "1" ] || [ "$worker_tracked" = "1" ] || [ "$unit_tracked" = "1" ] || [ "$grub_tracked" = "1" ] || [ "$modprobe_tracked" = "1" ] || [ "$records_at_start_present" = "1" ]; } && [ ! -f "$provenance_file" ] && [ ! -L "$provenance_file" ]; then
        graphics_uninstall_provenance_write || return 1
    fi

    # Record pending regeneration BEFORE rollback consumes the manifest
    # records (#60 P1): if the GRUB file is tracked, rollback will
    # restore it and regeneration must still run afterwards; if a
    # marker already exists from an earlier failed run, re-writing it
    # (never downgrading/removing it here) keeps the pending regen
    # alive across this run's rollback consuming the records. Fail
    # closed before disable/rollback if the marker cannot be recorded.
    if [ "$grub_tracked" = "1" ] || graphics_pending_regen_exists; then
        graphics_pending_regen_write || return 1
    fi
    if [ "$modprobe_tracked" = "1" ] || graphics_pending_regen_exists initramfs-regen; then
        graphics_pending_regen_write initramfs-regen || return 1
    fi

    local marker_write_rc=0
    write_pending_uninstall_marker "$pending_marker" "$marker_content" || marker_write_rc=$?
    if [ "$marker_write_rc" -ne 0 ]; then
        if [ -n "$marker_content" ]; then
            log_error "Could not write pending-uninstall marker $pending_marker; cannot record pending-uninstall state for tracked/unknown targets or pre-existing marker entries, aborting before rollback. The previous marker (if any) was left intact. Fix the marker path/permissions and rerun the uninstall."
            return 1
        fi
        log_warn "Could not write pending-uninstall marker $pending_marker; continuing uninstall without retry protection for restored originals (fix manifest directory permissions and rerun if the uninstall fails)."
    fi

    # Provenance write #2 (#60 round-7 P2), after precapture validation
    # and before sanitize-delete mutates the captured records: a
    # captured service/unit record proves this is a managed uninstall
    # even when no tracked flag fired. Same invocation rule as write
    # #1 (only when not already a regular file or symlink).
    if { [ "$svc_record_present" = "1" ] || [ "$unit_record_present" = "1" ]; } && [ ! -f "$provenance_file" ] && [ ! -L "$provenance_file" ]; then
        graphics_uninstall_provenance_write || return 1
    fi

    # Preserve the service record until quiesce succeeds: generic rollback
    # relies on it to keep a still-running unit and worker on failure. The
    # journal makes a deferred deletion recoverable across interruption.
    local svc_remove_after_quiesce=0
    if [ "$journal_loaded" = "0" ] && [ "$svc_record_present" = "1" ] && [ "$unit_record_present" = "1" ] && [ "$unit_was_existing" = "0" ] && ! graphics_vendor_unit_present; then
        svc_record_present=0
        svc_was_enabled=0
        svc_was_active=0
        svc_sanitized_fresh=1
        svc_remove_after_quiesce=1
    elif [ "$journal_loaded" = "1" ]; then
        if [ "$journal_sanitize_delete" = "1" ] && [ "$svc_record_present" = "1" ]; then
            svc_remove_after_quiesce=1
        else
            log_info "Skipping sanitize-delete on journal replay; no pending deletion remains."
        fi
    fi

    # Positive service ownership + desired ORIGINAL end-state onto
    # the RESTORED unit. Ownership is proven ONLY by (a) a captured
    # manifest service record (desired = its was_enabled/was_active;
    # a sanitized-away contradictory record above falls through to
    # (b), so its derivation source reads fresh-install-default),
    # (b) a fresh-install unit record (unit record present with
    # was_existing=0 and NO vendor unit present: the installer
    # created the unit, so the original end-state is
    # disabled/inactive; a vendor unit present excludes (b) even
    # with was_existing=0, so such a unit with no service record
    # falls through to the unowned path), or (c) the explicit
    # CROS_GRAPHICS_REMOVE_UNTRACKED=1 legacy cleanup with NO unit
    # record on an eligible legacy-only first uninstall (desired
    # disabled/inactive). unit_tracked (has_target)
    # and any pending-regeneration marker are NOT ownership signals:
    # a consumed-record retry (records already consumed, marker
    # pre-existing) and the cat-gate-miss case (unit record
    # was_existing=1, no service record) are NOT owned, so the
    # service is left completely untouched instead of guessing --
    # stop/disable/post-apply are all gated on svc_owned below.
    # Journal precedence: a loaded journal is authoritative BEFORE the
    # (a)/(b)/(c) manifest tree; svc_owned was already set at read time
    # and the capture vars stay untouched for tracked flags/rm.
    # NOTE on a stale residual journal: by this precedence a journal
    # left behind by a failed clear (or a kill before clear) is still
    # authoritative for --uninstall, and now also BLOCKS install: both
    # install paths refuse via graphics_check_uninstall_journal until
    # the pending uninstall is completed (re-run --uninstall) or the
    # journal is explicitly discarded with
    # CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 after verifying the live
    # service state. A stale journal no longer silently wins over a new
    # install's fresh manifest capture.
    local desired_enabled=0
    local desired_active=0
    local desired_source="unknown"
    if [ "$journal_loaded" = "1" ]; then
        desired_enabled="$journal_desired_enabled"
        desired_active="$journal_desired_active"
        desired_source="pending-journal"
        log_info "Using pending-journal chell-cdclk-fix.service state: enabled=$desired_enabled active=$desired_active (original source: $journal_source); this run does not re-snapshot the manifest capture and will re-apply the journaled state to the restored unit after rollback."
    elif [ "$svc_record_present" = "1" ]; then
        svc_owned=1
        desired_enabled="$svc_was_enabled"
        desired_active="$svc_was_active"
        desired_source="manifest-service-record"
    elif [ "$unit_record_present" = "1" ] && [ "$unit_was_existing" = "0" ] && ! graphics_vendor_unit_present; then
        svc_owned=1
        desired_enabled=0
        desired_active=0
        desired_source="fresh-install-default"
    elif [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ] && [ "$unit_record_present" = "0" ] && [ "$legacy_cleanup_eligible" = "1" ]; then
        svc_owned=1
        desired_enabled=0
        desired_active=0
        desired_source="explicit-legacy-cleanup"
    fi
    if [ "$svc_owned" = "1" ]; then
        if [ "$journal_loaded" = "0" ]; then
            log_info "Captured original chell-cdclk-fix.service state: enabled=$desired_enabled active=$desired_active (source: $desired_source); it will be re-applied to the restored unit after rollback."
        fi
    else
        log_warn "no captured original service state for chell-cdclk-fix.service in the manifest (no service record, no fresh-install unit record, and no eligible legacy-cleanup opt-in on this invocation); no positive ownership (no service record, no fresh-install unit record, no eligible legacy-cleanup opt-in on this invocation), so the service will not be stopped or disabled; leaving enablement/state as-is - verify manually with 'systemctl is-enabled/is-active chell-cdclk-fix.service' and restore manually if needed."
    fi

    # Record the derived state BEFORE quiesce/rollback/post-apply, so an
    # interruption at any later step (including rollback consuming the
    # manifest) is recoverable by the next --uninstall. Already-journaled
    # runs reuse the original journal (never rewrite it here).
    if [ "$svc_owned" = "1" ] && [ "$journal_loaded" = "0" ]; then
        graphics_pending_service_state_write "$desired_enabled" "$desired_active" "$desired_source" "$svc_sanitized_fresh" || return 1
        svc_journal_active=1
    fi

    # Checked quiesce of the OWNED installer unit before rollback;
    # the unowned case below makes NO systemctl calls at all. The
    # merged #54 lib is two-phase: teardown (stop/disable) before
    # files, then daemon-reload and deferred enable/start after
    # files. The sanitize step between quiesce and rollback below
    # (was_active=false) leaves nothing to start in the record, so
    # no transient wrong-unit start is possible from the rollback
    # record. The authoritative post-apply after rollback
    # reconciles exact enablement by re-applying the captured
    # ORIGINAL state onto the RESTORED unit with checked failures.
    # See the start note in the post-apply block below for the same
    # two-phase reasoning.
    local quiesce_stop_done=0
    if [ "$svc_owned" = "1" ]; then
        local quiesce_unit_absent_proven=0
        local quiesce_en_state=""
        local quiesce_ac_state=""
        # Absent proof requires no loadable unit file (test -e
        # false; a dangling symlink has no loadable referent, so
        # it is allowed here and the manager queries below decide)
        # plus the absent pair (is-enabled absent and is-active
        # absent/inactive). Known non-absent query states are not
        # proven absent, so stop/disable are attempted normally.
        # The fresh-absent case (no file at all) is test -e false
        # with no link either and is proven the same way.
        quiesce_en_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
        quiesce_ac_state="$(systemctl_query_state is-active chell-cdclk-fix.service)"
        case "$quiesce_en_state:$quiesce_ac_state" in
            enabled:active | enabled:inactive | disabled:active | disabled:inactive | absent:absent | absent:inactive) ;;
            *)
                log_error "Cannot determine chell-cdclk-fix.service state before quiesce (is-enabled=$quiesce_en_state, is-active=$quiesce_ac_state); leaving service and rollback records untouched."
                return 1
                ;;
        esac
        if [ ! -e "$service_file" ] && [ "$quiesce_en_state" = "absent" ] && { [ "$quiesce_ac_state" = "absent" ] || [ "$quiesce_ac_state" = "inactive" ]; }; then
            quiesce_unit_absent_proven=1
        fi
        # Disable iff the desired end-state is disabled
        # (desired_enabled=0). Stop always runs for an owned unit:
        # it is checked, with the absent-proven case (no unit file
        # and the manager reports the unit absent) tolerated and
        # the disabled-state probe preserved on disable failure.
        # quiesce_stop_done is set ONLY on a successful (rc 0) stop
        # -- an absent-tolerated stop does not count as "was
        # stopped" for later wording.
        local quiesce_disable_state=""
        log_info "Quiescing chell-cdclk-fix.service before graphics rollback (svc_owned=$svc_owned source: $desired_source, desired_enabled=$desired_enabled)."
        if sudo systemctl stop chell-cdclk-fix.service; then
            quiesce_stop_done=1
        elif [ "$quiesce_unit_absent_proven" = "1" ]; then
            log_info "chell-cdclk-fix.service is absent (no unit file and manager reports it absent); skipping stop."
        else
            log_error "Failed to stop chell-cdclk-fix.service before rollback: service could not be stopped; records untouched, fix the error and re-run --uninstall."
            return 1
        fi
        if [ "$desired_enabled" = "0" ]; then
            log_info "Disabling chell-cdclk-fix.service before rollback (desired end-state disabled, source: $desired_source)."
            if ! sudo systemctl disable chell-cdclk-fix.service; then
                quiesce_disable_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
                if [ "$quiesce_disable_state" = "disabled" ]; then
                    log_warn "chell-cdclk-fix.service cannot be disabled or is already disabled (static/indirect/masked/linked state); continuing."
                elif [ "$quiesce_unit_absent_proven" = "1" ]; then
                    log_info "chell-cdclk-fix.service is absent (no unit file and manager reports it absent); skipping disable."
                else
                    log_error "Failed to disable chell-cdclk-fix.service before rollback; records untouched, fix the error and re-run --uninstall."
                    return 1
                fi
            fi
        else
            log_info "Leaving chell-cdclk-fix.service enablement unchanged before rollback (svc_owned=$svc_owned enabled=$desired_enabled source: $desired_source); stop only."
        fi
    else
        log_info "Skipping quiesce of chell-cdclk-fix.service before graphics rollback: no positive ownership (source: $desired_source); the service is left completely untouched (not stopped or disabled)."
    fi

    if [ "$svc_remove_after_quiesce" = "1" ]; then
        if ! graphics_remove_service_record; then
            log_error "Cannot remove the contradictory service record after quiesce; keeping rollback records and journal for retry."
            return 1
        fi
        svc_record_present=0
        log_info "Removed contradictory service record for originally-absent unit after quiesce."
    fi

    # Sanitize the captured service record before rollback: when a
    # service record says the original was active, rewrite its
    # was_active to false in the manifest so rollback_component
    # never starts a unit from it -- not the installer unit nor any
    # other unit; the merged two-phase lib finds nothing to start
    # here. The true active state
    # is preserved in
    # $svc_was_active above and re-applied onto the RESTORED unit
    # by the post-apply plain start below (and restored in the
    # manifest by the rollback-failure upsert). This in-manifest
    # sanitize is only about never starting a unit from a rollback
    # record; it is NOT the durable retry source any more. The
    # interruption-safe journal written before quiesce carries the
    # true desired_active, so a kill in this window (or later, even
    # after rollback consumed the record) resumes from the journal
    # and re-applies the original active state.
    if [ "$svc_record_present" = "1" ] && [ "$svc_was_active" = "1" ]; then
        log_info "Sanitizing captured chell-cdclk-fix.service state in the manifest (was_enabled=$svc_was_enabled was_active=false) before rollback so rollback never starts the installer unit; the original active state will be re-applied to the restored unit after rollback."
        if ! graphics_upsert_service_record "$svc_was_enabled" 0; then
            log_error "Failed to sanitize captured chell-cdclk-fix.service state in the manifest at $svc_manifest_file before rollback; aborting before rollback, records untouched (any pending-regeneration marker persists for retry). Fix the manifest and re-run --uninstall."
            return 1
        fi
    fi

    # Rollback tracked files via manifest (grub, modprobe, service,
    # script). Do NOT suppress stderr or swallow the rc (#41): on
    # failure, return nonzero WITHOUT rm-ing tracked files, leaving the
    # restored/partial state and manifest records intact for a retry.
    # setup.sh aggregates this rc into its uninstall failure flag.
    local rollback_rc=0
    local rollback_svc_note="No captured service-state record was present to preserve for retry."
    local rollback_stop_note=""
    rollback_component "graphics" || rollback_rc=$?
    # A zero rollback exit does not prove every graphics file was
    # restored: the lib deliberately keeps out-of-scope (resolved-path)
    # file records verbatim without counting them as failures when no
    # deferred positive service actions remain, so rollback_component
    # can return 0 with a graphics record retained (round-6 P2).
    # Distinguish that retained-record case -- and the fail-closed
    # unverifiable case -- from complete rollback here, before any
    # untracked-file handling, daemon-reload/post-apply, journal or
    # marker cleanup, or success claim. Only runs on an rc0 rollback:
    # a nonzero rollback already fails through the shared block below.
    local retained_output=""
    local retained_rc=0
    local retained_count=0
    local retained_list=""
    # Mirror the lib rollback scope default (lib/backup.sh:1511) for
    # the guidance message below.
    local allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    if [ "$rollback_rc" -eq 0 ]; then
        retained_output="$(graphics_retained_graphics_records)" || retained_rc=$?
        if [ "$retained_rc" -eq 0 ] && ! graphics_path_absent "$(graphics_manifest_file)" \
            && [ "$(type -t manifest_verify_component_released)" = function ]; then
            manifest_verify_component_released graphics || retained_rc=$?
        fi
        if [ "$retained_rc" -eq 1 ] && [ -n "$retained_output" ]; then
            retained_count="$(printf '%s\n' "$retained_output" | grep -c . || true)"
            retained_list="$(printf '%s\n' "$retained_output" | awk 'BEGIN { first = 1 } { if (!first) printf ", "; printf "%s", $0; first = 0 } END { printf "\n" }')"
        fi
    fi
    if [ "$rollback_rc" -ne 0 ] || [ "$retained_rc" -ne 0 ]; then
        # Single OWNED branch (journal or derived): always upsert the
        # authoritative desired values, with no sanitized-fresh special
        # case. The journal is retained on this path, so a failed upsert
        # only warns -- the retry still knows the desired state even
        # if rollback left the manifest record unusable.
        if [ "$svc_owned" = "1" ]; then
            if graphics_upsert_service_record "$desired_enabled" "$desired_active"; then
                rollback_svc_note="Desired service-state record (was_enabled=$desired_enabled was_active=$desired_active, source: $desired_source) was preserved/restored in the manifest for retry."
            else
                log_warn "Failed to restore chell-cdclk-fix.service state (was_enabled=$desired_enabled was_active=$desired_active source: $desired_source) into $svc_manifest_file; restore that state manually on retry."
                rollback_svc_note="Desired service-state values (was_enabled=$desired_enabled was_active=$desired_active) could not be restored; see warning above."
            fi
            if [ "$svc_journal_active" = "1" ]; then
                rollback_svc_note="$rollback_svc_note The pending service-state journal is retained for retry, so the desired values survive even if the upsert failed."
            fi
        fi
        if [ "$quiesce_stop_done" = "1" ]; then
            rollback_stop_note=" chell-cdclk-fix.service was stopped before rollback (and possibly disabled by quiesce)."
        fi
        if [ "$rollback_rc" -ne 0 ]; then
            log_error "Rollback of the graphics component failed (rc=$rollback_rc); leaving tracked worker/unit files and manifest records untouched for retry. $rollback_svc_note$rollback_stop_note Fix the manifest/backup problem and re-run --uninstall; the re-run restores the captured state."
            return "$rollback_rc"
        elif [ "$retained_rc" -eq 1 ] && [ -z "$retained_output" ]; then
            log_error "Rollback returned success but the manifest still records graphics ownership. Check $svc_manifest_file and re-run --uninstall. $rollback_svc_note$rollback_stop_note"
            return 1
        elif [ "$retained_rc" -eq 1 ]; then
            log_error "Rollback of the graphics component reported success (rc=0) but retained $retained_count graphics file record(s) outside the rollback scope: $retained_list. Their resolved paths are outside the allowed rollback prefixes (CROS_ENABLEMENT_ALLOWED_PREFIXES=$allowed_prefixes), so the lib skipped those files and kept their records while still returning 0; the graphics rollback is therefore incomplete. The retained files and their manifest records were left untouched, and no daemon-reload, service post-apply, GRUB regeneration, or uninstall completion was performed. $rollback_svc_note$rollback_stop_note Remedy: fix the out-of-scope target (for example replace a retained symlink with a regular file, move its referent into an allowed prefix, or widen CROS_ENABLEMENT_ALLOWED_PREFIXES to include the resolved path), then re-run --uninstall."
            return 1
        else
            log_error "Rollback of the graphics component reported success (rc=0) but retained graphics file records could not be verified (detector rc=$retained_rc, manifest $svc_manifest_file); treating the rollback as incomplete fail-closed. The retained files and manifest records were left untouched, and no daemon-reload, service post-apply, GRUB regeneration, or uninstall completion was performed. $rollback_svc_note$rollback_stop_note Fix the manifest at $svc_manifest_file and re-run --uninstall."
            return 1
        fi
    fi

    # Rollback already removed tracked files that did not exist before
    # install and restored tracked files that did. NEVER-RM-ON-MISS
    # (#60 P1): an untracked worker/unit here may be a just-restored
    # was_existing original whose manifest record rollback just
    # consumed, so preserved-by-default is the only safe fallback --
    # a second uninstall (or a retry after a regen failure) must never
    # sudo rm restored originals merely because they now look
    # untracked. Removal of untracked files (legacy installs predating
    # the manifest) requires the explicit CROS_GRAPHICS_REMOVE_UNTRACKED=1
    # opt-in on an eligible legacy-only invocation; an rm failure then
    # accumulates into rc and the run still
    # continues to daemon-reload/regeneration instead of aborting early.
    local rc=0
    local preserved_untracked_paths=""
    if [ "$worker_tracked" = "1" ]; then
        log_info "Preserving $installed_script as restored/removed by manifest rollback (tracked for [graphics])."
    elif [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ] && [ "$legacy_cleanup_eligible" = "1" ]; then
        if ! sudo rm -f "$installed_script"; then
            log_error "Failed to remove untracked $installed_script after successful rollback."
            rc=1
        fi
    else
        preserved_untracked_paths="$preserved_untracked_paths $installed_script"
        if [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ] && [ "$legacy_cleanup_eligible" = "0" ]; then
            log_warn "CROS_GRAPHICS_REMOVE_UNTRACKED=1 not applied to $installed_script: this invocation is not a positively identified legacy-only first uninstall (previously managed/restored paths cannot be ruled out); preserving $installed_script (not manifest-tracked; rollback may have restored an original that now looks untracked)."
        else
            log_warn "Preserving untracked $installed_script (not manifest-tracked; rollback may have restored an original that now looks untracked)."
        fi
    fi
    if [ "$unit_tracked" = "1" ]; then
        log_info "Preserving $service_file as restored/removed by manifest rollback (tracked for [graphics])."
    elif [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ] && [ "$legacy_cleanup_eligible" = "1" ]; then
        if ! sudo rm -f "$service_file"; then
            log_error "Failed to remove untracked $service_file after successful rollback."
            rc=1
        fi
    else
        preserved_untracked_paths="$preserved_untracked_paths $service_file"
        if [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ] && [ "$legacy_cleanup_eligible" = "0" ]; then
            log_warn "CROS_GRAPHICS_REMOVE_UNTRACKED=1 not applied to $service_file: this invocation is not a positively identified legacy-only first uninstall (previously managed/restored paths cannot be ruled out); preserving $service_file (not manifest-tracked; rollback may have restored an original that now looks untracked)."
        else
            log_warn "Preserving untracked $service_file (not manifest-tracked; rollback may have restored an original that now looks untracked)."
        fi
    fi
    if [ -n "$preserved_untracked_paths" ]; then
        if [ "$legacy_cleanup_eligible" = "1" ] && [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" != "1" ]; then
            log_warn "Untracked graphics files were preserved; remove them manually with 'sudo rm -f$preserved_untracked_paths' or re-run uninstall with CROS_GRAPHICS_REMOVE_UNTRACKED=1 to remove untracked files."
        else
            log_warn "Untracked graphics files were preserved; they may be originals restored by manifest rollback. Verify each file manually and remove only installer leftovers with 'sudo rm -f$preserved_untracked_paths'; do NOT use CROS_GRAPHICS_REMOVE_UNTRACKED=1 for these paths on a retry."
            if [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ] && [ "$legacy_cleanup_eligible" = "0" ]; then
                log_info "CROS_GRAPHICS_REMOVE_UNTRACKED=1 was not applied on this invocation because it is not a positively identified legacy-only first uninstall; uninstall provenance is recorded at $provenance_file (previously managed/restored paths cannot be ruled out), so the preserved paths above must be verified manually."
            fi
        fi
    fi

    # Shared modprobe ownership is a conservative preservation signal;
    # rollback_component restores only records whose primary owner is graphics.
    # The journal proves a legacy cleanup was requested before an
    # interruption, not that the current files are safe to delete.
    # Reconcile the service below, but report any unfinished file work.
    local legacy_leftover=0
    # The journal source is populated only on resume. Verify first-run
    # removals too before retiring an otherwise reconciled service journal.
    if [ "${journal_source:-$desired_source}" = "explicit-legacy-cleanup" ]; then
        local leftover
        for leftover in "$installed_script" "$service_file"; do
            if ! graphics_path_absent "$leftover"; then
                log_error "Interrupted legacy cleanup incomplete: $leftover remains or its absence cannot be verified. Check the file manually and remove it only if it is an installer leftover."
                rc=1
                legacy_leftover=1
            fi
        done
    fi

    # Reload units (restored/removed unit files). Daemon-reload is
    # checked separately: the post-apply start/stop below is gated on
    # it (the loaded definition must be the restored unit), while
    # enable/disable (disk symlinks) still runs. Then, when positive
    # service ownership was proven, authoritatively re-apply the
    # captured ORIGINAL state onto the RESTORED unit. The sanitize
    # above leaves nothing for the merged two-phase lib to start
    # during rollback (teardown before files, deferred enable/start
    # after files + daemon-reload), and this post-apply reconciles
    # exact enablement, so it guarantees the final state.
    # Regeneration below is still attempted afterwards even if
    # daemon-reload or the post-apply failed.
    local rc_daemon=0
    if ! sudo systemctl daemon-reload; then
        log_error "systemctl daemon-reload failed after graphics rollback; run 'sudo systemctl daemon-reload' manually."
        rc=1
        rc_daemon=1
    fi

    if [ "$svc_owned" = "1" ]; then
        local svc_file_present_for_apply=0
        local svc_selection_unknown=0
        local svc_apply_fail=0
        local svc_enable_call_ok=0
        local svc_active_call_ok=0
        local svc_active_attempted=0
        local svc_disable_state=""
        local svc_en_state=""
        local svc_ac_state=""
        # Present/absent selection (bounded queries only): the
        # unit is present for apply purposes when a loadable unit
        # file is on disk (test -e follows a symlink to a regular
        # file, so symlink-to-regular counts present; a dangling
        # symlink is NOT a loadable unit file and falls through).
        # With no loadable file, manager queries decide: a known
        # non-absent state (is-enabled enabled/disabled, or
        # is-active active; e.g. a generated/vendor unit) counts
        # present, while the absent pair (is-enabled absent plus
        # is-active absent/inactive) counts absent. Any other
        # combination (unknown involved) cannot establish present
        # vs absent: fail closed below, retain the journal and
        # skip the apply/verify actions entirely. Routing a
        # dangling link to the present branch would make a
        # desired-disabled disable fail against a unit the manager
        # cannot load and could never converge.
        if [ -e "$service_file" ]; then
            svc_file_present_for_apply=1
        else
            svc_en_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
            svc_ac_state="$(systemctl_query_state is-active chell-cdclk-fix.service)"
            if [ "$svc_en_state" = "enabled" ] || [ "$svc_en_state" = "disabled" ] || [ "$svc_ac_state" = "active" ]; then
                svc_file_present_for_apply=1
            elif [ "$svc_en_state" = "absent" ] && { [ "$svc_ac_state" = "absent" ] || [ "$svc_ac_state" = "inactive" ]; }; then
                svc_file_present_for_apply=0
            else
                svc_selection_unknown=1
                svc_apply_fail=1
                log_error "Cannot establish whether chell-cdclk-fix.service is present or absent after rollback (is-enabled state='$svc_en_state', is-active state='$svc_ac_state', desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source); skipping service apply/verification and retaining the pending journal for retry. Fix the systemctl query failure and re-run --uninstall."
            fi
        fi
        if [ "$svc_file_present_for_apply" = "1" ]; then
            if [ "$desired_enabled" = "1" ]; then
                # Disable-then-enable reconciles the EXACT WantedBy
                # symlink set of the restored unit: enable alone only
                # adds the restored unit's WantedBy links and would
                # leave installer-era target links (e.g.
                # graphical.target.wants created when the installer
                # unit was enabled) in place, so the original
                # enablement set would not be exactly restored.
                log_info "Applying original chell-cdclk-fix.service state to the restored unit: disable then enable (source: $desired_source)."
                if ! sudo systemctl disable chell-cdclk-fix.service; then
                    svc_disable_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
                    if [ "$svc_disable_state" = "disabled" ]; then
                        log_warn "chell-cdclk-fix.service cannot be disabled or is already disabled (static/indirect/masked/linked state); continuing to enable it to restore its original state."
                    else
                        svc_apply_fail=1
                        log_error "Failed to disable chell-cdclk-fix.service before re-enabling it to restore its original state (desired enabled=1 source: $desired_source)."
                    fi
                fi
                if [ "$svc_apply_fail" -eq 0 ]; then
                    if sudo systemctl enable chell-cdclk-fix.service; then
                        svc_enable_call_ok=1
                    else
                        svc_apply_fail=1
                        log_error "Failed to enable chell-cdclk-fix.service to restore its original state (desired enabled=1 source: $desired_source)."
                    fi
                fi
            else
                log_info "Applying original chell-cdclk-fix.service state to the restored unit: disable (source: $desired_source)."
                if sudo systemctl disable chell-cdclk-fix.service; then
                    svc_enable_call_ok=1
                else
                    svc_disable_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
                    if [ "$svc_disable_state" = "disabled" ]; then
                        log_warn "chell-cdclk-fix.service cannot be disabled or is already disabled (static/indirect/masked/linked state); treating desired disabled state as satisfied pending verification."
                        svc_enable_call_ok=1
                    else
                        svc_apply_fail=1
                        log_error "Failed to disable chell-cdclk-fix.service to restore its original state (desired enabled=0 source: $desired_source)."
                    fi
                fi
            fi
            if [ "$rc_daemon" -ne 0 ]; then
                log_error "Skipping start/stop of chell-cdclk-fix.service because daemon-reload failed; the loaded unit definition may not be the restored unit."
                svc_apply_fail=1
            elif [ "$desired_active" = "1" ]; then
                # Plain start, never restart: restart would
                # double-execute under the #54 two-phase lib, and
                # the sanitize above means this start executes the
                # restored unit definition once in this run (the
                # unit is inactive here, so start is not a no-op).
                # Journal semantics are at-least-once: a kill after
                # this start and before the journal clear re-runs
                # quiesce + post-apply on the retry.
                svc_active_attempted=1
                log_info "Applying original chell-cdclk-fix.service state to the restored unit: start (source: $desired_source)."
                if sudo systemctl start chell-cdclk-fix.service; then
                    svc_active_call_ok=1
                else
                    svc_apply_fail=1
                    log_error "Failed to start chell-cdclk-fix.service to restore its original state (desired active=1 source: $desired_source)."
                fi
            else
                svc_active_attempted=1
                log_info "Applying original chell-cdclk-fix.service state to the restored unit: stop (source: $desired_source)."
                if sudo systemctl stop chell-cdclk-fix.service; then
                    svc_active_call_ok=1
                else
                    svc_apply_fail=1
                    log_error "Failed to stop chell-cdclk-fix.service to restore its original state (desired active=0 source: $desired_source)."
                fi
            fi
            if [ "$svc_enable_call_ok" = "1" ]; then
                svc_en_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
                if [ "$desired_enabled" = "1" ]; then
                    if [ "$svc_en_state" != "enabled" ]; then
                        svc_apply_fail=1
                        log_error "Verification of restored chell-cdclk-fix.service enablement failed: expected state='enabled' but 'systemctl is-enabled' classification state='$svc_en_state' (desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source)."
                    fi
                elif [ "$svc_en_state" != "disabled" ]; then
                    svc_apply_fail=1
                    log_error "Verification of restored chell-cdclk-fix.service enablement failed: expected state='disabled' but 'systemctl is-enabled' classification state='$svc_en_state' (desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source)."
                fi
            fi
            if [ "$svc_active_attempted" = "1" ] && [ "$svc_active_call_ok" = "1" ]; then
                svc_ac_state="$(systemctl_query_state is-active chell-cdclk-fix.service)"
                if [ "$desired_active" = "1" ]; then
                    if [ "$svc_ac_state" != "active" ]; then
                        svc_apply_fail=1
                        log_error "Verification of restored chell-cdclk-fix.service active state failed: expected state='active' but 'systemctl is-active' classification state='$svc_ac_state' (desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source)."
                    fi
                elif [ "$svc_ac_state" != "inactive" ]; then
                    svc_apply_fail=1
                    log_error "Verification of restored chell-cdclk-fix.service active state failed: expected state='inactive' but 'systemctl is-active' classification state='$svc_ac_state' (desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source)."
                fi
            fi
        elif [ "$svc_selection_unknown" = "1" ]; then
            # Already logged and failed at selection time above;
            # fall through to the shared upsert/retain handling.
            :
        else
            log_info "chell-cdclk-fix.service unit is absent after rollback (no unit file and manager reports it absent); verifying no dangling enablement remains (source: $desired_source)."
            svc_en_state="$(systemctl_query_state is-enabled chell-cdclk-fix.service)"
            svc_ac_state="$(systemctl_query_state is-active chell-cdclk-fix.service)"
            if [ "$desired_enabled" = "1" ] || [ "$desired_active" = "1" ]; then
                svc_apply_fail=1
                log_error "Verification of absent chell-cdclk-fix.service failed: positive desired state cannot be satisfied by an absent unit (desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source; confirmed is-enabled state='$svc_en_state', is-active state='$svc_ac_state')."
            elif [ "$svc_en_state" != "absent" ] || { [ "$svc_ac_state" != "absent" ] && [ "$svc_ac_state" != "inactive" ]; }; then
                svc_apply_fail=1
                log_error "Verification of absent chell-cdclk-fix.service failed: expected is-enabled state='absent' and is-active state='absent' or 'inactive', but got is-enabled state='$svc_en_state', is-active state='$svc_ac_state' (desired_enabled=$desired_enabled desired_active=$desired_active source: $desired_source); remove any stale enablement manually."
            fi
        fi
        if [ "$svc_apply_fail" -ne 0 ]; then
            if ! graphics_upsert_service_record "$desired_enabled" "$desired_active"; then
                log_warn "Failed to upsert chell-cdclk-fix.service desired state (was_enabled=$desired_enabled was_active=$desired_active source: $desired_source) into $svc_manifest_file for retry; restore manually and verify with 'systemctl is-enabled/is-active chell-cdclk-fix.service'."
            fi
            log_error "Failed to restore original chell-cdclk-fix.service state (enabled=$desired_enabled active=$desired_active source: $desired_source) onto the restored unit; desired state preserved/reinserted in the manifest for retry where possible. Fix the error and re-run --uninstall."
            rc=1
        fi
        # Clear the journal only after the authoritative post-apply
        # fully succeeded (including daemon-reload). A failed post-apply
        # or daemon-reload keeps it for the retry; regeneration is a
        # separate concern handled by its own marker below. A kill here
        # between success and clear re-runs quiesce + post-apply on the
        # retry (at-least-once window); power loss is outside the
        # guaranteed contract (no fsync).
        if [ "$svc_journal_active" = "1" ]; then
            if [ "$svc_apply_fail" -eq 0 ] && [ "$rc_daemon" -eq 0 ] && [ "$legacy_leftover" -eq 0 ]; then
                graphics_pending_service_state_clear
            else
                log_info "Retaining pending service-state journal $journal_file because service reconciliation failed or legacy files still require manual verification; the next --uninstall resumes from it."
            fi
        fi
    else
        log_warn "no captured original service state for chell-cdclk-fix.service; no positive ownership (no service record, no fresh-install unit record, no eligible legacy-cleanup opt-in on this invocation), so the service was not stopped or disabled; leaving enablement/state as-is - verify manually with 'systemctl is-enabled/is-active chell-cdclk-fix.service' and restore manually if needed."
    fi
    if graphics_pending_regen_exists; then
        local regen_rc=0
        graphics_regenerate_boot_config || regen_rc=$?
        # Clear the marker only on wrapper rc 0, independent of the
        # daemon-reload outcome above. Note the wrapper rc conflates
        # "regenerated" with "no regeneration tool found (warned,
        # unsupported)": clearing on rc 0 in the warned case is
        # acceptable because there is nothing runnable to retry, and
        # the warning already told the user to regenerate manually.
        if [ "$regen_rc" -eq 0 ]; then
            graphics_pending_regen_clear
            if graphics_pending_regen_exists initramfs-regen; then
                graphics_pending_regen_clear initramfs-regen
            fi
        else
            rc=1
        fi
    elif graphics_pending_regen_exists initramfs-regen; then
        if graphics_regenerate_initramfs; then
            graphics_pending_regen_clear initramfs-regen
        else
            rc=1
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    if [ -n "${MANIFEST_DIR:-}" ] && ! graphics_clear_recovery_file "$pending_marker"; then
        log_error "Could not clear pending-uninstall marker $pending_marker; retry --uninstall."
        return 1
    fi
    # Tombstone rationale (#60 round-7 P2): deliberately do NOT clear
    # the uninstall provenance here. Clearing it on a successful
    # uninstall would let a second opt-in uninstall on this machine
    # treat preserved restored originals as eligible legacy files and
    # delete them. Only a fully successful install clears it.
    log_success "Graphics fix uninstalled."
    return 0
}

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --cycle-dpms               Trigger DPMS cycle to elevate CDCLK"
    echo "  --cycle-dpms-if-needed     Trigger DPMS cycle only if CDCLK < 400 MHz"
    echo "  --install-service          Install persistent CDCLK auto-fix service"
    echo "  --uninstall, -u            Uninstall graphics fix and rollback configs"
    echo "                             Untracked worker/unit files are preserved unless CROS_GRAPHICS_REMOVE_UNTRACKED=1 (eligible legacy-only first uninstall only; see below)"
    echo "                             that opt-in also stops/disables a legacy unrecorded chell-cdclk-fix.service; without a service record, a fresh-install unit record, or the opt-in, the service is left completely alone"
    echo "                             the opt-in is honoured only on a positively identified legacy-only first uninstall (no managed records, pending journal, pending regeneration, or uninstall provenance); otherwise it is ignored for possibly-restored originals and manual verification is advised"
    echo "                             an interrupted uninstall with a pending service-state journal is resumed on the next --uninstall (graphics-service-state.pending.json in the manifest dir); service-state side effects are at-least-once (a kill after a successful start re-runs quiesce/post-apply), only the enabled/active booleans converge"
    echo "  --dry-run, -n              Preview without modifying system"
    echo "                             if systemd state is unknown before quiesce, uninstall stops before changing the service or rolling back files. Restore systemd access and retry --uninstall."
    echo "  --allow-unverified         Allow mutation on unverified (non-Chell) hardware (env: CROS_ENABLEMENT_ALLOW_UNVERIFIED=1; install paths only)"
    echo "                             Note: if lib/syscheck.sh is missing, install paths fail closed even with --dry-run"
    echo "CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1  Explicitly discard a pending uninstall journal before installing; install otherwise refuses while one exists (env; install paths; ignored by --dry-run)"
    echo "  --help, -h                 Show help"
}

# Parse CLI arguments (support --dry-run as global flag)
ACTION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --cycle-dpms)
            ACTION="cycle-dpms"
            shift
            ;;
        --cycle-dpms-if-needed)
            ACTION="cycle-dpms-if-needed"
            shift
            ;;
        --install-service)
            ACTION="install-service"
            shift
            ;;
        --uninstall | -u)
            ACTION="uninstall"
            shift
            ;;
        --dry-run | -n)
            export DRY_RUN=1
            shift
            ;;
        --allow-unverified)
            export CROS_ENABLEMENT_ALLOW_UNVERIFIED=1
            shift
            ;;
        -h | --help)
            show_help
            exit 0
            ;;
        --*)
            log_error "Unknown option: $1"
            show_help >&2
            exit 2
            ;;
        *)
            log_error "Unknown option: $1"
            show_help >&2
            exit 2
            ;;
    esac
done

# Validate the entry that will be replaced. Resolve the parent only:
# a final symlink (including a mask) is handled by the per-file guards.
graphics_install_path_in_scope() {
    local path="$1" parent resolved prefix
    local -a prefixes
    parent="$(realpath -m -- "${path%/*}/")" || return 1
    resolved="${parent%/}/${path##*/}"
    read -r -a prefixes <<< "${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    for prefix in "${prefixes[@]}"; do
        [[ "$prefix" == /* ]] || continue
        # Preserve rollback's glob support for sandbox prefixes.
        # shellcheck disable=SC2053
        if [[ "$resolved" == "${prefix%/}/"* || ("$prefix" == *[\*\?\[]* && "$resolved" == $prefix) ]]; then
            return 0
        fi
    done
    return 1
}

# Runtime workers do not use installer paths. Check effective file names
# before any install or rollback, including dry-run previews.
if [[ "$ACTION" != cycle-dpms && "$ACTION" != cycle-dpms-if-needed ]]; then
    for key in GRUB_FILE CMDLINE_FILE CDCLK_SERVICE_FILE CDCLK_SCRIPT_FILE MODPROBE_CONF; do
        path="${!key}"
        # The library guard rejects a missing shared target before mutation.
        if [[ "$key" == MODPROBE_CONF && -z "$path" ]]; then continue; fi
        if [[ "$path" != /* || "$path" == */ || "$path/" == */../* || "$path/" == */./* || "$path" =~ [[:cntrl:]] ]]; then
            printf 'Invalid %s override. Expected an absolute file path without dot components or control characters.\n' "$key" >&2
            exit 2
        fi
        if [[ "$key" == CDCLK_SCRIPT_FILE && ! "$path" =~ ^/[a-zA-Z0-9_./+-]+$ ]]; then
            printf 'Invalid CDCLK_SCRIPT_FILE override for systemd ExecStart.\n' >&2
            exit 2
        fi
        # CMDLINE_FILE is read-only. Uninstall must still be able to
        # report retained records if rollback scope changed since install.
        if [[ "$ACTION" != uninstall && "$key" != CMDLINE_FILE ]] && ! graphics_install_path_in_scope "$path"; then
            printf 'Invalid %s override outside the allowed rollback prefixes.\n' "$key" >&2
            exit 2
        fi
    done
fi

case "$ACTION" in
    cycle-dpms)
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would trigger DPMS cycle (cycle-dpms)"
            exit 0
        fi
        cycle_dpms
        exit 0
        ;;
    cycle-dpms-if-needed)
        cur_clk="$(get_cdclk_khz)"
        if [ -n "$cur_clk" ] && [ "$cur_clk" -lt 400000 ] 2> /dev/null; then
            log_info "Detected CDCLK ($cur_clk kHz) < 400000 kHz. Running DPMS cycle..."
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would trigger DPMS cycle (cycle-dpms-if-needed)"
            else
                cycle_dpms
            fi
        else
            log_info "CDCLK is already optimal ($cur_clk kHz). No action needed."
        fi
        exit 0
        ;;
    install-service)
        install_autofix_service || exit 1
        exit 0
        ;;
    uninstall)
        uninstall_graphics || exit 1
        exit 0
        ;;
esac

# Mutation gate (#42) for the default install path: this fall-through edits
# GRUB, installs the i915 modprobe config and (below) the CDCLK service, so
# it must pass the same gate as --install-service before ANY mutation. The
# --cycle-dpms* runtime paths above exit before reaching this point and are
# intentionally exempt.
graphics_require_mutation_allowed || exit 1

# Backup/manifest guard for the default path (#39): before the first
# mutation below (GRUB edit), a non-dry-run must have lib/backup.sh
# available from the checkout. Dry-run previews do not call the backup
# helpers and are allowed to proceed without them.
if [ "${DRY_RUN:-0}" != "1" ]; then
    graphics_require_backup_libs "install the graphics configuration" register_dependency_if_tracked || exit 1
    # Parse/shape preflight (Stage R4): validate the manifest with
    # the capture helper before the diagnosis and the first backup
    # below (GRUB), for the same current-lib fold reason as in
    # install_autofix_service: a corrupt manifest would otherwise
    # be reset to empty by the first backup's manifest_add_entry.
    # Validation lives only in this non-dry-run branch: dry-run
    # previews must not abort on a corrupt manifest (they preview
    # with warns and never call the backup helpers).
    # install_autofix_service re-validates on its own entry point.
    default_preflight_manifest_file="$(graphics_manifest_file)"
    default_preflight_cap_rc=0
    graphics_capture_manifest_service_state "$default_preflight_manifest_file" "$CDCLK_SERVICE_FILE" > /dev/null || default_preflight_cap_rc=$?
    if [ "$default_preflight_cap_rc" -ne 0 ]; then
        log_error "install manifest corrupt/unreadable ($default_preflight_manifest_file, capture rc=$default_preflight_cap_rc); aborting before install."
        exit 1
    fi
    # Stage A (round 4 finding 1): the default path edits GRUB before it
    # reaches install_autofix_service, so the pending-uninstall gate must
    # run here, before that first mutation (read-only except an explicit
    # discard). Dry-run has no preview here; install_autofix_service
    # previews later in its dry-run block.
    graphics_check_uninstall_journal || exit 1

    # Stage B (round 4 finding 2): refuse directory/non-regular
    # destinations UPFRONT, before log_section, the GRUB backup/sed and
    # any modprobe/worker/unit mutation. A directory symlink at one of
    # these paths would otherwise make a plain `mv -f` drop staged
    # content INTO its referent instead of replacing the link. These
    # mirror the per-site refuses in install_autofix_service (worker and
    # unit) and in the modprobe section below (defence in depth). The
    # dry-run branch never reaches this block.
    graphics_refuse_nonregular "$CDCLK_SCRIPT_FILE" "worker script" || exit 1
    graphics_refuse_nonregular "$CDCLK_SERVICE_FILE" "unit file" || exit 1
    graphics_refuse_nonregular "$MODPROBE_CONF" "modprobe config" || exit 1
fi

log_section "Graphics & Display Pipeline Diagnosis for Chell (HD515 i915)"
echo "Current cmdline: $(cat "$CMDLINE_FILE" 2> /dev/null | tr ' ' '\n' | grep -E 'nomodeset|quiet|i915' || true)"
if [ -f "$GRUB_FILE" ]; then
    echo "GRUB file: $(grep GRUB_CMDLINE_LINUX_DEFAULT "$GRUB_FILE" 2>&1 | head -1)"
else
    echo "GRUB file: (not found - $GRUB_FILE missing)"
fi
echo "Driver now: $(readlink /sys/class/drm/card*/device/driver 2>&1 | head -1 | xargs basename 2> /dev/null || echo none)"

cdclk_khz="$(get_cdclk_khz)"
if [ -n "$cdclk_khz" ] && [ "$cdclk_khz" -gt 0 ] 2> /dev/null; then
    echo "Current CDCLK: ${cdclk_khz} kHz (DPMS cycle threshold: 400 MHz)"
fi

# Register or deploy the shared power/graphics configuration before editing GRUB.
if [ -z "$MODPROBE_CONF" ]; then
    log_warn "Shared modprobe target unavailable. Skipping i915 preview. A real install requires the current lib/backup.sh."
elif [ ! -f "$MODPROBE_CONF" ] || ! grep -q "enable_psr=0" "$MODPROBE_CONF" 2> /dev/null; then
    log_info "Configuring i915 tuning in $MODPROBE_CONF..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $MODPROBE_CONF (if exists)"
        log_dryrun "Would record in manifest: [graphics] $MODPROBE_CONF"
        log_dryrun "Install -D -m 0644 $ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf -> $MODPROBE_CONF (or embedded options)"
    else
        # Refuse non-regular destinations before the backup/install, so
        # a fifo/device here is never written through (symlinks remain
        # allowed: atomic install/rename replaces the link itself).
        graphics_refuse_nonregular "$MODPROBE_CONF" "modprobe config" || exit 1
        if ! graphics_backup_checked "$MODPROBE_CONF" "graphics"; then
            log_error "Failed to back up/record $MODPROBE_CONF in the manifest; aborting before installing the i915 tuning config."
            exit 1
        fi
        # Persist the retry obligation before changing initramfs input.
        graphics_pending_regen_write initramfs-regen || exit 1
        # Prefer source file if present, else embedded fallback. The
        # atomic helpers create the destination directory themselves.
        if [ -f "$ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf" ]; then
            if ! graphics_atomic_install_file "$ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf" "$MODPROBE_CONF" 0644; then
                log_error "Failed to install $MODPROBE_CONF from $ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf; aborting."
                exit 1
            fi
        else
            modprobe_write_rc=0
            graphics_atomic_write_file "$MODPROBE_CONF" 644 << 'CONF_EOF' || modprobe_write_rc=$?
# HP Chromebook 13 G1 (Chell) Graphics & Wireless Tuning
options i915 enable_psr=0 enable_fbc=0 enable_dc=0
options iwlwifi power_save=1 uapsd_disable=0
CONF_EOF
            if [ "$modprobe_write_rc" -ne 0 ]; then
                log_error "Failed to write $MODPROBE_CONF; aborting."
                exit 1
            fi
        fi
        log_success "Installed $MODPROBE_CONF"
    fi
else
    # File already has the correct content (typically deployed by power):
    # register dependency ownership only if it is already tracked, so
    # power's uninstall cannot remove the file out from under graphics.
    # register_dependency_if_tracked returns 0 when registered, 1 for an
    # untracked (user-owned) file that stays unclaimed, and >=2 when the
    # manifest cannot be trusted for this target or the registration
    # write failed. Those failures are fatal here — before the GRUB
    # edit — rather than best-effort bookkeeping to warn past.
    register_rc=0
    if [ "${DRY_RUN:-0}" = "1" ] && ! declare -F register_dependency_if_tracked > /dev/null; then
        log_dryrun "Would check dependency ownership for $MODPROBE_CONF with lib/backup.sh"
    else
        register_dependency_if_tracked "$MODPROBE_CONF" graphics || register_rc=$?
    fi
    if [ "$register_rc" -eq 1 ]; then
        log_info "$MODPROBE_CONF is untracked (user-owned); leaving it unclaimed (graphics did not deploy it)."
    elif [ "$register_rc" -ge 2 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "Could not register graphics dependency ownership for $MODPROBE_CONF (rc=$register_rc); dry-run preview only; a real run would abort here. Fix or repair the install manifest (see error above), then rerun fix-graphics."
        else
            log_error "Could not register graphics dependency ownership for $MODPROBE_CONF (rc=$register_rc); aborting before modifying GRUB. Fix or repair the install manifest (see error above), then rerun fix-graphics."
            exit 1
        fi
    fi
fi

# 2. Check and fix nomodeset

has_nomodeset=0
if grep -q "nomodeset" "$CMDLINE_FILE" 2> /dev/null; then
    has_nomodeset=1
elif [ -f "$GRUB_FILE" ] && grep -q "nomodeset" "$GRUB_FILE" 2> /dev/null; then
    has_nomodeset=1
fi
# Pending regeneration (#60 P1): branch on has_nomodeset OR a recorded
# pending regeneration. A retry after a regen failure whose nomodeset
# was file-only would otherwise see has_nomodeset=0 (the first run's
# sed already removed it from the GRUB file and /proc/cmdline never
# had it), skip regeneration entirely and still exit 0. The marker is
# written before the sed below and cleared only after a successful
# regeneration, so the retry regenerates here; dry-runs never write
# or clear the marker.
if [ "${DRY_RUN:-0}" = "1" ] && graphics_pending_regen_exists initramfs-regen; then
    log_dryrun "Would regenerate initramfs for pending regeneration from an earlier failed run"
fi
pending_regen=0
needs_regen=0
if graphics_pending_regen_exists; then
    pending_regen=1
fi
if [ "$has_nomodeset" = "1" ] || [ "$pending_regen" = "1" ]; then
    needs_regen=1
fi
if [ "$needs_regen" = "1" ]; then
    if [ "$has_nomodeset" = "1" ]; then
        log_info "nomodeset detected - removing from $GRUB_FILE"
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$has_nomodeset" = "1" ]; then
            log_dryrun "Would backup file: $GRUB_FILE"
            log_dryrun "Would sed -i 's/ *nomodeset//g' $GRUB_FILE && regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u if present)"
        else
            log_dryrun "Would regenerate GRUB/boot configuration (pending regeneration from an earlier failed run)"
        fi
    else
        if [ -f "$GRUB_FILE" ]; then
            if ! graphics_backup_checked "$GRUB_FILE" "graphics"; then
                log_error "Failed to back up/record $GRUB_FILE in the manifest; aborting before editing the boot configuration."
                exit 1
            fi
            # Symlink note (R2): GNU sed -i writes a temp file and
            # renames it over the pathname, so a symlink at $GRUB_FILE
            # is REPLACED by a regular file and its referent is left
            # untouched; cp -a above backed up the link itself, which
            # rollback restores. The [ -f ] guard here already keeps
            # non-regular/fifo/dangling-link destinations out of this
            # edit path.
            # Fail closed BEFORE sed: without a recorded pending
            # regeneration, a later regen failure could be forgotten
            # by a retry (nomodeset already sed'ed away above).
            graphics_pending_regen_write || exit 1
            if ! sudo sed -i 's/ *nomodeset//g' "$GRUB_FILE"; then
                log_error "Failed to remove nomodeset from $GRUB_FILE via sed; aborting. Pending regeneration is recorded and will be retried on the next default graphics install/uninstall run."
                exit 1
            fi
            grep GRUB_CMDLINE_LINUX_DEFAULT "$GRUB_FILE" || true
            # Regen honesty (#41 review): a present-but-failing GRUB or
            # initramfs tool is an error and aborts nonzero here --
            # the config file is already edited, so the message in
            # graphics_regenerate_* says it was NOT regenerated and
            # how to recover. The marker persists on failure. No tool
            # at all warns (unsupported, rc 0).
            if [ "$has_nomodeset" = "1" ]; then
                log_info "Removed nomodeset from GRUB; regeneration will run after modprobe configuration."
            else
                log_info "Pending regeneration will run after modprobe configuration."
            fi
        else
            if graphics_pending_regen_exists; then
                log_warn "A pending regeneration from an earlier failed run is still recorded, but $GRUB_FILE is missing so the edited configuration cannot be regenerated from here; if this system uses GRUB, regenerate manually (e.g. 'sudo update-grub'). The pending-regeneration marker is retained."
            else
                log_warn "GRUB file not found; cannot remove nomodeset from $GRUB_FILE"
            fi
        fi
    fi
fi

# Regenerate after all boot and modprobe inputs have been installed.
if [ "${DRY_RUN:-0}" != "1" ]; then
    if graphics_pending_regen_exists; then
        if [ ! -f "$GRUB_FILE" ]; then
            log_error "Pending GRUB regeneration requires $GRUB_FILE; restore it and retry."
            exit 1
        fi
        graphics_regenerate_boot_config || exit 1
        graphics_pending_regen_clear
        if graphics_pending_regen_exists initramfs-regen; then
            graphics_pending_regen_clear initramfs-regen
        fi
    elif graphics_pending_regen_exists initramfs-regen; then
        graphics_regenerate_initramfs || exit 1
        graphics_pending_regen_clear initramfs-regen
    fi
fi

# 3. Check CDCLK frequency status
if [ -n "$cdclk_khz" ] && [ "$cdclk_khz" -lt 400000 ] 2> /dev/null; then
    log_warn "CDCLK is ${cdclk_khz} kHz (< 400 MHz threshold). Triggering DPMS cycle..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would trigger DPMS cycle (skipped in dry-run)"
    else
        cycle_dpms
    fi
else
    log_success "CDCLK is optimal (${cdclk_khz} kHz)."
fi

# 4. Install / refresh the persistent service unconditionally (#39):
# install_autofix_service is manifest-aware (first backup wins) and
# handles DRY_RUN itself, so re-running the default path refreshes a
# previously installed (possibly broken) worker/unit instead of
# skipping it merely because a unit file already exists. A failure
# (enable/daemon-reload/manifest) aborts nonzero before the final
# success log below.
install_autofix_service || exit 1

log_success "Graphics configuration and verification completed."
