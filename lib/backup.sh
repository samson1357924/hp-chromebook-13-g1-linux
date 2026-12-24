#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/backup.sh - File Backup, Manifest Tracking and Rollback/Uninstall for HP Chromebook 13 G1 Linux Enablement

if [ -n "${_LIB_BACKUP_SH_LOADED:-}" ]; then
    return 0
fi
_LIB_BACKUP_SH_LOADED=1

SCRIPT_DIR_BACKUP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/logger.sh
source "$SCRIPT_DIR_BACKUP/logger.sh"

BACKUP_BASE_DIR="${CROS_ENABLEMENT_BACKUP_DIR:-/var/backups/cros-enablement}"
# Normalise away trailing slashes (except for the root "/" itself) so
# the orphan-prune loop's "$parent != $BACKUP_BASE_DIR" bound and the
# "$BACKUP_BASE_DIR/$timestamp$target" join behave identically whether
# or not the configured base carried a trailing slash.
while [ "$BACKUP_BASE_DIR" != "/" ] && [ "${BACKUP_BASE_DIR%/}" != "$BACKUP_BASE_DIR" ]; do
    BACKUP_BASE_DIR="${BACKUP_BASE_DIR%/}"
done
MANIFEST_DIR="${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}"
MANIFEST_FILE="$MANIFEST_DIR/install-manifest.json"

# Single source for the shared-file target paths (reference-counted across
# installer components; adopted by installer scripts in later phases). The
# exported canonical variable wins over the CROS_ENABLEMENT_* test seam,
# which wins over the production default, so a child re-sourcing the lib
# keeps the parent's exported value instead of re-deriving it from a
# differing CROS_* variable.
export CHELL_SHARED_WP_SUSPEND_TARGET="${CHELL_SHARED_WP_SUSPEND_TARGET:-${CROS_ENABLEMENT_WP_SUSPEND_TARGET:-/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf}}"
export CHELL_SHARED_MODPROBE_TARGET="${CHELL_SHARED_MODPROBE_TARGET:-${CROS_ENABLEMENT_MODPROBE_TARGET:-/etc/modprobe.d/99-hp-chell-power.conf}}"

# User-scoped manifest records (#48, shared contract with #47): a record
# may carry "user": "<username>" (absent = system/root record, as before).
# rollback_component scopes such a record to its owner's home only —
# a single canonical home (pw_dir when it really is that user's home,
# else /home/<user>/; /root/ only for root, never /home/root/) — never
# a blanket /home.
# Ownership on restore preserves the ORIGINAL metadata, not the record
# user: backups are taken with cp -a, so each restored entry is chowned
# to the lstat owner of its backup counterpart ALWAYS (user, root, and
# system records alike — a root-owned original in a user home stays
# root-owned, a non-primary gid stays). The record user is a FALLBACK
# only, used when the backup counterpart is missing or unstatable; if
# that user does not resolve either, warn and keep the current owner.
# Parent directories created by a restore are chowned the same way
# (counterpart-mapped, record-user fallback, else warn + leave) —
# with one refinement for NEW-format records (see "ancestors" below):
# recreated parents take their RECORDED uid/gid/mode instead.
# backup_file does NOT chown the backup tree any more: backup-store
# ancestors stay installer/admin (root) controlled with their mkdir
# modes (typically 755), so the user whose files were backed up can
# never delete/replace entries under a user-owned backup ancestor.
# Instead backup_file captures each existing source ancestor's
# uid/gid/mode (stat-follow semantics, keyed by the logical ancestor
# path) as metadata and threads it via BACKUP_LAST_ANCESTORS_JSON
# (backup_file_manifest_aware $6 -> manifest_add_entry $9) into an
# optional per-record field:
#   "ancestors": [{"path": "/home/alice/.config", "uid": 1000,
#                  "gid": 1001, "mode": 488}, ...]
# "mode" is the decimal integer permission bits (stat S_IMODE,
# 0..0o7777; 488 = 0750), not a string. Semantics: a new record sets
# the field iff the validated capture is non-empty; a non-refresh
# merge never touches an existing field (first-install baseline, like
# backup_path); a force refresh replaces it with the new capture or,
# when the new capture is empty/absent, pops it (a stale baseline must
# never survive rebaselining to a backup taken without metadata).
# Rollback discriminates on the field's SHAPE: a list value (even one
# whose entries all fail validation) marks a new-format record whose
# backup-tree ancestors are root stubs and must NOT be trusted as
# counterparts — recreated parents use the validated metadata, and a
# missing/invalid entry falls back per-entry (record user, else warn +
# keep current owner) WITHOUT failing the record. An absent or
# non-list field is a legacy record: the pre-existing
# counterpart-mapped branch applies unchanged (the restore bounds each
# mapped parent counterpart to the backup base before trusting it;
# outside the bound: record-user fallback), and modes are not
# restored (legacy backups recorded no ancestor modes). Metadata
# modes are applied with chmod AFTER lchown, only to newly created
# parents inside the existing euid-0 gate and per-dir TOCTOU scope
# rechecks; pre-existing parents are never touched in owner or mode.
# Capture failure is warn-only (the cp -a backup remains the fatal
# boundary): the record is then written without the field and restore
# takes the legacy branch on root-stub counterparts (degraded
# recreated-parent ownership, content still restored).
# Validation posture: the incoming threaded value is validated
# strictly by the manifest_add_entry writer (malformed => rc=1,
# byte-preserving); the rollback reader validates per-entry and
# leniently (invalid entry dropped with a warning naming "ancestors";
# invalid mode drops only the mode). "ancestors" is NOT a
# corrupt-abort field in any writer/reader: every other writer dumps
# the whole data dict, so the unknown key round-trips untouched on
# merges elsewhere, and the dry-run preview's outcome classification
# does not depend on it (malformed metadata still previews as
# "restored" via the fallback), so neither needs changes.
# Transaction flag (#48 finding 3): a record may carry "removed": bool
# (absent = legacy semantics, treated as removed). The audio legacy
# deploy commits removed=false atomically with its baseline backup
# (backup_file_manifest_aware $5 -> manifest_add_entry $8; a fail-closed
# pre-mark covers already-tracked records before the drift reads) and
# sets true only after the legacy file was actually removed and its
# absence verified (manifest_set_removed_flag). So false is the
# explicit in-progress/uncertain state, and presence disambiguates it
# at rollback: present -> preserve untouched + release (last owner
# drops); absent + shared -> release only (last owner reconciles);
# absent + last owner -> fall through to the normal scope/confinement/
# missing-file machinery (was_existing=false drops, a confined backup
# is restored then dropped, a missing/escaping backup is rc=1 with the
# record KEPT — never silently discarded). That reconciliation is what
# makes a crash or failed mark-true between the rm and its commit
# recoverable instead of orphaning the backup. A non-bool value is a
# per-record failure (record kept).
# Writer validation is scoped by writer: manifest_add_entry (file
# records) validates the user against ^[a-z_][a-z0-9_-]*$ (root
# matches) AND that the target really is inside the EFFECTIVE user's
# resolved home — force-refresh with a non-empty user re-scopes to the
# incoming user, otherwise an existing record's user wins (first-wins)
# over a differing incoming user — aborting loudly otherwise. Its
# dry-run performs the same effective-user check (when the manifest is
# loadable enough to determine the effective user), warns that a real
# run would abort and returns non-zero if it would fail. The
# service/group writers (manifest_add_service/manifest_add_group)
# validate user-field format only; they have no file target, so no
# target-scope check applies. A malformed records[].user value is
# validated by every writer/reader that consults records (corrupt-
# abort, except rollback which isolates it per-record) and by the
# dry-run validator (INDETERMINATE/warning); a malformed
# groups[].user value is likewise corrupt-abort in every
# group-touching writer (manifest_add_group, manifest_add_service,
# manifest_add_entry and remove_group_membership — the latter both
# before its gpasswd mutation and in its cleanup writer).
# Readers normalise "user": "" to
# absent/system, but round-trip writers may preserve a pre-existing
# "" on an existing record; writers must omit the key entirely when
# creating a record instead of writing an empty value.
# Backup-path confinement: recorded backup paths must lie in the
# backup base: regular files by strict realpath; a final-component
# symlink by its parent-resolved location (restore recreates the
# link, never reads through it). The no-recorded-path glob fallback
# in find_backup escapes the target suffix and realpath-checks every
# match against that base; an escape
# is a per-record rollback failure, never a restore from outside the
# backup base. Test sandboxes may add
# a <root>/home/<user>/ (or /root/) tree via
# CROS_ENABLEMENT_ALLOWED_PREFIXES as a scope hatch; that env var is a
# trusted-environment-only test hatch (production defaults add none),
# so a hostile environment can widen scope exactly like BACKUP_DIR /
# MANIFEST_DIR already can — never set it from untrusted input.

_backup_path_is_confined() {
    # $1=candidate path; returns 0 only if realpath($1) lies strictly
    # under realpath($BACKUP_BASE_DIR). Fails closed (rc 1) on empty
    # inputs or a missing python3, so an rm -rf guarded by this check
    # never runs on an unverified path.
    [ -n "${BACKUP_BASE_DIR:-}" ] && [ -n "${1:-}" ] || return 1
    command -v python3 > /dev/null 2>&1 || return 1
    python3 -c '
import os, sys
base = os.path.realpath(sys.argv[1])
cand = os.path.realpath(sys.argv[2])
prefix = "/" if base == "/" else base.rstrip("/") + "/"
sys.exit(0 if base != "/" and cand != base and cand.startswith(prefix) else 1)
' "$BACKUP_BASE_DIR" "$1" 2> /dev/null
}

_backup_path_is_deletable() {
    # $1=candidate path; deletion confinement for a backup THIS call
    # just created (orphan/partial cleanup only — the pre-creation
    # write check in backup_file stays strict via
    # _backup_path_is_confined). A final-component symlink (cp -a
    # preserves the original link, which may point outside the base)
    # is confined by its parent-resolved LOCATION strictly under the
    # base — the same rule as rollback confinement for a recorded
    # symlink backup, and safe to delete with rm -f, which unlinks
    # the link itself and never its target. Everything else requires
    # the strict full realpath strictly under the base. The candidate
    # is normalised first (trailing slashes stripped, except root):
    # islink("link/") is False on Linux, so an unstripped trailing
    # slash would take the strict branch and resolve through the
    # link to its target instead of confining by parent location.
    # Fails closed.
    [ -n "${BACKUP_BASE_DIR:-}" ] && [ -n "${1:-}" ] || return 1
    command -v python3 > /dev/null 2>&1 || return 1
    sudo python3 -c '
import os, sys
base = os.path.realpath(sys.argv[1])
cand_path = sys.argv[2]
cand_path = cand_path.rstrip("/") or "/"
if os.path.islink(cand_path) and os.path.basename(cand_path) not in (".", "..", ""):
    cand = os.path.join(os.path.realpath(os.path.dirname(cand_path) or "."), os.path.basename(cand_path))
else:
    cand = os.path.realpath(cand_path)
prefix = "/" if base == "/" else base.rstrip("/") + "/"
sys.exit(0 if base != "/" and cand != base and cand.startswith(prefix) else 1)
' "$BACKUP_BASE_DIR" "$1" 2> /dev/null
}

# Shared Python manifest helpers, embedded in every reader/writer below so
# all entry points classify the path and validate the schema identically.
# read -d '' stores the here-doc verbatim and returns nonzero at EOF only.
read -r -d '' _MANIFEST_PY_HELPERS << 'PY' || true
import copy, json, os, stat, sys, tempfile, re, pwd, fnmatch, shutil

def valid_user(user):
    return isinstance(user, str) and (not user or re.fullmatch(r"[a-z_][a-z0-9_-]*", user))

def validate_users(data, mp, code, groups=False):
    for key in (("records", "groups") if groups else ("records",)):
        for entry in data.get(key, []):
            if isinstance(entry, dict) and not valid_user(entry.get("user", "")):
                field = "user" if key == "records" else "groups[].user"
                print(f'Error: corrupt install manifest {mp}: "{field}" is not a valid username', file=sys.stderr)
                sys.exit(code)


def manifest_state(mp):
    # Classify the path WITHOUT opening it: opening a FIFO would block
    # forever and a directory is not a manifest. A path that lexists but
    # cannot be resolved (broken symlink) is corrupt, never absent.
    try:
        st = os.stat(mp)
    except FileNotFoundError:
        return ("corrupt" if os.path.lexists(mp) else "absent"), ""
    except OSError as e:
        return "unreadable", str(e)
    if not stat.S_ISREG(st.st_mode):
        return "corrupt", f"{mp} is not a regular file"
    return "ok", ""

def load_manifest(mp):
    # Full structural validation shared by every reader and writer:
    # top-level object; records/services/groups must be lists when present
    # (missing lists are legacy-compatible empty lists). Returns
    # (data, kind, detail) with kind one of ok/absent/unreadable/corrupt.
    state, detail = manifest_state(mp)
    if state == "absent":
        return None, "absent", ""
    if state != "ok":
        return None, state, detail
    try:
        with open(mp) as f:
            data = json.load(f)
    except PermissionError as e:
        return None, "unreadable", str(e)
    except OSError as e:
        return None, "unreadable", str(e)
    except Exception as e:
        return None, "corrupt", str(e)
    if not isinstance(data, dict):
        return None, "corrupt", "top level is not a JSON object"
    for key in ("records", "services", "groups"):
        if not isinstance(data.get(key, []), list):
            return None, "corrupt", f'"{key}" is not a list'
    return data, "ok", ""

def _diag_suffix(mp):
    # Diagnostic copy of a corrupt manifest (pre-#54 M1 behavior, kept):
    # the original bytes are never modified, and a copy is written next
    # to the manifest when that is possible. Only a regular file is
    # copied: opening a FIFO would block and a directory cannot be read.
    # The returned suffix keeps the corrupt report honest about whether
    # a copy exists. Dry-run never writes a copy (mirroring the dry-run
    # preview paths, which mutate nothing): callers pass DRY_RUN through
    # the environment (manifest_python and the sudo writer call sites).
    if os.environ.get("DRY_RUN") == "1":
        return "; no diagnostic copy written (dry-run)"
    try:
        if not stat.S_ISREG(os.stat(mp).st_mode):
            return "; no diagnostic copy could be written"
        fd, diag = tempfile.mkstemp(prefix=os.path.basename(mp) + ".corrupt.",
                                    dir=os.path.dirname(mp) or ".")
        try:
            with os.fdopen(fd, "wb") as dst, open(mp, "rb") as src:
                shutil.copyfileobj(src, dst)
        except OSError:
            os.unlink(diag)
            raise
        # Best-effort durability for the copy and its directory entry:
        # a failed fsync here must not turn an existing copy into a
        # dishonest "no diagnostic copy" report.
        try:
            _fd = os.open(diag, os.O_RDONLY)
            try:
                os.fsync(_fd)
            finally:
                os.close(_fd)
        except OSError:
            pass
        try:
            _dfd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY)
            try:
                os.fsync(_dfd)
            finally:
                os.close(_dfd)
        except OSError:
            pass
        return "; diagnostic copy written to " + diag
    except Exception:
        return "; no diagnostic copy could be written"

def load_or_exit(mp):
    # Reader protocol: 0/1 are handled by the caller, 2 = corrupt
    # (reported here), 3 = unreadable (silent: the bash wrapper retries
    # via sudo -n and reports the permission problem only if that fails).
    data, kind, detail = load_manifest(mp)
    if kind == "ok":
        return data
    if kind == "absent":
        sys.exit(1)
    if kind == "unreadable":
        sys.exit(3)
    print(f"Error: corrupt install manifest {mp}: {detail}" + _diag_suffix(mp), file=sys.stderr)
    sys.exit(2)

def reject_non_object_records(data, mp, code):
    validate_users(data, mp, code)
    # Global non-object record rejection: a non-object entry anywhere in
    # "records" makes the manifest untrustworthy for readers/writers. Kept
    # out of load_manifest so rollback can still isolate per-record
    # failures and process valid siblings.
    for rec in data.get("records", []):
        if not isinstance(rec, dict):
            print(f'Error: corrupt install manifest {mp}: "records" entry is not a JSON object', file=sys.stderr)
            sys.exit(code)

# Lock the stable parent directory because atomic replace changes the file
# inode. Each writer runs in a dedicated Python process; keep lock fds in
# _LOCK_FDS until exit, including across rollback side effects and both
# saves. The standalone graphics writers use the same lock and timeout.
# The 5s timeout is fail-closed (writers rc1, probes rc2): retry only
# after the holder finishes -- a long rollback keeps this lock for its
# whole snapshot->final-save transaction, so never split that under
# separate locks. Group removal does gpasswd -d before manifest lock
# bookkeeping; a crash in between retries via stale-record cleanup.
# Requires a local filesystem and a trusted manifest directory: os.open
# follows a symlinked parent with no inode revalidation (known boundary).
_LOCK_FDS = []

def lock_manifest(mp, *, allow_missing_parent=False, probe=False):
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
                    print(f"Error: timed out waiting for manifest lock on {mp}", file=sys.stderr)
                    sys.exit(2 if probe else 1)
                time.sleep(min(0.05, left))
    except OSError as exc:
        if allow_missing_parent and isinstance(exc, FileNotFoundError):
            return False
        if probe and isinstance(exc, PermissionError):
            sys.exit(3)  # manifest_python retries via sudo -n
        print(f"Error: cannot acquire manifest lock on {mp}: {exc}", file=sys.stderr)
        sys.exit(2 if probe else 1)

def load_for_first_wins_probe(mp, mode):
    # Commit callers can return success from this snapshot without ever
    # entering a writer. Wait out any rollback before trusting a baseline.
    if mode == "commit" and not lock_manifest(mp, allow_missing_parent=True, probe=True):
        sys.exit(1)
    return load_or_exit(mp)

def load_for_write_or_exit(mp, *, capture=False, allow_missing_parent=False):
    if not capture and not lock_manifest(mp, allow_missing_parent=allow_missing_parent):
        # Only noncreating operations may take this path. Never re-read an
        # unlocked manifest if another installer creates its parent meanwhile.
        return None
    # Writers must never open (let alone replace) a non-regular path: a
    # FIFO would hang and a directory would fail halfway through a write.
    # Only the container and global record object shape are validated here:
    # unrelated malformed dict entries are deliberately preserved (rollback
    # reports them), never dropped by a writer that did not set out to
    # change them. A writer targeting a matching malformed entry refuses
    # instead of replacing it.
    data, kind, detail = load_manifest(mp)
    if kind == "ok":
        reject_non_object_records(data, mp, 1)
        validate_users(data, mp, 1, groups=True)
        return data
    if kind == "absent":
        return {"version": "2.0", "records": [], "services": [], "groups": []}
    if kind == "unreadable":
        print(f"Error: unreadable install manifest {mp}: {detail}", file=sys.stderr)
    else:
        print(f"Error: corrupt install manifest {mp}: {detail}" + _diag_suffix(mp), file=sys.stderr)
    sys.exit(1)

def save_or_exit(mp, data):
    # Atomic write with errors reported instead of an uncaught traceback.
    # Use a uniquely named mkstemp temp in the manifest directory so
    # concurrent writers cannot clobber a shared ".tmp" path, and always
    # remove it on failure. Preserve the manifest's mode/ownership on the
    # temp file (fresh manifests are 0644): otherwise every write turns a
    # root-owned 0600 manifest into the umask default (or 0600 from
    # mkstemp).
    tmp = None
    fd = None
    try:
        try:
            st = os.stat(mp)
        except OSError:
            st = None
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(mp) or ".",
                                   prefix=".install-manifest-")
        if st is not None:
            try:
                os.fchown(fd, st.st_uid, st.st_gid)
            except OSError:
                pass
            os.fchmod(fd, stat.S_IMODE(st.st_mode))
        else:
            os.fchmod(fd, 0o644)
        f = os.fdopen(fd, "w")
        fd = None
        with f:
            json.dump(data, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, mp)
        # Best-effort directory fsync (durability of the rename itself):
        # filesystems without directory fsync must not fail a completed
        # write, so errors here are ignored (the file fsync above is the
        # hard failure).
        try:
            dir_fd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
        tmp = None
    except Exception as e:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp is not None:
            try:
                os.remove(tmp)
            except OSError:
                pass
        print(f"Error: cannot write install manifest {mp}: {e}", file=sys.stderr)
        sys.exit(1)

def valid_components(comps):
    # Optional owner list: an empty list is legacy-readable (callers fall
    # back to "component"), and every owner must be a non-empty string.
    # Shape only: owner strings are deliberately not path-checked here
    # (preview isolates unusable names), and duplicate owners are tolerated.
    return isinstance(comps, list) and all(isinstance(c, str) and c for c in comps)

def components_problem(rec):
    # None | "shape" | "mismatch". A non-empty components owner list must
    # start with the legacy component field; absent/empty lists remain
    # legacy-compatible fallbacks.
    if not isinstance(rec, dict) or "components" not in rec:
        return None
    comps = rec["components"]
    if not valid_components(comps):
        return "shape"
    if comps:
        comp = rec.get("component")
        if not (isinstance(comp, str) and comp and comps[0] == comp):
            return "mismatch"
    return None

def components_problem_message(problem):
    if problem == "shape":
        return "components is not a list of non-empty strings"
    if problem == "mismatch":
        return "components first owner does not match legacy component"
    return ""

def components_owners(entry):
    # Shared evidence owner extraction for preview and real rollback:
    # trust a non-empty valid components list only when its first owner
    # matches the legacy component; otherwise fall back to legacy component.
    if not isinstance(entry, dict):
        return []
    if components_problem(entry) is None and entry.get("components"):
        owners = []
        for c in entry["components"]:
            if c not in owners:
                owners.append(c)
        return owners
    comp = entry.get("component")
    return [comp] if isinstance(comp, str) and comp else []

def rollback_owners(rec, target_comp):
    # Called after validating the legacy component. A malformed owner
    # list is attributable only to the legacy component or "all".
    problem = components_problem(rec)
    owners = components_owners(rec)
    attributed = target_comp == "all" or target_comp in owners
    return owners, attributed, components_problem_message(problem) if problem else None

def rollback_release_plan(data, target_comp, shared_wp_target, shared_modprobe_target):
    # Freeze canonical aliases and evidence once for preview or execution.
    pairs = {}
    for path, pair in (
            (shared_wp_target, ("audio", "power")),
            (shared_modprobe_target, ("power", "graphics"))):
        if path:
            key = _target_key_safe(path)
            if key is not None:
                pairs[key] = pair

    # Snapshot the entry lists before the services-first pass below mutates
    # data["services"], so evidence reflects the manifest as rollback found
    # it.
    evidence_records = list(data.get("records", []))
    evidence_services = list(data.get("services", []))
    evidence_groups = list(data.get("groups", []))

    def counterpart_evidence(counterpart, exclude_rec):
        # Return a short basis string if counterpart owns any manifest entry
        # other than exclude_rec (the shared record being rolled back), else
        # None. Records are checked first, then services, then groups.
        # Service entries whose legacy "component" is the requesting
        # component are skipped: services are restored/dropped by that
        # "component" field alone in this run, so such an entry (even if a
        # "components" list on it names the counterpart) would be removed
        # by the service pass for the requesting component and cannot support
        # keeping the shared file for the counterpart. Records/groups are
        # not selected that way, so they are not skipped.
        for entry in evidence_records:
            if entry is exclude_rec:
                continue
            if counterpart in components_owners(entry):
                entry_target = entry.get("target")
                return f"record {entry_target!r} owned by {counterpart}"
        for entry in evidence_services:
            if entry is exclude_rec:
                continue
            if isinstance(entry, dict) and entry.get("component") == target_comp:
                continue
            if counterpart in components_owners(entry):
                service_name = entry.get("name")
                return f"service {service_name!r} owned by {counterpart}"
        for entry in evidence_groups:
            if entry is exclude_rec:
                continue
            if counterpart in components_owners(entry):
                group_name = entry.get("group")
                group_user = entry.get("user")
                return f"group {group_name!r} user {group_user!r} owned by {counterpart}"
        return None

    def release_owners(rec, target, owners):
        # Both callers reject duplicates, quarantined records and drift
        # first. Never union owners across duplicate targets. A legacy
        # singleton (components absent or []) belongs only to its recorded
        # owner. Rolling back the counterpart first leaves this record and
        # file alone, even if that rollback consumes its own evidence.
        # Only a recorded-owner rollback infers a surviving co-owner from
        # other entries. Installer reruns can register ownership explicitly.
        if target_comp == "all":
            return owners, [], None, None
        pair = pairs.get(_target_key_safe(target))
        if (pair and target_comp == rec["component"] and target_comp in pair
                and ("components" not in rec or rec["components"] == [])):
            counterpart = pair[1] if target_comp == pair[0] else pair[0]
            evidence = counterpart_evidence(counterpart, rec)
            if evidence is not None:
                return [target_comp, counterpart], [counterpart], counterpart, evidence
        return owners, [owner for owner in owners if owner != target_comp], None, None

    return release_owners

def validate_records_components_global(data, mp, code):
    validate_users(data, mp, code, groups=True)
    # Service/group writers and the group-record remover have no single
    # file target to scope record validation to, so any non-object record
    # or invalid "components" owner list anywhere aborts byte-preserving.
    # Invalid includes both shape errors and a non-empty list whose first
    # owner contradicts the legacy component field. Container and
    # non-object shape are also checked by load_for_write_or_exit;
    # unrelated malformed dict fields other than "components" remain
    # deliberately preserved.
    for rec in data.get("records", []):
        if not isinstance(rec, dict):
            print(f'Error: corrupt install manifest {mp}: "records" entry is not a JSON object', file=sys.stderr)
            sys.exit(code)
        problem = components_problem(rec)
        if problem == "shape":
            print(f'Error: corrupt install manifest {mp}: "components" is not a list of non-empty strings', file=sys.stderr)
            sys.exit(code)
        if problem == "mismatch":
            print(f'Error: corrupt install manifest {mp}: components first owner does not match legacy component', file=sys.stderr)
            sys.exit(code)

def valid_record(rec):
    # Strict record typing: flags must be REAL JSON booleans. A missing
    # was_existing is corrupt/legacy-unknown, never inferred as False.
    if not (isinstance(rec, dict)
            and isinstance(rec.get("target"), str) and bool(rec["target"])
            and isinstance(rec.get("component"), str) and bool(rec["component"])
            and valid_user(rec.get("user", ""))
            and isinstance(rec.get("deploy_pending", False), bool)
            and isinstance(rec.get("removed", True), bool)
            and isinstance(rec.get("was_existing"), bool)
            # "backup_path": null is rejected deliberately: no writer emits
            # it, and a present-but-null path must not silently mean "none".
            and ("backup_path" not in rec or isinstance(rec["backup_path"], str))):
        return False
    # Optional "components" owner list: when present it must be a list of
    # non-empty strings (empty list allowed for legacy fallback) and, when
    # non-empty, its first owner must match the legacy component field.
    # Absent is fine; unknown keys stay accepted.
    if components_problem(rec) is not None:
        return False
    # A quarantined record (written by rollback when a duplicate/drift
    # refusal persisted "_rollback_quarantine") is invalid for every
    # reader/writer until a human repairs the manifest and removes the
    # marker. Presence of the key at all - regardless of the value's
    # shape - quarantines: simplest deterministic rule, no shape to forge
    # past. This makes validate_entries, manifest_has_target,
    # manifest_recorded_backup and manifest_add_entry's matching check
    # all refuse it (rc2 / refuse), and the EC preflight block.
    if "_rollback_quarantine" in rec:
        return False
    # Paths that cannot be used as filesystem paths at all (embedded NUL,
    # any lone surrogate, or characters os.fsencode cannot encode) are
    # malformed, not merely uncanonicalizable: other control characters
    # (e.g. LF) remain usable and are accepted.
    if _path_unusable(rec["target"]) or (isinstance(rec.get("backup_path"), str) and _path_unusable(rec["backup_path"])):
        return False
    # A persisted canonical baseline ("_canonical_key", written by rollback
    # before any mutation so a later run still recognizes the original
    # referent after an ancestor flip): when present it must be a usable
    # non-empty path string, or the record is malformed. Absent is the
    # legacy shape and is fine; structural validity never requires the
    # baseline to equal the live key (drift is the rollback call, not the
    # readers call).
    if "_canonical_key" in rec:
        _baseline = rec["_canonical_key"]
        if not isinstance(_baseline, str) or not _baseline or _path_unusable(_baseline):
            return False
    # A created file has no original to restore: was_existing false with a
    # non-empty backup_path is contradictory (rollback would delete the
    # target and ignore the real backup). false+"" and false+missing are
    # valid because writers emit "" for created files.
    if rec["was_existing"] is False and rec.get("backup_path"):
        return False
    return True


def service_scope(svc):
    # Keep malformed scopes hashable during tolerant duplicate scans.
    user = svc.get("user", "")
    return user if isinstance(user, str) else ""

def ec_battery_service(svc):
    return (isinstance(svc, dict) and svc.get("component") == "ec"
            and svc.get("name") == "c640-battery-limit.service" and not svc.get("user"))

def ec_battery_targets(default_file, control, lib_dir, ectool):
    # The unit reads the default and runs the controller for start/stop.
    # The controller in turn sources two libraries and can use ectool.
    return [default_file or "/etc/default/c640-battery-limit",
            control or "/usr/local/bin/c640-ec-control",
            os.path.join(lib_dir or "/usr/local/lib/c640-ec", "logger.sh"),
            os.path.join(lib_dir or "/usr/local/lib/c640-ec", "syscheck.sh"),
            ectool or "/usr/local/bin/ectool"]

def service_metadata_problem(svc):
    if "unit_file_state" in svc and not isinstance(svc["unit_file_state"], str):
        return "invalid unit_file_state"
    if svc.get("unit_file_state") in ("enabled", "enabled-runtime", "disabled", "not-found"):
        if (svc["unit_file_state"] in ("enabled", "enabled-runtime")) != svc.get("was_enabled"):
            return "unit_file_state disagrees with the baseline"
    if "user" in svc and (not svc["user"] or not valid_user(svc["user"])):
        return "user is not a valid username"
    if not isinstance(svc.get("state_unknown", False), bool):
        return "state_unknown is not a bool"
    if not isinstance(svc.get("deploy_pending", False), bool):
        return "deploy_pending is not a bool"
    if svc.get("rollback_phase", "needs_reload") != "needs_reload":
        return "invalid rollback_phase"
    if "enabled_state" in svc and (svc["enabled_state"] not in ("disabled", "enabled")
            or (svc["enabled_state"] == "enabled") != svc.get("was_enabled")):
        return "enabled_state disagrees with the baseline"
    deps = svc.get("required_targets", [])
    if not isinstance(deps, list) or any(
            not isinstance(t, str) or not t.startswith("/") or _path_unusable(t)
            or any(ord(c) < 32 or ord(c) == 127 for c in t) for t in deps):
        return "invalid required_targets"
    if svc.get("user") and (not isinstance(svc.get("name"), str)
            or not re.fullmatch(r"[A-Za-z0-9_.@:-]+", svc["name"])
            or svc["name"].startswith("-") or svc["name"] in (".", "..")):
        return "invalid user service name"
    return None

def checked_service(data, name, comp, user):
    matches = [s for s in data.get("services", []) if isinstance(s, dict)
               and s.get("name") == name and s.get("component") == comp
               and (service_scope(s) == user or service_metadata_problem(s))]
    if len(matches) > 1 or any(not valid_service(s) for s in matches):
        print(f"Error: malformed or duplicate service record for {name} ({comp}, user {user!r})", file=sys.stderr)
        sys.exit(1)
    return matches[0] if matches else None

def valid_service(svc):
    if not (isinstance(svc, dict)
            and isinstance(svc.get("name"), str) and bool(svc["name"])
            # mirror valid_group: a service without an attributable
            # component must never be acted on
            and isinstance(svc.get("component"), str) and bool(svc["component"])
            and isinstance(svc.get("was_enabled"), bool)
            and isinstance(svc.get("was_active"), bool)):
        return False
    # Name/component strings carrying NUL or lone surrogates are unusable
    # (the _path_unusable rule, applied to names): systemctl/log output
    # cannot carry them end-to-end, so the record is malformed.
    if service_metadata_problem(svc):
        return False
    return not (_path_unusable(svc["name"]) or _path_unusable(svc["component"]))

def valid_group(grp):
    if not (isinstance(grp, dict)
            and isinstance(grp.get("group"), str) and bool(grp["group"])
            and valid_user(grp.get("user")) and bool(grp["user"])
            and isinstance(grp.get("component"), str) and bool(grp["component"])
            and isinstance(grp.get("was_member"), bool)):
        return False
    return not (_path_unusable(grp["group"]) or _path_unusable(grp["user"])
                or _path_unusable(grp["component"]))

def _dup_keys(entries, keyfn):
    # Keys occurring more than once. Entries whose keyfn returns None are
    # skipped (tolerant extraction for malformed entries, whose own
    # per-entry validation reports them); a single record counts once no
    # matter how many extra fields it carries.
    seen = set()
    dups = set()
    for entry in entries:
        key = keyfn(entry)
        if key is None:
            continue
        if key in seen:
            dups.add(key)
        else:
            seen.add(key)
    return dups

def _target_key(t):
    # Canonical dup/match key for a target: resolve only the PARENT, then
    # append the final component verbatim, so alias spellings of one file
    # (/./, //, /../, trailing slash, symlinked parent dir) share a key
    # while distinct final-component symlinks sharing a referent keep
    # distinct keys (the link path itself is the key, never followed).
    s = t.rstrip("/") or "/"
    if s == "/":
        return "/"
    base = os.path.basename(s)
    if base in (".", ".."):
        return os.path.realpath(s)
    return os.path.normpath(os.path.join(os.path.realpath(os.path.dirname(s) or "."), base))

def _path_unusable(p):
    # A path is unusable when it contains an embedded NUL, any lone
    # surrogate codepoint (U+D800-U+DFFF), or cannot be encoded by the
    # filesystem encoding. Surrogateescape bytes (\udc80-\udcff) fsencode
    # fine in isolation but are not usable end-to-end: printing them to
    # stdout/logs raises UnicodeEncodeError under strict UTF-8, and the
    # remaining lone surrogates cannot even encode. Other C0/DEL controls
    # (e.g. LF) stay usable. Callers pass only strings (validated first).
    if "\x00" in p:
        return True
    if any(0xD800 <= ord(c) <= 0xDFFF for c in p):
        return True
    try:
        os.fsencode(p)
    except (UnicodeEncodeError, ValueError):
        return True
    return False

def _target_key_safe(t):
    # Tolerant _target_key: a single uncanonicalizable target must never
    # abort a whole-manifest scan/reader/writer as a traceback; callers
    # skip None keys or refuse an explicit None query key, and per-entry
    # validation reports the bad record itself.
    try:
        return _target_key(t)
    except Exception:
        return None

def _lexical_key(s):
    # Purely lexical normalization of a usable non-empty path string
    # (callers guard): preserves ".." segments verbatim, collapses
    # leading/internal empty segments (so "///" and "//" become "/"),
    # drops "." segments, and strips any trailing slash via the
    # empty-segment drop. Never touches the filesystem.
    absolute = s.startswith("/")
    parts = [seg for seg in s.split("/") if seg not in ("", ".")]
    joined = "/".join(parts)
    return ("/" + joined if joined else "/") if absolute else (joined or ".")

def _baseline_key(rec):
    # Lexically normalized usable "_canonical_key" baseline of a
    # record, or None when the baseline is absent or not a usable
    # non-empty string. A present-but-invalid baseline is malformed
    # per valid_record (callers check that first for matching
    # records); this helper only supplies the union/drift comparisons
    # for usable baselines, mirroring rollback's effective-key rule.
    # The stored baseline is an immutable identity captured before
    # mutation: it is read lexically and its ancestors are NEVER
    # re-resolved against the live filesystem (realpath), so a later
    # ancestor flip (a real dir restored as a symlink elsewhere)
    # cannot silently remap it to the new referent. Minted (writer)
    # and filled (rollback protective write) baselines are canonical
    # keys from _target_key_safe, which are fixed points of this
    # lexical normalization, so they read back unchanged. For any
    # usable baseline this never returns None (relative/".." baselines
    # return a lexical string, which then drift-refuses against the
    # absolute live keys, fail-closed).
    if not isinstance(rec, dict) or "_canonical_key" not in rec:
        return None
    baseline = rec["_canonical_key"]
    if not isinstance(baseline, str) or not baseline or _path_unusable(baseline):
        return None
    return _lexical_key(baseline)

def _selected_for_baseline(rec, requested):
    # Owner-aware selection for the protective baseline freeze: a valid
    # non-empty "components" list whose first owner matches the legacy
    # component wins; otherwise (absent, empty, malformed, or contradictory
    # owner fields) fall back to the legacy "component" field. Invalid
    # lists still match via the legacy component so the protective baseline
    # behavior is preserved for attributed records.
    if not isinstance(rec, dict):
        return False
    comp = rec.get("component")
    comp_ok = isinstance(comp, str) and bool(comp)
    if requested == "all":
        return comp_ok
    if "components" in rec:
        comps = rec["components"]
        if (isinstance(comps, list)
                and all(isinstance(c, str) and c for c in comps)
                and comps
                and comp_ok and comps[0] == comp):
            return requested in comps
    return comp_ok and comp == requested

def _record_matches_key(rec, query_key):
    # Union discovery for readers/writers: a record matches a query key
    # when its live target canonicalizes to the key OR its usable
    # persisted baseline, read lexically (never re-resolved), equals
    # the key. Lexical-baseline matching is what lets a post-flip query
    # by the original spelling still discover (and refuse, via the
    # drift check) the drifted record instead of reporting the target
    # untracked and continuing, while a query by the flipped referent
    # still matches via the live arm and likewise drift-refuses.
    # Records without a usable baseline match exactly as before (live
    # key only).
    if not isinstance(rec, dict):
        return False
    target = rec.get("target")
    if isinstance(target, str) and _target_key_safe(target) == query_key:
        return True
    baseline_key = _baseline_key(rec)
    return baseline_key is not None and baseline_key == query_key

def _record_drifted(rec):
    # True when a usable baseline is present and the live target key no
    # longer equals the baseline read lexically via _baseline_key
    # (never re-resolved, so an ancestor flip cannot make both sides
    # converge on the new referent and hide the drift): the record's
    # referent flipped after the baseline was persisted.
    # Absent/unusable baselines are not drift (unusable is malformed,
    # handled by valid_record; absent is the legacy shape).
    baseline_key = _baseline_key(rec)
    if baseline_key is None:
        return False
    target = rec.get("target")
    live_key = _target_key_safe(target) if isinstance(target, str) else None
    return live_key != baseline_key

def validate_entries(data):
    # Strict entry validation shared by the whole-manifest preflight and the
    # group removal reader. Raises ValueError naming the first bad entry.
    # Keys: a file record is keyed by target alone (writers dedup by target
    # regardless of component), a service by (component, name, user), a group by
    # (component, group, user). Two individually valid records with the
    # same key are corrupt in combination: they may claim contradictory
    # originals for the same target/service/group.
    for rec in data.get("records", []):
        if not valid_record(rec):
            raise ValueError(f"malformed record: {rec!r}")
    for svc in data.get("services", []):
        if not valid_service(svc):
            raise ValueError(f"malformed service record: {svc!r}")
    for grp in data.get("groups", []):
        if not valid_group(grp):
            raise ValueError(f"malformed group record: {grp!r}")
    # The keyfns are deliberately tolerant (None for a non-dict entry or a
    # key field that is not a non-empty string, skipped by _dup_keys),
    # mirroring rollback's counters: the per-entry loops above raise
    # first today, but that ordering is belt-and-braces, not load-bearing
    # - a future reorder must not turn a malformed entry into a KeyError
    # traceback instead of the named ValueError.
    dup_targets = _dup_keys(
        data.get("records", []),
        lambda r: _target_key_safe(r["target"]) if isinstance(r, dict)
        and isinstance(r.get("target"), str) and r["target"] else None)
    if dup_targets:
        raise ValueError(f"duplicate record for target {sorted(dup_targets)[0]!r}")
    # Baseline duplicate pass: two records whose usable persisted
    # "_canonical_key" baselines, read lexically via _baseline_key
    # (never re-resolved against the live filesystem), normalize to
    # the same key claim the same pre-flip referent even when their
    # live targets now resolve apart (an ancestor flipped between
    # runs), so they are corrupt in combination exactly like a live
    # duplicate. The per-entry loop above already rejected
    # present-but-invalid baselines, so only usable string baselines
    # reach this pass; records without a baseline are skipped and
    # baseline-absent manifests are unchanged.
    # A single drifted record (baseline != live) still validates: drift
    # is structural, and refusing it is rollback's/readers' call.
    # Cross-union: a usable baseline also collides with the LIVE key
    # of any OTHER record (a baseless live record claiming the same
    # referent the baselined record was minted for), so those pairs
    # are duplicates too. A single record whose own live key equals
    # its baseline counts once and never self-collides.
    records = data.get("records", [])
    live_keys = [
        _target_key_safe(r["target"]) if isinstance(r, dict)
        and isinstance(r.get("target"), str) and r["target"] else None
        for r in records]
    baseline_keys = [_baseline_key(rec) for rec in records]
    dup_baselines = _dup_keys(baseline_keys, lambda k: k)
    for i, baseline_key in enumerate(baseline_keys):
        if baseline_key is None:
            continue
        if any(j != i and live_key == baseline_key
               for j, live_key in enumerate(live_keys)):
            dup_baselines.add(baseline_key)
    if dup_baselines:
        raise ValueError(f"duplicate record for target {sorted(dup_baselines)[0]!r} (duplicate _canonical_key baseline)")
    dup_services = _dup_keys(
        data.get("services", []),
        lambda s: (s["component"], s["name"], service_scope(s)) if isinstance(s, dict)
        and isinstance(s.get("component"), str) and s["component"]
        and isinstance(s.get("name"), str) and s["name"] else None)
    if dup_services:
        dup_comp, dup_name, _ = sorted(dup_services)[0]
        raise ValueError(f"duplicate service record for component {dup_comp!r} name {dup_name!r}")
    dup_groups = _dup_keys(
        data.get("groups", []),
        lambda g: (g["component"], g["group"], g["user"]) if isinstance(g, dict)
        and isinstance(g.get("component"), str) and g["component"]
        and isinstance(g.get("group"), str) and g["group"]
        and isinstance(g.get("user"), str) and g["user"] else None)
    if dup_groups:
        dup_comp, dup_group, dup_user = sorted(dup_groups)[0]
        raise ValueError(f"duplicate group record for component {dup_comp!r} group {dup_group!r} user {dup_user!r}")


def checked_target(data, mp, target, code):
    # User-scope and removal transactions must agree with the strict
    # canonical readers, including alias matches and immutable baselines.
    reject_non_object_records(data, mp, code)
    key = _target_key_safe(target)
    if key is None or _path_unusable(target):
        print(f"Error: target path unusable (invalid or unencodable path): {target!r}", file=sys.stderr)
        sys.exit(code)
    matches = [r for r in data.get("records", []) if _record_matches_key(r, key)]
    if len(matches) > 1 or any(not valid_record(r) or _record_drifted(r) for r in matches):
        print(f"Error: corrupt install manifest {mp}: ambiguous, malformed or drifted record for {target!r}", file=sys.stderr)
        sys.exit(code)
    return matches[0] if matches else None

def _is_glob_pattern(p):
    # Glob-ness is decided ONCE, at construction, for entries sourced
    # from the allowed-prefixes string (env/defaults): an entry
    # containing * ? [ there is an intended pattern. Prefixes
    # constructed from a pw_dir/fallback/root home are literals and
    # are stored with is_glob=False below, so a bracket in a real
    # home path (e.g. /tmp/al[ice]/home/alice/) is never fnmatched.
    return any(c in p for c in "*?[")

# A missing account historically permits the conventional home scope for
# standalone files. A timeout or malformed response never permits it.
missing_account = object()

def cached_owner(user):
    account = rollback_accounts[user]
    if account is missing_account or account is None:
        raise KeyError(user)
    return account

def lookup_rollback_account(user):
    import subprocess
    try:
        result = subprocess.run(["getent", "passwd", user], stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True, timeout=5)
        if result.returncode == 2 and not result.stdout:
            return missing_account
        lines = result.stdout.splitlines()
        fields = lines[0].split(":") if len(lines) == 1 else []
        if (result.returncode or len(fields) != 7 or fields[0] != user
                or not os.path.isabs(fields[5])):
            return None
        for value in fields[2:4]:
            if not re.fullmatch(r"[0-9]{1,10}", value) or int(value) >= 4294967295:
                return None
        fields[2:4] = map(int, fields[2:4])
        return pwd.struct_passwd(fields)
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None

rollback_accounts = {}

def rollback_file_home(user, target, service_users):
    if user not in rollback_accounts:
        rollback_accounts[user] = lookup_rollback_account(user)
    account = rollback_accounts[user]
    if account is missing_account:
        if user in service_users or "/.config/systemd/user/" in os.path.normpath(target):
            return None
        return ""
    return account.pw_dir if account else None

def user_scope_prefixes(user, resolved_home=None):
    # Single canonical home for a user-scoped record (#48), mirroring
    # the writer check in manifest_add_entry: the pw_dir (realpathd)
    # ONLY, and only when it really is that user home (basename ==
    # user; for root only /root/ itself, never /home/root/). A
    # pw_dir that is a parent/shared dir (e.g. /var/home) does not
    # widen scope to a blanket prefix. Fallback is /home/<user>/
    # (/root/ for root). Test sandboxes may add an allowed prefix
    # that is exactly a fake <root>/home/<user>/ (or /root/) tree via
    # CROS_ENABLEMENT_ALLOWED_PREFIXES (trusted-env-only test hatch);
    # production defaults add none. Hatch entries are realpathd too.
    # Returns (literal_prefixes, hatch_prefixes) as (prefix, is_glob)
    # pairs: homes constructed here (pw_dir/fallback//root) are
    # literals (is_glob=False, matched with plain startswith only,
    # never fnmatch, even if the path contains brackets); hatch
    # entries keep the glob-ness of their allowed-prefixes source
    # entry (is_glob=True only when that source contained * ? [).
    if resolved_home is not None:
        pw_dir = resolved_home
    else:
        try:
            pw_dir = pwd.getpwnam(user).pw_dir
        except KeyError:
            pw_dir = None
    # realpath("") is the CWD, not "no home": an empty pw_dir must take
    # the fallback path, never widen scope to the CWD.
    pw_real = os.path.realpath(pw_dir) if pw_dir else None
    if pw_real and user == "root":
        literals = [("/root/", False)]
    elif pw_real and os.path.basename(pw_real) == user:
        literals = [(pw_real.rstrip("/") + "/", False)]
    elif user == "root":
        literals = [("/root/", False)]
    else:
        literals = [(os.path.realpath("/home/" + user).rstrip("/") + "/", False)]
    hatch = []
    for p in allowed_prefixes:
        if p.endswith(f"/home/{user}/") or (user == "root" and p.endswith("/root/")):
            hatch.append((os.path.realpath(p).rstrip("/") + "/", _is_glob_pattern(p)))
    return literals, hatch

def _matches_user_prefixes(path, literals, hatch):
    for p, is_glob in literals:
        if is_glob:
            if fnmatch.fnmatch(path, p) or fnmatch.fnmatch(path, p.rstrip("/") + "/*"):
                return True
        elif path.startswith(p):
            return True
    for p, is_glob in hatch:
        if is_glob:
            if fnmatch.fnmatch(path, p) or fnmatch.fnmatch(path, p.rstrip("/") + "/*"):
                return True
        elif path.startswith(p):
            return True
    return False


class UnsafeBackupSnapshot(PermissionError):
    pass

def verify_backup_snapshot(base, candidate):
    # Old stores may expose cp -a copies to their original owners.
    # Never change ownership or modes during a read, including preview.
    def refuse(path):
        msg = (f"Unsafe backup snapshot at {path!r}. Verify the original against a trusted copy, "
               "then secure its dedicated root-owned timestamp directory with chmod 0700 "
               "or recover from a trusted backup. See docs/UNINSTALL.md.")
        print(msg, file=sys.stderr)
        raise UnsafeBackupSnapshot(msg)

    base = os.path.normpath(base)
    if (not os.path.isabs(base) or base == "/" or not candidate.startswith(base + "/")
            or os.path.basename(candidate) in ("", ".", "..")):
        refuse(candidate)
    # Use the same administrator model as backup_prepare_store. A reader
    # running as an ordinary user cannot vouch for that user in a root store.
    owner = os.lstat(base).st_uid
    if owner not in (0, os.geteuid()):
        refuse(base)
    trusted = (0, owner)
    cursor = "/"
    for part in base.strip("/").split("/"):
        cursor = os.path.join(cursor, part)
        st = os.lstat(cursor)
        sticky = cursor != base and st.st_mode & stat.S_ISVTX
        if (not stat.S_ISDIR(st.st_mode) or st.st_uid not in trusted
                or (st.st_mode & 0o022 and not sticky)):
            refuse(cursor)

    # Walk the original spelling before normalization. Legacy aliases may
    # backtrack within a timestamp, never out of it or through a symlink.
    parts = candidate[len(base) + 1:].split("/")
    private = False
    depth = 0
    for part in parts[:-1]:
        if part in ("", "."):
            continue
        if part == "..":
            if depth <= 1:
                refuse(candidate)
            cursor = os.path.dirname(cursor)
            depth -= 1
            continue
        depth += 1
        cursor = os.path.join(cursor, part)
        st = os.lstat(cursor)
        if not stat.S_ISDIR(st.st_mode):
            refuse(cursor)
        if not private and (st.st_uid not in trusted or st.st_mode & 0o022):
            refuse(cursor)
        if depth == 1 and not st.st_mode & 0o077:
            private = True
    candidate = os.path.join(cursor, parts[-1])

    # A private timestamp protects the original metadata of the whole
    # tree. For older traversable layouts check every exposed entry,
    # including descendants of a saved directory, without following links.
    stack = [candidate]
    seen = 0
    limit = 100000
    while stack:
        path = stack.pop()
        seen += 1
        if seen > limit:
            print(f"Backup snapshot verification exceeds {limit} entries; secure the timestamp directory or recover manually.", file=sys.stderr)
            refuse(candidate)
        st = os.lstat(path)
        if private or stat.S_ISLNK(st.st_mode):
            continue
        if st.st_uid not in trusted or st.st_mode & 0o022:
            refuse(path)
        if stat.S_ISDIR(st.st_mode):
            with os.scandir(path) as children:
                for child in children:
                    if seen + len(stack) >= limit:
                        print(f"Backup snapshot verification exceeds {limit} entries; secure the timestamp directory or recover manually.", file=sys.stderr)
                        refuse(candidate)
                    stack.append(child.path)
    return candidate

def legacy_backup_candidates(base, target):
    # glob silently treats unsearchable timestamp roots as no matches.
    # Probe each literal candidate so permission errors remain uncertainty.
    import os
    try:
        roots = sorted(os.listdir(base))
    except FileNotFoundError:
        return []
    base_real = os.path.realpath(base)
    for root in roots:
        # Match the historical glob("*") behavior used by real rollback:
        # hidden staging directories are never backup candidates.
        if root.startswith("."):
            continue
        candidate = os.path.join(base, root, target.strip("/"))
        parent, name = os.path.split(candidate)
        # Resolve parents before inspecting the leaf. File rollback may
        # restore a symlink itself, even though mixer replay cannot use it.
        if name in ("", ".", "..") or not os.path.normpath(
                os.path.join(os.path.realpath(parent), name)).startswith(base_real + os.sep):
            print(f"  [FAILED] legacy backup {candidate} is outside the backup directory {base}; skipping it.", file=sys.stderr)
            continue
        try:
            os.lstat(candidate)
        except (FileNotFoundError, NotADirectoryError):
            continue
        try:
            candidate = verify_backup_snapshot(base, candidate)
        except UnsafeBackupSnapshot:
            print("A newer snapshot may exist but cannot substitute for the oldest original.", file=sys.stderr)
            raise
        # All consumers choose the same oldest confined original.
        return [candidate]
    return []

def preserve_audio_override(rec):
    return rec.get("removed") is True and (
        rec.get("preserve_audio_override") is True or "audio" in components_owners(rec))

def validated_ancestors(target, ancestors_arg):
    ancestors_list = None
    if ancestors_arg != "":
        def _ancestors_fail(_why):
            print(f"Error: invalid ancestors metadata for manifest record of {target}: {_why}", file=sys.stderr)
            sys.exit(1)
        try:
            _ancestors_parsed = json.loads(ancestors_arg)
        except Exception as _anc_e:
            _ancestors_fail(f"not valid JSON ({_anc_e})")
        if not isinstance(_ancestors_parsed, list):
            _ancestors_fail("value is not a JSON list")
        ancestors_list = []
        seen = set()
        parent = os.path.normpath(os.path.dirname(target) or "/")
        for _ent in _ancestors_parsed:
            if not isinstance(_ent, dict):
                _ancestors_fail("entry is not a JSON object")
            _apath = _ent.get("path")
            _auid = _ent.get("uid")
            _agid = _ent.get("gid")
            if not isinstance(_apath, str) or not _apath or not _apath.startswith("/") or "\x00" in _apath:
                _ancestors_fail(f"entry path {_apath!r} is not an absolute path string")
            try:
                _apath.encode("utf-8")
            except Exception:
                _ancestors_fail(f"entry path {_apath!r} is not encodable as UTF-8")
            if type(_auid) is not int or not (0 <= _auid <= 2**31 - 1):
                _ancestors_fail(f"entry uid {_auid!r} for {_apath!r} is not an integer in [0, 2^31-1]")
            if type(_agid) is not int or not (0 <= _agid <= 2**31 - 1):
                _ancestors_fail(f"entry gid {_agid!r} for {_apath!r} is not an integer in [0, 2^31-1]")
            if (os.path.normpath(_apath) != _apath or _apath in seen or
                    not (_apath == "/" or parent == _apath or parent.startswith(_apath + "/"))):
                _ancestors_fail(f"not a unique, normalized ancestor: {_apath!r}")
            seen.add(_apath)
            _new_ent = {"path": _apath, "uid": _auid, "gid": _agid}
            if "mode" in _ent:
                _amode = _ent["mode"]
                if type(_amode) is not int or not (0 <= _amode <= 0o7777):
                    _ancestors_fail(f"entry mode {_amode!r} for {_apath!r} is not an integer in [0, 0o7777]")
                _new_ent["mode"] = _amode
            ancestors_list.append(_new_ent)
    return ancestors_list

def effective_user(rec, user, refresh):
    existing = rec.get("user") if rec else None
    return user if refresh and user else existing or user

def user_in_scope(target, user, resolved_home=None):
    return not user or _matches_user_prefixes(_target_key(target), *user_scope_prefixes(user, resolved_home))

PY

manifest_python() {
    # Run a manifest reader with the least privilege that can read it:
    # plain python3 first, then sudo -n when the reader reports a
    # permission problem (exit 3). A root-owned 0600 manifest must not
    # look absent or corrupt just because the caller is unprivileged.
    local code="$1" rc=0
    shift
    # DRY_RUN is passed explicitly (it may be an unexported shell
    # variable): python helpers suppress diagnostic-copy writes in
    # dry-run, and sudo would otherwise strip it from the retry below.
    DRY_RUN="${DRY_RUN:-0}" python3 -c "$code" "$@" || rc=$?
    if [ "$rc" -eq 3 ] && sudo -n true 2> /dev/null; then
        rc=0
        sudo -n env "DRY_RUN=${DRY_RUN:-0}" python3 -c "$code" "$@" || rc=$?
    fi
    return "$rc"
}

# Both staging paths use the same bottom-up sync, including empty
# directories. Never open a special file to sync it. O_NONBLOCK and
# the descriptor type check also cover a FIFO swapped in after lstat.
read -r -d '' _BACKUP_SYNC_PY << 'PY' || true
import errno, os, stat, subprocess, sys

def _fsync_directory(fd, directory):
    try:
        os.fsync(fd)
    except OSError as exc:
        if exc.errno not in (errno.EINVAL, errno.EOPNOTSUPP):
            raise
        # Some filesystems do not support directory fsync. Sync the
        # containing filesystem instead; a failed or unavailable
        # fallback must never authorize overwriting the original.
        print(f"Directory fsync unsupported for {directory!r}; syncing its filesystem.", file=sys.stderr)
        subprocess.run(["sync", "-f", "--", f"/proc/self/fd/{fd}"], check=True, pass_fds=(fd,))

def _fsync_tree(path, parent_fd=None):
    before = os.stat(path, dir_fd=parent_fd, follow_symlinks=False)
    if stat.S_ISLNK(before.st_mode):
        return  # its directory entry is synced by the parent
    flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
    if stat.S_ISDIR(before.st_mode):
        flags |= os.O_DIRECTORY
    elif not stat.S_ISREG(before.st_mode):
        raise ValueError(f"unsupported backup entry: {path!r}")
    fd = os.open(path, flags, dir_fd=parent_fd)
    try:
        after = os.fstat(fd)
        if not os.path.samestat(before, after):
            raise ValueError(f"backup entry changed during sync: {path!r}")
        if stat.S_ISDIR(after.st_mode):
            for name in os.listdir(fd):
                _fsync_tree(name, fd)
            _fsync_directory(fd, path)
        elif stat.S_ISREG(after.st_mode):
            os.fsync(fd)
        else:
            raise ValueError(f"unsupported backup entry: {path!r}")
    finally:
        os.close(fd)
PY

backup_fsync_file() {
    sudo python3 -c "$_BACKUP_SYNC_PY"'
_fsync_tree(sys.argv[1])
' "$1"
}

backup_fsync_parents() {
    # mkdir -p may have created any number of ancestors (including the
    # backup base). Persist every link in the published path up to root.
    sudo python3 -c "$_BACKUP_SYNC_PY"'
directory = os.path.realpath(os.path.dirname(sys.argv[1]))
while True:
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        _fsync_directory(fd, directory)
    finally:
        os.close(fd)
    parent = os.path.dirname(directory)
    if parent == directory:
        break
    directory = parent
' "$1"
}

path_absent() {
    # $1=path. Tri-state: 0 = provably absent, 1 = exists, 2 = unknown
    # (parent directory unsearchable and no working sudo -n probe, so
    # absence cannot be proven). A path that exists but is not a regular
    # file is NOT absent.
    local path="$1" parent next
    if [ -e "$path" ] || [ -L "$path" ]; then
        return 1
    fi
    if sudo -n true 2> /dev/null; then
        # A sudo or I/O failure must never look like proven absence.
        local presence
        presence="$(sudo -n python3 -c '
import os, sys
try:
    os.lstat(sys.argv[1])
except FileNotFoundError:
    print("absent")
except NotADirectoryError:
    print("not-directory")
else:
    print("present")
' "$path" 2> /dev/null)" || return 2
        case "$presence" in
            absent) return 0 ;;
            present) return 1 ;;
            not-directory)
                log_error "Cannot inspect $path: an ancestor is not a directory."
                return 2
                ;;
            *) return 2 ;;
        esac
    fi
    # Without a working sudo probe, any unsearchable ancestor may still
    # hide the path; never call that absent. Proving absence of a KNOWN
    # child only needs search (execute) permission, not read permission,
    # and it must hold for every ancestor, not just the immediate parent.
    parent="$(dirname "$path")"
    while :; do
        if { [ -e "$parent" ] || [ -L "$parent" ]; } && [ ! -d "$parent" ]; then
            log_error "Cannot inspect $path: an ancestor is not a directory."
            return 2
        fi
        if [ -d "$parent" ] && [ ! -x "$parent" ]; then
            return 2
        fi
        [ "$parent" = "/" ] && break
        next="$(dirname "$parent")"
        # dirname is a fixed point for "." (relative paths) and "/", so
        # stop as soon as it no longer shrinks instead of looping forever.
        [ "$next" = "$parent" ] && break
        parent="$next"
    done
    return 0
}

manifest_path_absent() {
    # Tri-state for MANIFEST_FILE (see path_absent). Callers treat 2 as
    # unreadable, never as absent.
    path_absent "$MANIFEST_FILE"
}

manifest_validate() {
    # Whole-manifest trust check: returns 0 when the manifest is absent or
    # every entry is well-formed, 2 when it is corrupt, unreadable or has a
    # malformed entry (reported here). Callers use it as a read-only
    # preflight before side effects, since rollback would refuse it later.
    local rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        log_error "python3 not found; cannot validate install manifest at $MANIFEST_FILE."
        return 2
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
data, kind, detail = load_manifest(sys.argv[1])
if kind == "absent":
    sys.exit(0)
if kind == "unreadable":
    sys.exit(3)
if kind == "corrupt":
    print(f"Error: corrupt install manifest {sys.argv[1]}: {detail}" + _diag_suffix(sys.argv[1]), file=sys.stderr)
    sys.exit(2)
# Strict entry validation: callers use this as a preflight before side
# effects, and rollback/writers refuse these entries, so a malformed entry
# must stop them BEFORE they touch hardware, services or files.
try:
    validate_entries(data)
except ValueError as e:
    print(f"Error: corrupt install manifest {sys.argv[1]}: {e}", file=sys.stderr)
    sys.exit(2)
sys.exit(0)
' "$MANIFEST_FILE" || rc=$?
    case "$rc" in
        0) return 0 ;;
        3)
            log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); refusing to continue."
            return 2
            ;;
        *)
            log_error "Refusing to trust corrupt install manifest at $MANIFEST_FILE; fix or remove it manually."
            return 2
            ;;
    esac
}

manifest_has_target() {
    # $1=target; returns 0 if tracked with exactly one well-formed record,
    # 1 if the manifest or target is absent, and 2 if the manifest cannot
    # be trusted (corrupt JSON/schema, unreadable, a matching record with
    # malformed types, or more than one valid matching record - writers
    # dedup by target, so duplicates are corrupt state with an ambiguous
    # original). Callers that only distinguish tracked-vs-untracked treat
    # both 1 and 2 as "not tracked"; backup_file_manifest_aware checks
    # for 2 explicitly and aborts before backing up or recording.
    local target="$1" rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        # Distinct from corrupt: without python3 nothing can be validated.
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "python3 not found; cannot validate install manifest at $MANIFEST_FILE. Dry-run preview only; a real install/uninstall would abort here."
        else
            log_error "python3 not found; cannot validate install manifest at $MANIFEST_FILE; refusing to continue."
        fi
        return 2
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
target = sys.argv[2]
data = load_or_exit(sys.argv[1])
reject_non_object_records(data, sys.argv[1], 2)
# Scan ALL matching records, not just the first: writers refuse on ANY
# malformed match and rollback processes each record, so a reader that
# stops at the first must not hide a later malformed (or duplicate valid)
# match. More than one valid match is ambiguous corrupt state (writers
# dedup by target), never "the first one wins".
query_key = _target_key_safe(target)
if query_key is None:
    print(f"Error: corrupt install manifest {sys.argv[1]}: target path cannot be canonicalized: {target!r}", file=sys.stderr)
    sys.exit(2)
if _path_unusable(target):
    print(f"Error: corrupt install manifest {sys.argv[1]}: target path unusable (contains NUL or unencodable characters): {target!r}", file=sys.stderr)
    sys.exit(2)
matching = [rec for rec in data.get("records", []) if _record_matches_key(rec, query_key)]
for rec in matching:
    if not valid_record(rec):
        print(f"Error: corrupt install manifest {sys.argv[1]}: malformed record for {target}: {rec!r}", file=sys.stderr)
        sys.exit(2)
for rec in matching:
    if _record_drifted(rec):
        print(f"Error: corrupt install manifest {sys.argv[1]}: drifted record for {target} (live target no longer matches its _canonical_key baseline): {rec!r}", file=sys.stderr)
        sys.exit(2)
if len(matching) > 1:
    print(f"Error: corrupt install manifest {sys.argv[1]}: duplicate valid records for {target}", file=sys.stderr)
    sys.exit(2)
sys.exit(0 if matching else 1)
' "$MANIFEST_FILE" "$target" || rc=$?
    case "$rc" in
        0) return 0 ;;
        1) return 1 ;;
        3)
            # Permission problem that even the sudo -n retry could not fix.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Unreadable install manifest at $MANIFEST_FILE (permission denied); dry-run preview only, a real install/uninstall would abort here."
            else
                log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); refusing to continue."
            fi
            return 2
            ;;
        *)
            # rc=2 from python (corrupt), or an unexpected python failure:
            # either way the manifest cannot be trusted, so abort loudly
            # instead of reporting the target as untracked. Dry-run policy
            # is applied by callers (warn + preview, never abort a preview),
            # so here dry-run only downgrades the log level.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Corrupt install manifest at $MANIFEST_FILE; dry-run preview only, a real install/uninstall would abort here. Fix or remove it manually."
            else
                log_error "Refusing to trust corrupt install manifest at $MANIFEST_FILE; fix or remove it manually before installing/uninstalling."
            fi
            return 2
            ;;
    esac
}

manifest_has_service() {
    # $1=unit $2=component; returns 0 if a service state entry matching both
    # name and component exists, 1 if the manifest is absent or has no
    # match, and 2 if the manifest cannot be trusted (corrupt JSON/schema,
    # unreadable, non-list "services", or a non-object record anywhere in
    # "records" - kept consistent with the other manifest readers). Non-
    # object entries in "services" are skipped rather than making every
    # lookup corrupt: a malformed sibling says nothing about whether THIS
    # unit's presence record exists, and callers only use the match to
    # decide whether the capture step still has to run (rollback reports
    # and keeps malformed service entries separately). Read-only.
    local name="$1" component="$2" rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "python3 not found; cannot validate install manifest at $MANIFEST_FILE. Dry-run preview only; a real install/uninstall would abort here."
        else
            log_error "python3 not found; cannot validate install manifest at $MANIFEST_FILE; refusing to continue."
        fi
        return 2
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
name = sys.argv[2]
comp = sys.argv[3]
data = load_or_exit(sys.argv[1])
reject_non_object_records(data, sys.argv[1], 2)
for s in data.get("services", []):
    if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp and not service_scope(s):
        sys.exit(0)
sys.exit(1)
' "$MANIFEST_FILE" "$name" "$component" || rc=$?
    case "$rc" in
        0) return 0 ;;
        1) return 1 ;;
        3)
            # Permission problem that even the sudo -n retry could not fix.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Unreadable install manifest at $MANIFEST_FILE (permission denied); dry-run preview only, a real install/uninstall would abort here."
            else
                log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); refusing to continue."
            fi
            return 2
            ;;
        *)
            # rc=2 from python (corrupt), or an unexpected python failure:
            # either way the manifest cannot be trusted, so refuse instead
            # of reporting the service as untracked. Dry-run only downgrades
            # the log level, matching manifest_has_target.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Corrupt install manifest at $MANIFEST_FILE; dry-run preview only, a real install/uninstall would abort here. Fix or remove it manually."
            else
                log_error "Refusing to trust corrupt install manifest at $MANIFEST_FILE; fix or remove it manually before installing/uninstalling."
            fi
            return 2
            ;;
    esac
}

manifest_recorded_backup() {
    # $1=target, optional $2=require-original for reinstall.
    # Prints the recorded backup_path and returns 0 when the
    # target is tracked with exactly one valid record carrying a non-empty
    # backup_path inside BACKUP_BASE_DIR. Returns 1 when there is no record
    # or no recorded path (legacy), 2 when the manifest cannot be trusted
    # (same rules as manifest_has_target: any malformed or duplicate valid
    # matching record, or a recorded backup outside BACKUP_BASE_DIR, which
    # rollback would reject - the aware fast-path must not keep it).
    # Python rc3 (unreadable, even after the sudo -n retry) is mapped to
    # the documented 2 here, as in manifest_group_recorded. A separate
    # reader so callers do not have to overload manifest_has_target's
    # 0/1/2 protocol.
    local target="$1" rc=0 out=""
    if ! command -v python3 > /dev/null 2>&1; then
        return 2
    fi
    out="$(manifest_python "$_MANIFEST_PY_HELPERS"'
target = sys.argv[2]
backup_base = sys.argv[3]
data = load_or_exit(sys.argv[1])
reject_non_object_records(data, sys.argv[1], 2)
# Scan ALL matching records (see manifest_has_target): any malformed match
# or more than one valid match makes the original ambiguous/untrusted.
query_key = _target_key_safe(target)
if query_key is None:
    sys.exit(2)
if _path_unusable(target):
    sys.exit(2)
matching = [rec for rec in data.get("records", []) if _record_matches_key(rec, query_key)]
for rec in matching:
    if components_problem(rec) == "shape":
        print(f"Error: corrupt install manifest {sys.argv[1]}: \"components\" is not a list of non-empty strings", file=sys.stderr)
        sys.exit(2)
    if not valid_record(rec):
        sys.exit(2)
for rec in matching:
    if _record_drifted(rec):
        sys.exit(2)
if len(matching) > 1:
    sys.exit(2)
if not matching:
    sys.exit(1)
rec = matching[0]
if not rec.get("backup_path"):
    if rec.get("was_existing") and sys.argv[4] == "require-original":
        try:
            if not legacy_backup_candidates(backup_base, rec["target"]):
                print("No confined legacy backup found. Restore the original before reinstalling.", file=sys.stderr)
                sys.exit(2)
        except UnsafeBackupSnapshot:
            sys.exit(2)
        except PermissionError:
            sys.exit(3)
        except OSError:
            sys.exit(2)
    sys.exit(1)
candidate = rec["backup_path"]
# Same containment as rollback (parent-resolved strictly-inside, basename
# not in {"", ".", ".."} after trailing-slash strip, normpath): a recorded
# backup outside BACKUP_BASE_DIR is untrusted here too, so the aware
# fast-path fails closed instead of keeping a backup rollback rejects.
stripped = candidate.rstrip("/") or "/"
base_name = os.path.basename(stripped)
if base_name in ("", ".", ".."):
    sys.exit(2)
base_real = os.path.realpath(backup_base)
parent_real = os.path.realpath(os.path.dirname(stripped) or ".")
candidate_real = os.path.normpath(os.path.join(parent_real, base_name))
if not candidate_real.startswith(base_real + os.sep):
    sys.exit(2)
try:
    stripped = verify_backup_snapshot(backup_base, stripped)
except FileNotFoundError:
    pass  # Caller distinguishes a missing recorded path from no record.
except UnsafeBackupSnapshot:
    sys.exit(2)
except PermissionError:
    sys.exit(3)
except OSError:
    sys.exit(2)
print(stripped)
sys.exit(0)
' "$MANIFEST_FILE" "$target" "$BACKUP_BASE_DIR" "${2:-}")" || rc=$?
    case "$rc" in
        0)
            printf '%s\n' "$out"
            return 0
            ;;
        1) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_recorded_backup_path() {
    # Audio drift check: absent and legacy-without-path both return an
    # empty string. Unreadable, ambiguous and unconfined paths fail closed.
    local rc=0 path=""
    path="$(manifest_recorded_backup "$1")" || rc=$?
    case "$rc" in
        0) printf '%s' "$path" ;;
        1) return 0 ;;
        *) return 2 ;;
    esac
}

manifest_recorded_removed_flag() {
    local rc=0 out=""
    out="$(manifest_python "$_MANIFEST_PY_HELPERS"'
mp, target, comp = sys.argv[1:4]
rec = checked_target(load_or_exit(mp), mp, target, 2)
if rec is not None and comp in components_owners(rec) and "removed" in rec:
    print("true" if rec["removed"] else "false")
else:
    print("<absent>")
' "$MANIFEST_FILE" "$1" "$2")" || rc=$?
    case "$rc" in
        0) printf '%s\n' "$out" ;;
        1) printf '%s\n' "<absent>" ;;
        *) return 2 ;;
    esac
}

backup_file_manifest_aware() {
    # $1=target $2=component [$3=force refresh: 1 backs up even if tracked]
    # [$4=user: owning username for user-scoped records; empty = system]
    # [$5=removed: "" (default) applies nothing; "true"/"false" is
    # committed atomically by manifest_add_entry $8 in the SAME manifest
    # write as the baseline record/co-owner merge, so an initial
    # removed=false never exists without its baseline (and vice versa)]
    # [$6=ancestors_json: optional explicit override threaded to
    # manifest_add_entry $9 for the baseline write; ""/absent (every
    # pre-existing caller) means use the BACKUP_LAST_ANCESTORS_JSON
    # captured by backup_file for this target]
    # On re-install of an already-tracked target, keep the ORIGINAL backup
    # (first backup) instead of overwriting it with our custom version, so
    # rollback can always restore the pre-customization file. If the recorded
    # backup is provably gone, reinstall FAILS CLOSED rather than re-baseline
    # the installed file as the original. Force refresh (explicit opt-in) is
    # used when the target has reverted to a package-provided file (e.g.
    # after an alsa-ucm-conf upgrade) so rollback restores the upgraded file.
    local target="${1:-}" component="${2:-}" force="${3:-0}" user="${4:-}"
    local removed_arg="${5:-}"
    local ancestors_arg="${6:-}"
    if [ -z "$target" ]; then
        log_error "backup_file_manifest_aware requires a non-empty target."
        return 4
    fi
    if [ -z "$component" ]; then
        log_error "backup_file_manifest_aware requires a non-empty component for $target."
        return 4
    fi
    local quoted_removed="" quoted_target=""
    case "$removed_arg" in
        "" | true | false) ;;
        *)
            printf -v quoted_removed '%q' "$removed_arg"
            printf -v quoted_target '%q' "$target"
            log_error "Invalid removed flag value $quoted_removed for backup of $quoted_target; refusing to back up or record it (expected empty, true, or false)."
            return 1
            ;;
    esac
    local quoted_user=""
    # bash =~ ^...$ also matches before a trailing newline, so reject
    # control chars (incl. CR/newline) explicitly first; %q keeps the
    # offending value from forging log lines.
    case "$user" in
        *$'\n'* | *$'\r'* | *[[:cntrl:]]*)
            printf -v quoted_user '%q' "$user"
            printf -v quoted_target '%q' "$target"
            log_error "Invalid user $quoted_user for user-scoped backup of $quoted_target; refusing to record it."
            return 1
            ;;
    esac
    if [ -n "$user" ] && ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        printf -v quoted_user '%q' "$user"
        printf -v quoted_target '%q' "$target"
        log_error "Invalid user $quoted_user for user-scoped backup of $quoted_target; refusing to record it."
        return 1
    fi
    local existed=0
    if [ -e "$target" ] || [ -L "$target" ]; then
        existed=1
    fi

    # Distinguish absent (1) from corrupt (2): a corrupt manifest must
    # abort BEFORE backup_file runs, otherwise the (possibly already
    # customized) file gets backed up and manifest_add_entry then fails,
    # leaving an orphan backup that looks like a pre-install original.
    # Dry-run exception (consistent with every other primitive's DRY_RUN
    # short-circuit): warn loudly but preview as untracked instead of
    # aborting the install preview; nothing is mutated in dry-run anyway.
    local has_rc=0
    manifest_has_target "$target" || has_rc=$?
    if [ "$has_rc" -gt 1 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "Dry-run: treating $target as untracked for preview despite the corrupt manifest; a real install would abort here."
            has_rc=1
        else
            log_error "Aborting backup of $target: install manifest is corrupt (see above)."
            return 1
        fi
    fi

    if [ "$force" != "1" ] && [ "$has_rc" -eq 0 ]; then
        # Never implicitly re-baseline an installed target: a missing or
        # untrustworthy recorded original backup fails closed with manifest
        # and target untouched (was_existing must not flip). Recovery is
        # manual (restore the backup) or an explicit force refresh.
        local recorded_backup="" bp_rc=0 absent_rc=0
        recorded_backup="$(manifest_recorded_backup "$target" require-original)" || bp_rc=$?
        if [ "$bp_rc" -eq 0 ] && [ -n "$recorded_backup" ]; then
            # A root-owned 0700 backup tree is invisible to an unprivileged
            # caller, so path_absent probes via sudo -n; 1 (exists) and 2
            # (unknown) both keep the original.
            path_absent "$recorded_backup" || absent_rc=$?
            case "$absent_rc" in
                0)
                    if [ "${DRY_RUN:-0}" = "1" ]; then
                        log_warn "Dry-run: recorded backup $recorded_backup for $target is missing; a real reinstall would refuse to re-baseline it."
                        return 0
                    fi
                    log_error "Recorded backup $recorded_backup for $target is missing; refusing to re-baseline the installed file as the original. Restore the backup or use an explicit force refresh."
                    return 1
                    ;;
                1 | 2)
                    log_info "Reinstall: keeping original backup for $target"
                    # Co-owner registration only: explicit merge mode ($5=0)
                    # appends $component idempotently without touching the
                    # baseline backup/was_existing/installed_at, and
                    # require-existing ($7=1) refuses to create a record if
                    # the track vanished in between. In dry-run
                    # manifest_add_entry is a no-op preview.
                    if ! manifest_add_entry "$target" "$component" "$existed" "" 0 "$user" 1 "$removed_arg"; then
                        log_error "Failed to record component '$component' as co-owner of $target in install manifest; aborting."
                        return 1
                    fi
                    return 0
                    ;;
            esac
        elif [ "$bp_rc" -eq 1 ]; then
            # Legacy record without a recorded path: keep the first backup
            # (rollback's legacy glob fallback still applies).
            log_info "Reinstall: keeping original backup for $target"
            if ! manifest_add_entry "$target" "$component" "$existed" "" 0 "$user" 1 "$removed_arg"; then
                log_error "Failed to record component '$component' as co-owner of $target in install manifest; aborting."
                return 1
            fi
            return 0
        else
            # rc>=2 (incl. unreadable) or rc=0 with empty output: the reader
            # cannot be trusted, so do not touch the target.
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_warn "Dry-run: recorded backup path for $target cannot be trusted; a real reinstall would abort."
                return 0
            fi
            log_error "Cannot trust the recorded backup path for $target; refusing to reinstall over it."
            return 1
        fi
    fi

    BACKUP_LAST_PATH=""
    BACKUP_LAST_ANCESTORS_JSON=""
    # Match the writer scope before creating even a staging copy.
    if [ "${DRY_RUN:-0}" != 1 ] && { [ -n "$user" ] || [ "$has_rc" -eq 0 ]; }; then
        sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, target, user, force, prefixes = sys.argv[1:]
allowed_prefixes = tuple(prefixes.split())
data, kind, detail = load_manifest(mp)
if kind in ("unreadable", "corrupt"):
    sys.exit(1)
rec = checked_target(data or {}, mp, target, 1)
eff = effective_user(rec, user, force == "1")
if not user_in_scope(target, eff):
    sys.exit(f"Error: target {target!r} is outside the home of user {eff!r}; refusing to back up")
' "$MANIFEST_FILE" "$target" "$user" "$force" "${CROS_ENABLEMENT_ALLOWED_PREFIXES:-}" || return 1
    fi
    # Optional $7 pins an already classified original through staging.
    backup_file "$target" "${7:-}" || return 1
    if [ -n "${BACKUP_LAST_PATH:-}" ]; then existed=1; fi
    # Ancestor metadata for the baseline write: an explicit non-empty
    # $6 overrides the capture from backup_file; otherwise the captured
    # BACKUP_LAST_ANCESTORS_JSON is threaded through ($9).
    if [ -z "$ancestors_arg" ]; then
        ancestors_arg="${BACKUP_LAST_ANCESTORS_JSON:-}"
    fi
    # $force is forwarded so a refresh updates the baseline backup while
    # preserving any existing co-owners (see manifest_add_entry).
    if ! manifest_add_entry "$target" "$component" "$existed" "${BACKUP_LAST_PATH:-}" "$force" "$user" "0" "$removed_arg" "$ancestors_arg"; then
        # Recording failed (e.g. effective-user scope rejection AFTER
        # backup_file already copied): delete the timestamped copy THIS
        # call just created so it is not orphaned as a fake pre-install
        # baseline. BACKUP_LAST_PATH is reset above and set by
        # backup_file only when it made this call's copy (its
        # nanosecond-timestamped path), so a pre-existing first-wins
        # baseline recorded in the manifest is never touched here; on a
        # force refresh the old baseline likewise stays recorded and
        # on disk. In dry-run BACKUP_LAST_PATH stays empty, so this is
        # a no-op. Empty parent dirs left by the copy are pruned up to
        # (not including) BACKUP_BASE_DIR. The deletion itself is
        # confined for deletion (_backup_path_is_deletable: a
        # just-created final-component symlink backup is confined by
        # its parent-resolved location and unlinked with rm -f, never
        # followed; only a real dir — after stripping trailing
        # slashes, so [ -L ] sees a "link/" backup as a link — gets
        # rm -rf) or it is left in place with an outside-base warning.
        local stripped_orphan_path="${BACKUP_LAST_PATH:-}"
        while [ "$stripped_orphan_path" != "/" ] && [ "${stripped_orphan_path%/}" != "$stripped_orphan_path" ]; do
            stripped_orphan_path="${stripped_orphan_path%/}"
        done
        if [ -n "${BACKUP_LAST_PATH:-}" ] && { sudo test -e "$stripped_orphan_path" || sudo test -L "$stripped_orphan_path"; }; then
            local quoted_backup_path="" quoted_target=""
            printf -v quoted_backup_path '%q' "$BACKUP_LAST_PATH"
            printf -v quoted_target '%q' "$target"
            if ! _backup_path_is_deletable "$stripped_orphan_path"; then
                log_warn "Refusing to remove orphaned backup $quoted_backup_path for $quoted_target after manifest recording failed: path is outside the backup base; remove it manually."
            else
                local orphan_rm_failed=0
                if sudo test -d "$stripped_orphan_path" && ! sudo test -L "$stripped_orphan_path"; then
                    sudo rm -rf -- "$stripped_orphan_path" || orphan_rm_failed=1
                else
                    sudo rm -f -- "$stripped_orphan_path" || orphan_rm_failed=1
                fi
                if [ "$orphan_rm_failed" = "1" ]; then
                    log_warn "Could not remove orphaned backup $quoted_backup_path for $quoted_target after manifest recording failed; remove it manually."
                else
                    local orphan_parent orphan_base="$BACKUP_BASE_DIR"
                    # Defensive normalisation (the assignment at the top
                    # of this file already strips trailing slashes, but a
                    # caller may have reassigned BACKUP_BASE_DIR since).
                    while [ "$orphan_base" != "/" ] && [ "${orphan_base%/}" != "$orphan_base" ]; do
                        orphan_base="${orphan_base%/}"
                    done
                    orphan_parent="$(dirname "$stripped_orphan_path")"
                    while [ -n "$orphan_parent" ] && [ "$orphan_parent" != "$orphan_base" ] && [ "$orphan_parent" != "/" ]; do
                        sudo rmdir -- "$orphan_parent" 2> /dev/null || break
                        orphan_parent="$(dirname "$orphan_parent")"
                    done
                fi
            fi
        fi
        BACKUP_LAST_PATH=""
        BACKUP_LAST_ANCESTORS_JSON=""
        log_error "Failed to record backup for $target in install manifest; aborting."
        return 1
    fi
}

register_dependency_if_tracked() {
    # $1=target $2=component — register $2 as a co-owner of $1 only when
    # $1 is already tracked in the manifest (e.g. a component that depends
    # on a shared file deployed by another component and whose own content
    # is already correct, so it must not claim/backup the file itself).
    # Explicit outcomes for callers:
    #   0 = tracked, and $2 is now registered (already-owner also 0)
    #       (in DRY_RUN, preview only — nothing is registered)
    #   1 = untracked: intentional no-op, NO record is created (an
    #       untracked user file stays unclaimed); also returned when the
    #       record vanishes between the check and the write
    #       (manifest_add_entry rc=3 with require-existing), or the
    #       post-failure re-check finds the target untracked
    #   2 = manifest cannot be trusted for this query
    #       (manifest_has_target rc>1: unparseable, wrong shape,
    #       matching-target malformed components, or a non-object
    #       record anywhere)
    #   3 = tracked, but the registration write failed (manifest_add_entry
    #       returned nonzero other than rc=3, and a re-check still finds
    #       the target tracked); rc=3 failures are already logged by the
    #       writer (its python stderr / log lines), so this helper adds
    #       no second log line of its own
    #   4 = usage error: $1 or $2 empty/missing (nothing is registered)
    # Callers under set -e MUST capture the outcome
    # (rc=0; register_dependency_if_tracked ... || rc=$?) and branch on $rc
    # — a bare call aborts on the intentional rc=1 no-op, and `if !` loses
    # the rc=1/rc=2 distinction.
    # Dry-run contract: manifest_has_target still returns 2 for a corrupt
    # manifest under DRY_RUN (only the log is downgraded), while
    # manifest_add_entry previews without mutating and checks user scope.
    # In DRY_RUN, for a valid scope, this helper returns: tracked ->
    # 0, untracked -> 1, corrupt-for-target -> 2.
    local target="${1:-}" component="${2:-}"
    if [ -z "$target" ] || [ -z "$component" ]; then
        log_error "Usage: register_dependency_if_tracked <target> <component> (both arguments must be non-empty)."
        return 4
    fi
    local has_rc=0
    manifest_has_target "$target" || has_rc=$?
    if [ "$has_rc" -gt 1 ]; then
        return 2
    fi
    if [ "$has_rc" -ne 0 ]; then
        return 1
    fi
    # Call manifest_add_entry directly with require-existing instead of
    # backup_file_manifest_aware: aware's tracked branch is exactly this
    # merge call with force=0 (the merge ignores the existed arg when a
    # record exists and refresh is 0, so "" is safe), but aware re-checks
    # tracked-ness — a TOCTOU fall-through to backup+new-record if the
    # record vanishes in between, and corruption appearing in the window
    # misreported as rc=3 — and logs a misleading "Reinstall: keeping
    # original backup" INFO that does not apply to this path.
    # The writer rechecks the record under the manifest lock.
    local add_rc=0
    manifest_add_entry "$target" "$component" "" "" "0" "" "1" || add_rc=$?
    if [ "$add_rc" -eq 0 ]; then
        return 0
    fi
    if [ "$add_rc" -eq 3 ]; then
        return 1
    fi
    # Any other write failure: re-classify against the current manifest
    # rather than assuming rc=3 — corruption or vanishing in the window
    # must surface as rc=2/rc=1, not as a generic write failure. stderr
    # is suppressed so a manifest that went corrupt in the window does
    # not duplicate the writer's python error line above; the rc alone
    # drives the classification.
    local recheck_rc=0
    manifest_has_target "$target" 2> /dev/null || recheck_rc=$?
    if [ "$recheck_rc" -gt 1 ]; then
        return 2
    fi
    if [ "$recheck_rc" -ne 0 ]; then
        return 1
    fi
    return 3
}

backup_meson_install_plan() {
    # $1 = build dir, $2 = component
    # meson writes the full install plan (absolute destinations incl. soname
    # symlinks, .pc, .gir, .typelib, headers) into build/meson-info/
    # intro-installed.json. Back up / record every destination that ninja
    # install will write, so uninstall can restore or remove all of them.
    local builddir="$1" component="$2"
    local plan="$builddir/meson-info/intro-installed.json"
    # Regenerate when the plan is missing OR empty: a 0-byte plan left by a
    # failed introspect must not block every later run forever.
    if [ ! -s "$plan" ]; then
        if ! command -v meson > /dev/null 2>&1; then
            log_error "No install plan and meson unavailable; cannot record rollback coverage for $component."
            return 1
        fi
        if ! mkdir -p "$(dirname "$plan")"; then
            log_error "Cannot create install plan directory for $builddir; cannot record rollback coverage for $component."
            return 1
        fi
        # NOTE: the redirection creates/truncates $plan even when meson
        # fails, so a failed introspect must remove it (a 0-byte leftover
        # would block the next run) and be reported explicitly.
        if ! meson introspect --installed "$builddir" > "$plan" 2> /dev/null; then
            rm -f "$plan"
            log_error "meson introspect failed for $builddir; install plan unavailable for $component."
            return 1
        fi
    fi
    if [ ! -s "$plan" ]; then
        log_error "Install plan $plan is missing or empty; cannot record rollback coverage for $component."
        return 1
    fi
    local skip_prefixes
    skip_prefixes="${CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES:-/usr/libexec/installed-tests/ /usr/share/installed-tests/}"
    # Capture the parsed destinations (instead of a process substitution,
    # whose exit status is lost) so invalid JSON fails loudly.
    local dests=""
    local parse_rc=0
    dests="$(python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        plan = json.load(f)
    if not isinstance(plan, dict):
        raise ValueError("top level is not a JSON object")
except Exception as e:
    print(f"Error: invalid meson install plan {sys.argv[1]}: {e}", file=sys.stderr)
    sys.exit(1)
skip = tuple(sys.argv[2].split())
total = 0
kept = 0
for value in plan.values():
    # meson emits a string per source, or a list when one source installs
    # to several destinations; anything else is corruption, not "skip".
    if isinstance(value, str):
        items = [value]
    elif isinstance(value, list) and all(isinstance(v, str) for v in value):
        items = value
    else:
        print(f"Error: invalid meson install plan {sys.argv[1]}: unexpected destination value {value!r}", file=sys.stderr)
        sys.exit(1)
    for dest in items:
        # Validate BEFORE skip-filtering/counting/printing: an empty,
        # relative, or control-bearing destination must never reach the
        # bash while-read loop, where an embedded newline would split
        # into phantom destinations. Lone surrogates fail strict UTF-8
        # encoding: reject them here instead of a traceback on print.
        invalid_dest = (
            not dest
            or not dest.startswith("/")
            or any(ord(c) < 32 or ord(c) == 127 for c in dest)
        )
        if not invalid_dest:
            try:
                dest.encode("utf-8")
            except UnicodeEncodeError:
                invalid_dest = True
        if invalid_dest:
            print(f"Error: invalid meson destination {dest!r} in {sys.argv[1]}", file=sys.stderr)
            sys.exit(1)
        total += 1
        if dest.startswith(skip):
            continue
        print(dest)
        kept += 1
if total and not kept:
    # Everything was installed-tests-only: nothing to back up is a
    # success, distinct from a plan that contains no destinations at all.
    print(f"Warning: every destination in {sys.argv[1]} is filtered out by the installed-tests prefixes.", file=sys.stderr)
    sys.exit(3)
' "$plan" "$skip_prefixes")" || parse_rc=$?
    if [ "$parse_rc" -eq 3 ]; then
        log_warn "All destinations in install plan $plan are filtered out; nothing to back up for $component."
        return 0
    fi
    if [ "$parse_rc" -ne 0 ]; then
        log_error "Install plan $plan is not valid JSON; cannot record rollback coverage for $component."
        return 1
    fi
    if [ -z "$dests" ]; then
        log_error "Install plan $plan contains no destinations to record; cannot record rollback coverage for $component."
        return 1
    fi
    local backup_rc=0
    local dest
    while IFS= read -r dest; do
        [ -z "$dest" ] && continue
        backup_file_manifest_aware "$dest" "$component" || backup_rc=1
    done <<< "$dests"
    return "$backup_rc"
}

systemctl_query_state_ex() {
    # $1=is-enabled|is-active $2=unit. Prints "<state>\t<raw-token>": the
    # coarse state (enabled|disabled|absent|unknown, resp.
    # active|inactive|absent|unknown) plus the exact first-line stdout
    # token ("" when the query never ran). A known state requires BOTH
    # the documented rc and stdout token; stderr is localized and never
    # parsed. The raw token lets manifest_add_service persist the exact
    # UnitFileState (enabled-runtime, static, ...) for the EC battery
    # service's deferred rollback verify, from this single query.
    local verb="$1" unit="$2" rc=0 out="" timeout_s state="unknown"
    case "$verb" in
        is-enabled | is-active) ;;
        *)
            printf 'unknown\t\n'
            return 0
            ;;
    esac
    timeout_s="${CROS_SYSTEMCTL_QUERY_TIMEOUT:-10}"
    # Positive integer only: 0, a fraction, a negative or garbage falls back
    # to 10, so the env var can never disable the limit.
    case "$timeout_s" in
        '' | *[!0-9]*) timeout_s=10 ;;
        *) [ "$timeout_s" -gt 0 ] 2> /dev/null || timeout_s=10 ;;
    esac
    if ! command -v timeout > /dev/null 2>&1; then
        # No timeout binary: fail closed as unknown instead of calling
        # systemctl unbounded.
        printf 'unknown\t\n'
        return 0
    fi
    local retries=0
    while true; do
        rc=0
        out="$(timeout "$timeout_s" systemctl "$verb" "$unit" 2> /dev/null)" || rc=$?
        case "$unit:$verb:$rc:$out" in
            c640-battery-limit.service:is-active:3:activating | c640-battery-limit.service:is-active:3:deactivating)
                [ "$retries" -lt 6 ] || break
                retries=$((retries + 1))
                sleep 1
                ;;
            *) break ;;
        esac
    done
    out="${out%%$'\n'*}"
    # Match Python _token(): strip whitespace and CR from the first line.
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    if [ "$verb" = "is-enabled" ]; then
        case "$rc:$out" in
            0:enabled | 0:enabled-runtime) state=enabled ;;
            1:disabled) state=disabled ;;
            4:not-found) state=absent ;;
            1: | 4:)
                local load_state=""
                if load_state="$(timeout "$timeout_s" systemctl show --property=LoadState --value -- "$unit" 2> /dev/null)" \
                    && [ "$load_state" = not-found ]; then
                    state=absent
                    out=not-found
                fi
                ;;
            *) state=unknown ;;
        esac
    else
        case "$rc:$out" in
            0:active) state=active ;;
            3:inactive) state=inactive ;;
            3:failed)
                if [ "$unit" = c640-battery-limit.service ]; then
                    state=inactive
                fi
                ;;
            # A transition cannot establish a stable pre-install policy.
            3:activating | 3:deactivating) state=unknown ;;
            4:inactive) state=absent ;;
            *) state=unknown ;;
        esac
    fi
    printf '%s\t%s\n' "$state" "$out"
}

systemctl_query_state() {
    # $1=is-enabled|is-active $2=unit. Prints only the coarse state; see
    # systemctl_query_state_ex for the state+raw-token form.
    local out=""
    out="$(systemctl_query_state_ex "$1" "$2")"
    if [ "$out" = $'enabled\tenabled-runtime' ]; then
        echo unknown
    else
        printf '%s\n' "${out%%$'\t'*}"
    fi
}

manifest_service_record_state() {
    # $1=unit $2=component; 0 = exactly one matching VALID record, 1 = no
    # matching record, 2 = matching malformed record, more than one valid
    # matching record, or untrusted manifest. Lets the capture skip live
    # queries on reinstall and refuse untrusted records before it touches
    # systemd at all.
    local rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        return 2
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
mp, name, comp = sys.argv[1:4]
data = load_for_first_wins_probe(mp, sys.argv[4])
# Global non-object record rejection: the manifest cannot be trusted, so a
# presence query must refuse before a writer is reached or a live systemctl
# query runs (matches the other readers rc2 policy).
reject_non_object_records(data, mp, 2)
state = 1
valid_matches = 0
for s in data.get("services", []):
    if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp and not service_scope(s):
        if not valid_service(s):
            sys.exit(2)
        valid_matches += 1
        state = 0
if valid_matches > 1:
    # Ambiguous corrupt state (mirrors manifest_has_target): never let a
    # caller treat duplicate valid records as "the first one wins".
    sys.exit(2)
sys.exit(state)
' "$MANIFEST_FILE" "$1" "$2" "${3:-read}" || rc=$?
    # Normalize like manifest_group_recorded: a python rc3 here means the
    # sudo -n retry could not read the manifest either, which callers must
    # see as the documented untrusted 2, never as a bare 3.
    case "$rc" in
        0 | 1) return "$rc" ;;
        *) return 2 ;;
    esac
}

manifest_verify_component_released() {
    # Scope skips are non-fatal for generic rollback. A caller promising a
    # complete uninstall must also verify ownership after persistence.
    manifest_python "$_MANIFEST_PY_HELPERS"'
data = load_or_exit(sys.argv[1])
component = sys.argv[2]
for record in data.get("records", []):
    if not isinstance(record, dict):
        sys.exit(2)
    if component in components_owners(record):
        print("Retained", component, "ownership of", repr(record.get("target")), file=sys.stderr)
        sys.exit(1)
' "$MANIFEST_FILE" "$1"
}

manifest_unit_teardown_state() {
    # $1=target $2=component $3=unit — read-only classification of the
    # graphics unit-file teardown fallback for older/partial manifests:
    #   0 = confirmed installer-created single-owner target record with no
    #       matching service-state record: direct checked disable/stop must
    #       run BEFORE rollback consumes the file records;
    #   1 = no direct fallback (valid matching service record exists so the
    #       services pass owns teardown; pre-existing unit restored from
    #       backup; absent/shared/other-owner target; malformed/duplicate/
    #       drifted/quarantined target rollback already refuses and keeps;
    #       or manifest absent — legacy cleanup handles it);
    #   2 = ambiguous/untrusted for a confirmed installer-created target
    #       (corrupt/unreadable manifest, malformed/duplicate/mismatched
    #       service state, or non-object record/service entries). Callers
    #       fail closed before rollback.
    local target="$1" component="$2" unit="$3" rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        return 2
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
mp, target, component, unit = sys.argv[1:5]
data, kind, detail = load_manifest(mp)
if kind == "absent":
    sys.exit(1)
if kind == "unreadable":
    sys.exit(3)
if kind == "corrupt":
    print(f"Error: corrupt install manifest {mp}: {detail}" + _diag_suffix(mp), file=sys.stderr)
    sys.exit(2)
query_key = _target_key_safe(target)
if query_key is None:
    sys.exit(2)
records = data.get("records", [])
matching = [
    r for r in records
    if isinstance(r, dict) and _record_matches_key(r, query_key)]
if len(matching) != 1:
    sys.exit(1)
rec = matching[0]
# Malformed/duplicate/drifted/quarantined target records are refused and
# kept by rollback itself; do not add direct teardown for them.
if not valid_record(rec) or _record_drifted(rec):
    sys.exit(1)
owners = components_owners(rec)
if owners != [component]:
    sys.exit(1)
if rec.get("was_existing") is not False:
    sys.exit(1)
# Confirmed installer-created single-owner target. Service state must be
# unambiguous before deciding a baseline is missing.
services = data.get("services", [])
matching_services = []
for svc in services:
    if not isinstance(svc, dict):
        print(f"Error: graphics unit teardown state ambiguous: service entry is not a JSON object: {svc!r}", file=sys.stderr)
        sys.exit(2)
    name = svc.get("name")
    if name == unit and not service_scope(svc):
        if not valid_service(svc) or svc.get("component") != component:
            print(f"Error: graphics unit teardown state ambiguous: malformed or mismatched service record for {unit}: {svc!r}", file=sys.stderr)
            sys.exit(2)
        matching_services.append(svc)
if len(matching_services) > 1:
    print(f"Error: graphics unit teardown state ambiguous: duplicate service records for {unit}", file=sys.stderr)
    sys.exit(2)
if len(matching_services) == 1:
    # Services pass owns teardown/restore; no direct fallback.
    sys.exit(1)
for svc in services:
    if not valid_service(svc):
        print(f"Error: graphics unit teardown state ambiguous: malformed service record: {svc!r}", file=sys.stderr)
        sys.exit(2)
# A non-object record sibling makes the manifest untrusted for standard
# readers; fail closed for a confirmed created target (pre-existing
# targets returned 1 above so partial rollback behavior is preserved).
if any(not isinstance(r, dict) for r in records):
    print("Error: graphics unit teardown state ambiguous: a records entry is not a JSON object", file=sys.stderr)
    sys.exit(2)
sys.exit(0)
' "$MANIFEST_FILE" "$target" "$component" "$unit" || rc=$?
    case "$rc" in
        0 | 1) return "$rc" ;;
        *) return 2 ;;
    esac
}

manifest_records_components_preflight() {
    # Read-only global "components" preflight for the service/group writers
    # and the group-record remover: a manifest whose records carry malformed
    # or contradictory ownership anywhere (or a non-object record) must be
    # refused BEFORE the first-wins probes and live systemctl/id queries
    # below, so a matching record cannot short-circuit the corrupt-manifest
    # refusal and a query failure cannot mask it. Returns 0 for a
    # clean/absent manifest, 1 for untrustworthy.
    local rc=0
    manifest_python "$_MANIFEST_PY_HELPERS"'
data, kind, detail = load_manifest(sys.argv[1])
if kind == "absent":
    sys.exit(0)
if kind == "unreadable":
    # Exit 3 so manifest_python retries the read via sudo -n before this
    # preflight refuses an apparently-unreadable manifest.
    sys.exit(3)
if kind != "ok":
    print(f"Error: corrupt install manifest {sys.argv[1]}: {detail}" + _diag_suffix(sys.argv[1]), file=sys.stderr)
    sys.exit(2)
validate_records_components_global(data, sys.argv[1], 2)
sys.exit(0)
' "$MANIFEST_FILE" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    return 0
}

manifest_add_service() {
    # $1=unit $2=component — record the enable/active state of a systemd
    # unit at install time so rollback can restore it on uninstall.
    # First record wins: a reinstall must not overwrite the state captured
    # at the original install, or rollback would undo installer-created state.
    local mode="${3:-commit}"
    case "$mode" in
        commit | capture) ;;
        *)
            log_error "Invalid manifest_add_service mode: $mode"
            return 1
            ;;
    esac
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record service state: ${1:-}"
        return 0
    }
    if [ -z "${1:-}" ] || [ -z "${2:-}" ]; then
        log_error "manifest_add_service requires a unit and component."
        return 4
    fi
    # Ordinary commits reuse an existing baseline. EC and capture mode
    # require live observations even on reinstall, since the caller will
    # deploy files. Deduplication still preserves the first saved baseline.
    if ! manifest_records_components_preflight; then
        log_error "Install manifest for $1 is corrupt/unreadable; refusing to record service state."
        return 1
    fi
    if [ "$mode" = capture ] || [ "$2" = ec ]; then
        _manifest_capture_system_service "$1" "$2" "$mode"
        return $?
    fi
    local rec_rc=0
    manifest_service_record_state "$1" "$2" commit || rec_rc=$?
    if [ "$rec_rc" -eq 0 ]; then
        log_info "Service state already recorded for $1; keeping the first record."
        return 0
    fi
    if [ "$rec_rc" -ne 1 ]; then
        log_error "Cannot trust the recorded service state for $1; refusing to update it."
        return 1
    fi
    local enabled=0 active=0 enabled_state active_state
    enabled_state="$(systemctl_query_state is-enabled "$1")"
    active_state="$(systemctl_query_state is-active "$1")"
    # A bare nonzero rc is UNKNOWN (bus down, permission, timeout), never
    # "off"; only documented rc+token pairs are trusted. Confirmed absent
    # (absent + absent/inactive) maps to false/false via the same rule.
    if [ "$enabled_state" = "unknown" ] || [ "$active_state" = "unknown" ]; then
        log_error "Cannot determine enable/active state of $1; not recording it."
        return 1
    fi
    [ "$enabled_state" = "enabled" ] && enabled=1
    [ "$active_state" = "active" ] && active=1
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Service state for $1 will not be restored on uninstall."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, name, comp, enabled, active = sys.argv[1:6]
data = load_for_write_or_exit(mp)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
validate_records_components_global(data, mp, 1)

def is_match(s):
    return isinstance(s, dict) and s.get("name") == name and s.get("component") == comp and not service_scope(s)

matching = [s for s in data["services"] if is_match(s)]
# Fail closed on a matching malformed record: it may be the only copy of the
# pre-install state, so never replace it with live installer-created state.
if any(not valid_service(s) for s in matching):
    print(f"Error: install manifest {mp}: matching service record for {name} is malformed; refusing to overwrite it with live state.", file=sys.stderr)
    sys.exit(1)
if len(matching) > 1:
    print(f"Error: install manifest {mp}: duplicate service records for {name} ({comp}); refusing to overwrite them with live state.", file=sys.stderr)
    sys.exit(1)
if matching:
    # first record wins: the recorded pre-install state stays untouched
    sys.exit(0)
data["services"].append({
    "name": name, "component": comp,
    "was_enabled": enabled == "1", "was_active": active == "1"
})
save_or_exit(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" || return 1
}

_manifest_capture_system_service() {
    local mode="$3"
    local enabled=0 active=0 enabled_state="" enabled_query unit_file_state="" active_state
    if timeout 10 systemctl cat -- "$1" > /dev/null 2>&1; then
        enabled_query="$(systemctl_query_state_ex is-enabled "$1")"
        unit_file_state="${enabled_query#*$'\t'}"
        case "$enabled_query" in
            $'enabled\tenabled' | $'enabled\tenabled-runtime')
                enabled_state=enabled
                enabled=1
                ;;
            $'disabled\tdisabled') enabled_state=disabled ;;
            *)
                log_error "Refusing to record service state for $1: unsupported systemd is-enabled state '$unit_file_state'."
                return 1
                ;;
        esac
        active_state="$(systemctl_query_state is-active "$1")"
        case "$active_state" in
            active) active=1 ;;
            # A unit seen by cat and is-enabled must still be present.
            # rc=4/inactive belongs only to the verified absence path.
            inactive) active=0 ;;
            *)
                log_error "Cannot determine active state of $1; refusing to record service state."
                return 1
                ;;
        esac
    else
        local probe_err="" probe_rc=0 load_state="" ac_rc=0 activity="" en_rc=0 enabled_state_raw=""
        probe_err="$(timeout 10 systemctl show-environment 2>&1 > /dev/null)" || probe_rc=$?
        if [ "$probe_rc" -ne 0 ]; then
            log_error "Refusing to record service state for $1: cannot query systemd manager (show-environment failed${probe_err:+: $probe_err}); refusing before mutation."
            return 1
        fi
        if ! load_state="$(timeout 10 systemctl show --property=LoadState --value -- "$1" 2> /dev/null)" || [ "$load_state" != not-found ]; then
            log_error "Refusing to record service state for $1: systemctl cat failed but unit LoadState is '${load_state:-<unknown>}' (not a verified-absent unit); refusing before mutation."
            return 1
        fi
        activity="$(timeout 10 systemctl is-active -- "$1" 2> /dev/null)" || ac_rc=$?
        enabled_state_raw="$(timeout 10 systemctl is-enabled -- "$1" 2> /dev/null)" || en_rc=$?
        case "$ac_rc:$activity" in
            3:inactive | 4:inactive) ;;
            *)
                log_error "Cannot confirm inactivity of missing unit $1; refusing to record service state."
                return 1
                ;;
        esac
        case "$en_rc:$enabled_state_raw" in
            1:disabled | 1:not-found | 4:not-found | 1:)
                enabled_state=disabled
                unit_file_state=not-found
                ;;
            *)
                log_error "Cannot confirm disabled state of missing unit $1; refusing to record service state."
                return 1
                ;;
        esac
    fi
    CROS_CAPTURED_SVC_UNIT_FILE_STATE="$unit_file_state"
    # Export captured state for atomic commit callers (B4/B1).
    CROS_CAPTURED_SVC_NAME="$1"
    CROS_CAPTURED_SVC_COMPONENT="$2"
    CROS_CAPTURED_SVC_USER=""
    CROS_CAPTURED_SVC_WAS_ENABLED="$enabled"
    CROS_CAPTURED_SVC_WAS_ACTIVE="$active"
    CROS_CAPTURED_SVC_ENABLED_STATE="$enabled_state"
    CROS_CAPTURED_SVC_UNKNOWN="0"
    CROS_CAPTURED_SVC_REQUIRED_TARGETS=""
    export CROS_CAPTURED_SVC_NAME CROS_CAPTURED_SVC_COMPONENT CROS_CAPTURED_SVC_USER CROS_CAPTURED_SVC_WAS_ENABLED CROS_CAPTURED_SVC_WAS_ACTIVE CROS_CAPTURED_SVC_ENABLED_STATE CROS_CAPTURED_SVC_UNKNOWN CROS_CAPTURED_SVC_REQUIRED_TARGETS
    if [ "$mode" != "capture" ]; then
        sudo mkdir -p "$MANIFEST_DIR" || return 1
    fi
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, name, comp, enabled, active, enabled_state, mode, exact = sys.argv[1:9]
if enabled_state and not re.fullmatch(r"[A-Za-z0-9-]+", enabled_state):
    print(f"Error: invalid enabled_state {enabled_state!r} for service record of {name}", file=sys.stderr)
    sys.exit(1)
data = load_for_write_or_exit(mp, capture=mode == "capture")
validate_records_components_global(data, mp, 1)
data.setdefault("services", [])
existing = checked_service(data, name, comp, "")
if existing and existing.get("state_unknown"):
    print(f"Error: service record for {name} has unknown pre-install state; refusing to continue.", file=sys.stderr)
    sys.exit(1)
if existing is None:
    rec = {
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1"
    }
    if enabled_state:
        rec["enabled_state"] = enabled_state
    if ec_battery_service(rec):
        rec["unit_file_state"] = exact
    data["services"].append(rec)
else:
    pending = existing.get("rollback_phase")
    if pending:
        print(f"Error: service record for {name} (component {comp}) has pending rollback phase {pending!r}; complete the previous uninstall/rollback before reinstalling. If rollback was completed manually, repair or remove the record, then rerun.", file=sys.stderr)
        sys.exit(1)
if mode == "capture":
    sys.exit(0)
if existing is None:
    save_or_exit(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" "$enabled_state" "$mode" "$unit_file_state" || return 1
}

manifest_add_service_user() {
    # $1=unit $2=component $3=user [$4=mode: commit|capture] [$5=required_target]
    # — record the enable/active state of a per-user systemd unit
    # (systemctl --user on the target user's bus) at install time so
    # rollback can restore it on uninstall. The record carries the
    # optional "user" field of the shared #48 schema (absent on system
    # records). First record for (name, component, user) wins: a
    # reinstall must not overwrite the state captured at the original
    # install. Capture goes through the owner's bus with an explicit
    # runtime dir (sudo strips XDG_RUNTIME_DIR, so relying on the
    # caller's environment would talk to the wrong/no user manager):
    #   sudo -u <user> env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/<uid> systemctl --user ...
    # Bus reachability is probed directly (systemctl --user
    # show-environment rc) BEFORE probing the unit — never inferred
    # from error text, whose wording varies by systemd version/locale.
    # Capture fails before mutation on an unavailable bus or ambiguous
    # state. A failed cat additionally requires an explicit not-found
    # LoadState, plus a confirmed disabled/absent and inactive result.
    # mode=capture: perform ALL validation/capture exactly as commit mode
    # (including unknown fail-closed), set CROS_CAPTURED_SVC_* globals for
    # an atomic commit, and run manifest validation/existing-record checks
    # without mkdir or any manifest write. mode=commit (default): existing
    # behavior (capture + write).
    # required_target (optional): absolute path to a file dependency
    # deployed alongside the service (e.g. helper script). When set,
    # stored as required_targets in the service record so rollback
    # refuses to remove the dependency while this service is pending.
    local unit="${1:-}" component="${2:-}" user="${3:-}" mode="${4:-commit}" required_target="${5:-}"
    if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_error "Invalid user '$user' for user service record of $unit; refusing to record it."
        [ -n "$user" ] || return 4
        return 1
    fi
    if ! [[ "$unit" =~ ^[A-Za-z0-9_.@:-]+$ ]] || [[ "$unit" == -* ]]; then
        log_error "Invalid unit '$unit' for user service record (component $component, user $user); refusing to record it."
        [ -n "$unit" ] || return 4
        return 1
    fi
    if ! [[ "$component" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]]; then
        log_error "Invalid component '$component' for user service record of $unit (user $user); refusing to record it."
        [ -n "$component" ] || return 4
        return 1
    fi
    if [ -n "$required_target" ]; then
        case "$required_target" in
            *$'\n'* | *$'\r'* | *[[:cntrl:]]*)
                log_error "Invalid required_target for user service record of $unit (user $user): contains control characters; refusing to record it."
                return 1
                ;;
        esac
        if [[ "$required_target" != /* ]]; then
            log_error "Invalid required_target '$required_target' for user service record of $unit (user $user): must be an absolute path; refusing to record it."
            return 1
        fi
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record user service state: $unit for user $user"
        return 0
    fi
    local -a id_cmd=(id -u "$user")
    if command -v timeout > /dev/null 2>&1; then
        id_cmd=(timeout --kill-after=2s 5s "${id_cmd[@]}")
    fi
    local uid=""
    uid="$("${id_cmd[@]}" 2> /dev/null)" || uid=""
    local enabled=0 active=0 unknown=0 enabled_state="" enabled_state_raw=""
    if ! [[ "$uid" =~ ^[0-9]+$ ]]; then
        unknown=1
        log_warn "Cannot determine UID for user '$user'; capture aborted. Check the user manager and retry."
    else
        local -a user_systemctl=(sudo -u "$user" env -u DBUS_SESSION_BUS_ADDRESS "XDG_RUNTIME_DIR=/run/user/$uid" systemctl --user)
        if command -v timeout > /dev/null 2>&1; then
            user_systemctl=(timeout --kill-after=2s 5s "${user_systemctl[@]}")
        fi
        # Probe bus reachability directly (rc only; stderr text is
        # kept for the warning log, never classified on).
        local probe_err="" probe_rc=0
        probe_err="$("${user_systemctl[@]}" show-environment 2>&1 > /dev/null)" || probe_rc=$?
        if [ "$probe_rc" -ne 0 ]; then
            unknown=1
            log_warn "User bus for '$user' unavailable while capturing $unit state (show-environment failed${probe_err:+: $probe_err}); capture aborted. Check the user manager and retry."
        else
            local cat_rc=0 en_rc=0 ac_rc=0 active_raw="" load_raw=""
            local postprobe_err="" postprobe_rc=0
            "${user_systemctl[@]}" cat "$unit" > /dev/null 2>&1 || cat_rc=$?
            if [ "$cat_rc" -eq 0 ]; then
                enabled_state_raw="$("${user_systemctl[@]}" is-enabled "$unit" 2> /dev/null)" || en_rc=$?
                enabled_state_raw="${enabled_state_raw%%$'\n'*}"
                enabled_state_raw="${enabled_state_raw%%$'\r'*}"
                # A timeout (124/137) on the first state query already
                # classifies the capture as unknown below, so skip the
                # second query instead of spending another timeout on it.
                if [ "$en_rc" -ne 124 ] && [ "$en_rc" -ne 137 ]; then
                    active_raw="$("${user_systemctl[@]}" is-active "$unit" 2> /dev/null)" || ac_rc=$?
                fi
                if [ "$en_rc" -eq 0 ]; then
                    enabled=1
                fi
                if [ "$ac_rc" -eq 0 ]; then
                    active=1
                fi
                if [ "$en_rc" -eq 124 ] || [ "$en_rc" -eq 137 ] || [ "$ac_rc" -eq 124 ] || [ "$ac_rc" -eq 137 ]; then
                    # timeout(1) killed a state query (rc 124 for TERM,
                    # 137 when --kill-after had to SIGKILL): the unit
                    # exists (cat succeeded) but its state was not
                    # observed, so do not guess false.
                    unknown=1
                    enabled=0
                    active=0
                    enabled_state=""
                    log_warn "Timed out capturing enabled/active state of $unit for user '$user'; capture aborted. Check the user manager and retry."
                elif [ "$en_rc" -ge 128 ] || [ "$ac_rc" -ge 128 ]; then
                    # rc >= 128 not from a timeout above is death by
                    # signal (128+signum): legitimate is-enabled/
                    # is-active rcs are small, so the state was not
                    # observed — unknown directly, with no post-query
                    # re-probe.
                    unknown=1
                    enabled=0
                    active=0
                    enabled_state=""
                    log_warn "Capturing enabled/active state of $unit for user '$user' died by signal (is-enabled rc=$en_rc, is-active rc=$ac_rc); capture aborted. Check the user manager and retry."
                elif [ "$en_rc" -ne 0 ] || [ "$ac_rc" -ne 0 ]; then
                    # Either query returned a small nonzero rc
                    # (disabled/inactive as far as it reported) — but
                    # the bus may have died between cat and that query,
                    # making it fail for the wrong reason. Only trust
                    # the recorded values when a post-query
                    # show-environment re-probe still reaches the bus;
                    # if it fails (incl. timeout), the state was not
                    # observed — unknown, resetting both flags false.
                    # Uniform either-nonzero probing (rather than
                    # exempting en-nonzero/ac-rc0, which the later rc0
                    # corroborates) keeps this simple; both rc0 needs
                    # no re-probe.
                    postprobe_err="$("${user_systemctl[@]}" show-environment 2>&1 > /dev/null)" || postprobe_rc=$?
                    if [ "$postprobe_rc" -ne 0 ]; then
                        unknown=1
                        enabled=0
                        active=0
                        enabled_state=""
                        log_warn "User bus for '$user' became unavailable while capturing $unit state (post-query show-environment re-probe failed${postprobe_err:+: $postprobe_err} after is-enabled/is-active returned nonzero (is-enabled rc=$en_rc, is-active rc=$ac_rc)); capture aborted. Check the user manager and retry."
                    else
                        case "$enabled_state_raw" in
                            enabled)
                                enabled_state="enabled"
                                enabled=1
                                ;;
                            disabled | not-found)
                                enabled_state="disabled"
                                enabled=0
                                ;;
                            static | indirect | generated | transient | masked | masked-runtime | linked | linked-runtime | alias | bad)
                                log_error "Refusing to record service state for $unit (user '$user'): unsupported systemd is-enabled state '$enabled_state_raw' (resolve it manually before installing)."
                                return 1
                                ;;
                            *)
                                log_error "Refusing to record service state for $unit (user '$user'): unrecognized systemd is-enabled state '${enabled_state_raw:-<empty>}' (refusing before mutation)."
                                return 1
                                ;;
                        esac
                    fi
                else
                    case "$enabled_state_raw" in
                        enabled)
                            enabled_state="enabled"
                            enabled=1
                            ;;
                        disabled | not-found)
                            enabled_state="disabled"
                            enabled=0
                            ;;
                        static | indirect | generated | transient | masked | masked-runtime | linked | linked-runtime | alias | bad)
                            log_error "Refusing to record service state for $unit (user '$user'): unsupported systemd is-enabled state '$enabled_state_raw' (resolve it manually before installing)."
                            return 1
                            ;;
                        *)
                            log_error "Refusing to record service state for $unit (user '$user'): unrecognized systemd is-enabled state '${enabled_state_raw:-<empty>}' (refusing before mutation)."
                            return 1
                            ;;
                    esac
                fi
            else
                # Only trust a negative result after checking the bus again.
                local reprobe_err="" reprobe_rc=0
                reprobe_err="$("${user_systemctl[@]}" show-environment 2>&1 > /dev/null)" || reprobe_rc=$?
                if [ "$reprobe_rc" -ne 0 ]; then
                    unknown=1
                    log_warn "User bus for '$user' became unavailable while capturing $unit state (show-environment re-probe failed${reprobe_err:+: $reprobe_err} after cat failed); capture aborted. Check the user manager and retry."
                else
                    enabled_state_raw="$("${user_systemctl[@]}" is-enabled "$unit" 2> /dev/null)" || en_rc=$?
                    enabled_state_raw="${enabled_state_raw%%$'\n'*}"
                    enabled_state_raw="${enabled_state_raw%%$'\r'*}"
                    # A timeout (124/137) on the first cross-check
                    # query already classifies the capture as unknown
                    # below, so skip the second query instead of
                    # spending another timeout on it (mirrors the
                    # cat-ok path above).
                    if [ "$en_rc" -ne 124 ] && [ "$en_rc" -ne 137 ]; then
                        active_raw="$("${user_systemctl[@]}" is-active "$unit" 2> /dev/null)" || ac_rc=$?
                    fi
                    if [ "$en_rc" -eq 124 ] || [ "$en_rc" -eq 137 ] || [ "$ac_rc" -eq 124 ] || [ "$ac_rc" -eq 137 ]; then
                        unknown=1
                        enabled_state=""
                        log_warn "Timed out cross-checking $unit state for user '$user' after cat failed; capture aborted. Check the user manager and retry."
                    elif [ "$en_rc" -ge 128 ] || [ "$ac_rc" -ge 128 ]; then
                        # Signal death (128+signum, not a timeout): the
                        # state was not observed — unknown directly.
                        unknown=1
                        enabled_state=""
                        log_warn "Cross-checking $unit state for user '$user' after cat failed died by signal (is-enabled rc=$en_rc, is-active rc=$ac_rc); capture aborted. Check the user manager and retry."
                    elif [ "$en_rc" -eq 0 ] || [ "$ac_rc" -eq 0 ]; then
                        unknown=1
                        enabled_state=""
                        log_warn "systemctl cat failed for $unit (user '$user') but is-enabled/is-active report it enabled/active, so the capture raced a transient bus/unit change; capture aborted. Check the user manager and retry."
                    else
                        # Both nonzero small rcs: trust known-absent only
                        # if the bus is still reachable on a post-query
                        # re-probe; a failed re-probe (incl. timeout)
                        # means the state was not observed — unknown.
                        postprobe_err="$("${user_systemctl[@]}" show-environment 2>&1 > /dev/null)" || postprobe_rc=$?
                        if [ "$postprobe_rc" -ne 0 ]; then
                            unknown=1
                            enabled_state=""
                            log_warn "User bus for '$user' became unavailable while capturing $unit state (post-query show-environment re-probe failed${postprobe_err:+: $postprobe_err} after cat failed and is-enabled/is-active reported disabled/inactive); capture aborted. Check the user manager and retry."
                        else
                            case "$enabled_state_raw" in
                                enabled)
                                    enabled_state="enabled"
                                    enabled=1
                                    ;;
                                # v252 reports a missing unit with rc 1 and no
                                # stdout. Only accept it after the independent
                                # LoadState and inactivity checks below.
                                disabled | not-found | "")
                                    enabled_state="disabled"
                                    enabled=0
                                    ;;
                                static | indirect | generated | transient | masked | masked-runtime | linked | linked-runtime | alias | bad)
                                    log_error "Refusing to record service state for $unit (user '$user'): unsupported systemd is-enabled state '$enabled_state_raw' (resolve it manually before installing)."
                                    return 1
                                    ;;
                                *)
                                    log_error "Refusing to record service state for $unit (user '$user'): unrecognized systemd is-enabled state '${enabled_state_raw:-<empty>}' (refusing before mutation)."
                                    return 1
                                    ;;
                            esac
                            active=0
                        fi
                    fi
                fi
            fi
        fi
    fi
    if [ "$unknown" -eq 0 ]; then
        if [ "$cat_rc" -eq 0 ]; then
            case "$en_rc:$enabled_state_raw" in
                0:enabled | 1:disabled) ;;
                *) unknown=1 ;;
            esac
            case "$ac_rc:$active_raw" in
                0:active | 3:inactive) ;;
                *) unknown=1 ;;
            esac
        else
            load_raw="$("${user_systemctl[@]}" show "$unit" --property=LoadState --value 2> /dev/null)" || unknown=1
            [ "$load_raw" = not-found ] || unknown=1
            case "$en_rc:$enabled_state_raw" in
                1:disabled | 4:not-found | 1:not-found) ;;
                1:) case "$cat_rc" in
                    1 | 4) ;;
                    *) unknown=1 ;;
                esac ;;
                *) unknown=1 ;;
            esac
            case "$ac_rc:$active_raw" in
                3:inactive | 4:inactive) ;;
                *) unknown=1 ;;
            esac
        fi
    fi
    if [ "$unknown" -eq 1 ]; then
        log_error "Cannot reliably capture pre-existing service state for $unit (user '$user'); refusing to mutate service state before a rollback baseline is known. Ensure the user manager is reachable, then rerun."
        return 1
    fi
    # Expose captured state for atomic commit helpers (B1): callers can
    # capture (no write) then commit service+file records in one manifest
    # transaction so a failed capture never leaves a file record behind.
    CROS_CAPTURED_SVC_NAME="$unit"
    CROS_CAPTURED_SVC_COMPONENT="$component"
    CROS_CAPTURED_SVC_USER="$user"
    CROS_CAPTURED_SVC_WAS_ENABLED="$enabled"
    CROS_CAPTURED_SVC_WAS_ACTIVE="$active"
    CROS_CAPTURED_SVC_ENABLED_STATE="$enabled_state"
    CROS_CAPTURED_SVC_UNKNOWN="$unknown"
    CROS_CAPTURED_SVC_REQUIRED_TARGETS="$required_target"
    # Bound the writer subprocesses (pre-mutation/atomic write is safe
    # to time out) with timeout(1) when available; the whole rollback
    # invocation is never wrapped this way.
    if [ "$mode" != "capture" ]; then
        local -a mkdir_cmd=(sudo mkdir -p "$MANIFEST_DIR")
        if command -v timeout > /dev/null 2>&1; then
            mkdir_cmd=(timeout --kill-after=2s 10s "${mkdir_cmd[@]}")
        fi
        "${mkdir_cmd[@]}" || return 1
    fi
    # The python writer's stderr is captured (stdout discarded) so a
    # dedup-hit note can be surfaced via log_warn below instead of
    # leaking raw, and so the bash warnings above never assert
    # "recorded as unknown" before the first-record-wins outcome is
    # known. Corrupt-manifest errors are re-emitted via log_error.
    # mode=capture: runs the same validation/existing-record checks but
    # skips the manifest write (and mkdir above).
    local py_err="" py_rc=0
    local -a py_cmd=(sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, name, comp, enabled, active, user, unknown, enabled_state = sys.argv[1:9]
mode = sys.argv[9] if len(sys.argv) > 9 else "commit"
required_target = sys.argv[10] if len(sys.argv) > 10 else ""
if mode not in ("commit", "capture"):
    print(f"Error: invalid manifest_add_service_user mode {mode!r}", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[a-z_][a-z0-9_-]*", user or ""):
    print(f"Error: invalid user {user!r} for service record of {name}", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9_.@:-]+", name or "") or name.startswith("-"):
    print(f"Error: invalid unit {name!r} for service record (component {comp!r}, user {user})", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9._][A-Za-z0-9._-]*", comp or ""):
    print(f"Error: invalid component {comp!r} for service record of {name} (user {user})", file=sys.stderr)
    sys.exit(1)
if enabled_state and not re.fullmatch(r"[A-Za-z0-9-]+", enabled_state):
    print(f"Error: invalid enabled_state {enabled_state!r} for service record of {name} (user {user})", file=sys.stderr)
    sys.exit(1)
if required_target:
    if any(c in required_target for c in ("\n", "\r")) or any(ord(c) < 32 or ord(c) == 127 for c in required_target):
        print(f"Error: invalid required_target for service record of {name} (user {user}): contains control characters", file=sys.stderr)
        sys.exit(1)
    if not required_target.startswith("/"):
        print(f"Error: invalid required_target {required_target!r} for service record of {name} (user {user}): must be an absolute path", file=sys.stderr)
        sys.exit(1)
data = load_for_write_or_exit(mp, capture=mode == "capture")
validate_records_components_global(data, mp, 1)
data.setdefault("services", [])
existing = checked_service(data, name, comp, user)
if existing is not None:
    if existing.get("state_unknown") is True:
        print(f"Error: existing service record for {name} (component {comp}, user {user}) has unknown pre-install state; refusing to continue because rollback cannot safely restore service state. Repair or remove the record manually, then rerun.", file=sys.stderr)
        sys.exit(1)
    pending = existing.get("rollback_phase")
    if pending:
        print(f"Error: service record for {name} (component {comp}, user {user}) has pending rollback phase {pending!r}; complete the previous uninstall/rollback before reinstalling. If rollback was completed manually, repair or remove the record, then rerun.", file=sys.stderr)
        sys.exit(1)
    # Dedup hit: first record wins.
    print(f"Note: service record for {name} (component {comp}, user {user}) already exists; keeping the first record (first record wins) and ignoring the newly captured state.", file=sys.stderr)
else:
    if unknown == "1":
        print(f"Error: refusing to persist unknown pre-install service state for {name} (component {comp}, user {user}); capture a known baseline before mutation.", file=sys.stderr)
        sys.exit(1)
    rec = {
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1",
        "user": user
    }
    if enabled_state:
        rec["enabled_state"] = enabled_state
    if required_target:
        rec["required_targets"] = [required_target]
    data["services"].append(rec)
# mode=capture: validation/existing-record checks passed; do not
# mkdir or write the manifest. The caller will commit atomically with
# the file record.
if mode == "capture":
    sys.exit(0)
if existing is None:
    save_or_exit(mp, data)
' "$MANIFEST_FILE" "$unit" "$component" "$enabled" "$active" "$user" "$unknown" "$enabled_state" "$mode" "$required_target")
    if command -v timeout > /dev/null 2>&1; then
        py_cmd=(timeout --kill-after=2s 10s "${py_cmd[@]}")
    fi
    py_err="$("${py_cmd[@]}" 2>&1 > /dev/null)" || py_rc=$?
    if [ "$py_rc" -ne 0 ]; then
        if [ -n "$py_err" ]; then
            log_error "$py_err"
        fi
        return 1
    fi
    if [ -n "$py_err" ]; then
        log_warn "Manifest writer note for user service record of $unit: $py_err"
    fi
}

group_contains_member() {
    # $1=group $2=user; 0 = member, 1 = not a member, 2 = lookup failed.
    # Capture id -nG first: a pipeline would lose id's status, and a failed
    # lookup must never be read as "not a member".
    local out="" rc=0 grc=0
    out="$(id -nG "$2" 2> /dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return 2
    fi
    # -F: group names are literal; a regex metachar must not false-match.
    printf '%s\n' "$out" | tr ' ' '\n' | grep -Fqx -- "$1" || grc=$?
    case "$grc" in
        0) return 0 ;;
        1) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_add_group() {
    # $1=group $2=user $3=component [$4=was_member override: 0/1] — record
    # whether the user was already a member of the group BEFORE we added
    # them (snapshot it before usermod), so uninstall only removes
    # memberships we created. First record wins: a reinstall must not
    # overwrite the membership state captured at the original install.
    [ -z "${2:-}" ] || [ "$2" = "root" ] && return 0
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record group: ${2:-}@${1:-}"
        return 0
    }
    if [ -z "${1:-}" ] || [ -z "${3:-}" ]; then
        log_error "manifest_add_group requires a group and component."
        return 4
    fi
    # ${4:-} (not ${4:-0}): an omitted override must still snapshot, or the
    # caller's pre-add membership check is dead.
    local was_member="${4:-}"
    # Probe the recorded state BEFORE querying live membership (mirrors
    # manifest_add_service): a valid matching record means first-wins, so
    # return without an id -nG query that could fail on a reinstall; an
    # untrusted/malformed matching record (or manifest) refuses here,
    # exactly as the writer below refuses it, without querying or writing.
    # Global ownership preflight first so an unrelated corrupt record
    # aborts before either path.
    if ! manifest_records_components_preflight; then
        log_error "Install manifest for $2@$1 is corrupt/unreadable; refusing to record group membership."
        return 1
    fi
    local rec_rc=0
    manifest_group_recorded "$1" "$2" "$3" commit || rec_rc=$?
    if [ "$rec_rc" -eq 0 ]; then
        return 0
    fi
    if [ "$rec_rc" -ne 1 ]; then
        log_error "Cannot trust the recorded group state for $2@$1; refusing to record membership."
        return 1
    fi
    if [ "$was_member" != "0" ] && [ "$was_member" != "1" ]; then
        local qrc=0
        group_contains_member "$1" "$2" || qrc=$?
        if [ "$qrc" -eq 2 ]; then
            log_error "Cannot determine whether '$2' is already in group '$1'; refusing to record membership."
            return 1
        fi
        # qrc 0 = member; the recorded flag is 1 for a member.
        if [ "$qrc" -eq 0 ]; then
            was_member=1
        else
            was_member=0
        fi
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Group membership for $2@$1 will not be restored on uninstall."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, group, user, comp, member = sys.argv[1:6]
if not valid_user(user):
    print(f"Error: invalid user {user!r} for group {group}", file=sys.stderr)
    sys.exit(1)
data = load_for_write_or_exit(mp)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
validate_records_components_global(data, mp, 1)

def is_match(g):
    return isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp

matching = [g for g in data["groups"] if is_match(g)]
# Fail closed on a matching malformed record: it may be the only copy of the
# pre-install state, so never replace it with live installer-created state.
if any(not valid_group(g) for g in matching):
    print(f"Error: install manifest {mp}: matching group record for {user}@{group} is malformed; refusing to overwrite it with live state.", file=sys.stderr)
    sys.exit(1)
if len(matching) > 1:
    print(f"Error: install manifest {mp}: duplicate group records for {user}@{group} ({comp}); refusing to overwrite them with live state.", file=sys.stderr)
    sys.exit(1)
if matching:
    # first record wins: the recorded pre-install state stays untouched
    sys.exit(0)
data["groups"].append({
    "group": group, "user": user, "component": comp,
    "was_member": member == "1"
})
save_or_exit(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$3" "$was_member" || return 1
}

manifest_group_recorded() {
    # $1=group $2=user $3=component; returns 0 when exactly one matching
    # VALID group record exists, 1 otherwise, 2 when a matching record is
    # malformed, more than one valid record matches, or the manifest
    # cannot be trusted - a caller must not read 2 as "none".
    # Python rc3 (unreadable, even after the sudo -n retry) is mapped to
    # the documented 2 here, as in manifest_recorded_backup.
    local rc=0
    if ! command -v python3 > /dev/null 2>&1; then
        return 2
    fi
    manifest_python "$_MANIFEST_PY_HELPERS"'
mp, group, user, comp = sys.argv[1:5]
data = load_for_first_wins_probe(mp, sys.argv[5])
# Global non-object record rejection (see manifest_service_record_state):
# refuse an untrustworthy manifest before a writer or live query.
reject_non_object_records(data, mp, 2)
valid_matches = 0
for g in data.get("groups", []):
    if isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp:
        if not valid_group(g):
            sys.exit(2)
        valid_matches += 1
if valid_matches > 1:
    sys.exit(2)
sys.exit(0 if valid_matches else 1)
' "$MANIFEST_FILE" "$1" "$2" "$3" "${4:-read}" || rc=$?
    case "$rc" in
        0 | 1) return "$rc" ;;
        *) return 2 ;;
    esac
}

manifest_remove_group_record() {
    # $1=group $2=user $3=component - drop a group record WITHOUT touching
    # the system (no gpasswd). Used to undo a just-written record when the
    # membership change it described failed, and by the uninstall cleanup.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would remove group record: ${2:-}@${1:-} (${3:-})"
        return 0
    fi
    if [ -z "${1:-}" ] || [ -z "${2:-}" ] || [ -z "${3:-}" ]; then
        log_error "manifest_remove_group_record requires a group, user and component."
        return 4
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; cannot remove group record for $2@$1."
        return 1
    fi
    if ! manifest_records_components_preflight; then
        log_error "Install manifest for $2@$1 is corrupt/unreadable; refusing to remove group record."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, group, user, comp = sys.argv[1:5]
data = load_for_write_or_exit(mp)
validate_records_components_global(data, mp, 1)
groups = data.get("groups", [])
matching = [g for g in groups if isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp]
if any(not valid_group(g) for g in matching):
    # Like the writers: a matching malformed record may be the only copy
    # of the pre-install state, so never silently delete it here.
    print(f"Error: install manifest {mp}: matching group record for {user}@{group} is malformed; refusing to remove it.", file=sys.stderr)
    sys.exit(1)
if len(matching) > 1:
    # Ambiguous corrupt state: deleting all matches would silently pick a
    # winner, so keep every duplicate for manual repair.
    print(f"Error: install manifest {mp}: duplicate group records for {user}@{group} ({comp}); refusing to remove them.", file=sys.stderr)
    sys.exit(1)
remaining = [g for g in groups if not (isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp)]
if remaining != groups:
    data["groups"] = remaining
    save_or_exit(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$3"
}

remove_group_membership() {
    # $1=group $2=user $3=component [$4=strict: "0" downgrades a gpasswd
    # failure to warn+rc0 (record kept); any other value (incl. omitted)
    # propagates it as rc1 — the #54 default, which callers capturing
    # `|| rc=1` rely on. Explicit strictness stays accepted for callers
    # (EC uninstall passes 1) that must not silently lose the failure.
    # Call AFTER rollback_component (so udev rules are gone and the
    # reference check is accurate).
    local strict="${4:-1}"
    [ -z "${2:-}" ] || [ "$2" = "root" ] && return 0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would evaluate group membership removal: ${2:-}@${1:-}"
        return 0
    fi
    if [ -z "${1:-}" ] || [ -z "${3:-}" ]; then
        log_error "remove_group_membership requires a group and component."
        return 4
    fi
    local absent_rc=0
    manifest_path_absent || absent_rc=$?
    if [ "$absent_rc" -eq 0 ]; then
        return 0
    fi
    if [ "$absent_rc" -eq 2 ]; then
        # Cannot prove the manifest is absent: never treat that as a no-op.
        log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); refusing to change group membership."
        return 1
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_error "python3 not found; cannot evaluate group membership from the install manifest."
        return 1
    fi
    # Only remove membership if WE recorded adding it (user was not already
    # a member before our install).
    # Reader exit codes: 0 = we added the membership, 1 = was already a
    # member, 4 = no matching record (distinct from 1: nothing was ever
    # recorded for this group/user/component tuple), 2 = corrupt manifest,
    # 3 = unreadable (both abort loudly instead of treating the manifest
    # as "was already a member" and silently keeping state). Every entry
    # is validated first: a manifest that rollback_component would refuse
    # must not drive gpasswd either.
    local ours_rc=0
    manifest_python "$_MANIFEST_PY_HELPERS"'
mp, group, user, comp = sys.argv[1:5]
data = load_or_exit(mp)
try:
    validate_entries(data)
except ValueError as e:
    print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
    sys.exit(2)
# Scan ALL matches (defense in depth if validate_entries ever stops
# dup-checking): more than one match is ambiguous corrupt state, never
# "the first match wins".
matching = [g for g in data.get("groups", []) if g["group"] == group and g["user"] == user and g["component"] == comp]
if len(matching) > 1:
    print(f"Error: corrupt install manifest {mp}: duplicate group record for component {comp!r} group {group!r} user {user!r}", file=sys.stderr)
    sys.exit(2)
if matching:
    sys.exit(0 if not matching[0]["was_member"] else 1)
# distinct from 1 ("was already a member"): nothing recorded for this tuple
sys.exit(4)
' "$MANIFEST_FILE" "$1" "$2" "$3" || ours_rc=$?
    if [ "$ours_rc" -eq 4 ]; then
        log_info "No group record for $2@$1; nothing to do."
        return 0
    fi
    if [ "$ours_rc" -eq 1 ]; then
        log_info "User '$2' was already in group '$1' before install; keeping membership."
        return 0
    fi
    if [ "$ours_rc" -eq 3 ]; then
        log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); refusing to change group membership."
        return 1
    fi
    if [ "$ours_rc" -ne 0 ]; then
        log_error "Refusing to change group membership based on corrupt install manifest at $MANIFEST_FILE; fix or remove it manually."
        return 1
    fi
    # Keep membership if another udev rule (e.g. from another component
    # still installed) references the group. The rules directory is
    # overridable for hermetic tests; production default is unchanged.
    local udev_rules_dir="${CROS_ENABLEMENT_UDEV_RULES_DIR:-/etc/udev/rules.d}"
    if grep -rl "GROUP=\"$1\"" "$udev_rules_dir/" 2> /dev/null | grep -q .; then
        log_info "udev rules still reference group '$1'; keeping '$2' in it."
        return 0
    fi
    # gpasswd -d runs before manifest_remove_group_record takes the
    # manifest lock; dying in between retries via stale-record cleanup.
    if sudo gpasswd -d "$2" "$1" 2> /dev/null; then
        log_info "Removed '$2' from group '$1'."
    else
        local qrc=0
        group_contains_member "$1" "$2" || qrc=$?
        case "$qrc" in
            1)
                # Proven gone (e.g. removed manually): drop the stale
                # record instead of keeping it forever.
                log_info "'$2' is no longer in group '$1'; removing the stale manifest record."
                ;;
            0)
                if [ "$strict" = "0" ]; then
                    log_warn "Could not remove '$2' from group '$1' (still a member); keeping manifest record for retry."
                    return 0
                fi
                log_error "Could not remove '$2' from group '$1' (still a member); manifest record kept so a later uninstall rerun can retry."
                return 1
                ;;
            *)
                if [ "$strict" = "0" ]; then
                    log_warn "Could not determine membership of '$2' in group '$1'; keeping manifest record for retry."
                    return 0
                fi
                log_error "Could not determine membership of '$2' in group '$1'; manifest record kept."
                return 1
                ;;
        esac
    fi
    manifest_remove_group_record "$1" "$2" "$3"
}

manifest_pending_list() {
    # Print pending EC restoration modes ("battery fan daemon_reload"
    # subset, space-separated). Missing manifest/marker prints nothing
    # and succeeds; an unreadable/corrupt manifest or a malformed
    # marker fails (rc1). EC uninstall treats failure as "pending
    # state unknown" (partial), never as "nothing pending".
    local absent_rc=0
    manifest_path_absent || absent_rc=$?
    if [ "$absent_rc" -eq 0 ]; then
        return 0
    fi
    if [ "$absent_rc" -eq 2 ]; then
        log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); cannot read pending EC restoration state."
        return 1
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_error "python3 not found; cannot read pending EC restoration state from $MANIFEST_FILE."
        return 1
    fi
    local rc=0
    manifest_python "$_MANIFEST_PY_HELPERS"'
data, kind, detail = load_manifest(sys.argv[1])
if kind == "absent":
    sys.exit(0)
if kind == "unreadable":
    sys.exit(3)
if kind == "corrupt":
    print(f"Error: corrupt install manifest {sys.argv[1]}: {detail}" + _diag_suffix(sys.argv[1]), file=sys.stderr)
    sys.exit(2)
pending = data.get("pending_ec_restoration")
if pending is None:
    sys.exit(0)
if not isinstance(pending, dict):
    print(f"Error: corrupt install manifest {sys.argv[1]}: pending_ec_restoration is not an object", file=sys.stderr)
    sys.exit(2)
print(" ".join(m for m in ("battery", "fan", "daemon_reload") if pending.get(m)))
' "$MANIFEST_FILE" || rc=$?
    case "$rc" in
        0) return 0 ;;
        *)
            # rc3 after the sudo -n retry (or any unexpected failure):
            # pending state is unknown, which must not read as "none".
            if [ "$rc" -eq 3 ]; then
                log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); cannot read pending EC restoration state."
            fi
            return 1
            ;;
    esac
}

manifest_pending_set() {
    # $1=battery $2=fan $3=daemon_reload (0/1) — replace the pending-state
    # marker with exactly the true modes, removing the key when none
    # remain. Loaded manifest data is rewritten with every other
    # top-level key preserved (the #54 writers load the whole document
    # and save_or_exit dumps it back, so pending_ec_restoration — and
    # any other unknown key — survives every writer and the rollback
    # rewrites); a corrupt manifest fails without modification.
    # All three flags are required 0/1 (rc4 before any write): an empty
    # or bogus flag must never silently read as 0 and clear the marker.
    local battery="${1:-}" fan="${2:-}" daemon_reload="${3:-}"
    if [ "$battery" != "0" ] && [ "$battery" != "1" ]; then
        log_error "manifest_pending_set requires the battery flag to be 0 or 1."
        return 4
    fi
    if [ "$fan" != "0" ] && [ "$fan" != "1" ]; then
        log_error "manifest_pending_set requires the fan flag to be 0 or 1."
        return 4
    fi
    if [ "$daemon_reload" != "0" ] && [ "$daemon_reload" != "1" ]; then
        log_error "manifest_pending_set requires the daemon_reload flag to be 0 or 1."
        return 4
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; cannot record pending EC restoration state in $MANIFEST_FILE."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo env DRY_RUN="${DRY_RUN:-0}" python3 -c "$_MANIFEST_PY_HELPERS"'
mp = sys.argv[1]
data = load_for_write_or_exit(mp)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
pending = {}
for mode, flag in (("battery", sys.argv[2]), ("fan", sys.argv[3]), ("daemon_reload", sys.argv[4])):
    if flag == "1":
        pending[mode] = True
if pending:
    data["pending_ec_restoration"] = pending
else:
    data.pop("pending_ec_restoration", None)
save_or_exit(mp, data)
' "$MANIFEST_FILE" "$battery" "$fan" "$daemon_reload"
}

manifest_has_ec_records_or_services() {
    # Return 0 if any ec file/service/group record remains, 1 if none
    # (or no manifest), 2 if the manifest cannot be read/trusted. Group
    # records count: a daemon-reload-only retry must not report clean
    # success while a plugdev membership removal is still owed.
    local absent_rc=0
    manifest_path_absent || absent_rc=$?
    case "$absent_rc" in
        0) return 1 ;;
        2) return 2 ;;
    esac
    if ! command -v python3 > /dev/null 2>&1; then
        return 2
    fi
    local rc=0
    manifest_python "$_MANIFEST_PY_HELPERS"'
data = load_or_exit(sys.argv[1])
found = any("ec" in components_owners(r) for r in data.get("records", []))
found = found or any(isinstance(s, dict) and s.get("component") == "ec" for s in data.get("services", []))
found = found or any(isinstance(g, dict) and g.get("component") == "ec" for g in data.get("groups", []))
sys.exit(0 if found else 1)
' "$MANIFEST_FILE" || rc=$?
    case "$rc" in
        0) return 0 ;;
        1) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_ec_ownership() {
    # Print "<svc_owned> <util_owned> <util_file_owned>" (each 0/1)
    # for the EC battery service and the installed c640-ec-control
    # utility, determined from the manifest BEFORE any mutation:
    #   svc_owned: an ec service record for c640-battery-limit.service
    #     or an ec file record for the configured unit path ($2).
    #     Pending modes NEVER imply
    #     svc ownership: when a retry has no service record left, the
    #     prior policy was already restored (or there never was a
    #     service), so disabling on pending alone would undo an
    #     intentional restored service.
    #   util_owned: an ec file record for the configured controller
    #     path ($1), or a pending battery/fan mode (pending
    #     battery/fan still implies the utility may be needed to
    #     finish the restoration).
    #   util_file_owned: ONLY the ec file record for
    #     /c640-ec-control (never pending). The uninstall executor
    #     choice needs this distinction: with the file record still
    #     present the binary at the fixed installed path is the
    #     installer-owned utility and may execute, but a pending-only
    #     retry (record already consumed by an earlier rollback) may
    #     find a restored pre-install binary at that same path, which
    #     must never be invoked as the installer executor.
    # Return codes: 0 = manifest readable (ownership flags may still
    # be 0 0 0 for a readable not-owned manifest), 1 = manifest missing,
    # 2 = manifest malformed/unreadable. On rc 1/2 all flags print 0:
    # ownership is unproven and callers must not mutate on it.
    local absent_rc=0
    manifest_path_absent || absent_rc=$?
    case "$absent_rc" in
        0)
            printf '0 0 0\n'
            return 1
            ;;
        2)
            printf '0 0 0\n'
            return 2
            ;;
    esac
    if ! command -v python3 > /dev/null 2>&1; then
        printf '0 0 0\n'
        return 2
    fi
    local rc=0 out=""
    out="$(manifest_python "$_MANIFEST_PY_HELPERS"'
data, kind, detail = load_manifest(sys.argv[1])
if kind == "absent":
    sys.exit(1)
if kind != "ok":
    sys.exit(2 if kind == "corrupt" else 3)
records = data.get("records", [])
services = data.get("services", [])
pending = data.get("pending_ec_restoration")
pending_battery_fan = False
if pending is not None:
    if not isinstance(pending, dict):
        sys.exit(2)
    pending_battery_fan = any(pending.get(m) for m in ("battery", "fan"))
def ec_target(path):
    key = _target_key_safe(path)
    if key is None or not os.path.isabs(path):
        return False
    return any(valid_record(r) and components_owners(r) == ["ec"]
               and not r.get("deploy_pending") and not r.get("user")
               and os.path.isabs(r["target"]) and not _record_drifted(r)
               and _target_key_safe(r["target"]) == key for r in records)
svc_owned = ec_target(sys.argv[3]) or any(
    valid_service(s) and s["component"] == "ec"
    and s["name"] == "c640-battery-limit.service" for s in services)
util_file_owned = ec_target(sys.argv[2])
util_owned = pending_battery_fan or util_file_owned
print("%d %d %d" % (1 if svc_owned else 0, 1 if util_owned else 0,
                    1 if util_file_owned else 0))
' "$MANIFEST_FILE" "${1:-/usr/local/bin/c640-ec-control}" "${2:-/etc/systemd/system/c640-battery-limit.service}")" || rc=$?
    case "$rc" in
        0)
            printf '%s\n' "$out"
            return 0
            ;;
        1)
            printf '0 0 0\n'
            return 1
            ;;
        *)
            printf '0 0 0\n'
            return 2
            ;;
    esac
}

# The configured path and mount namespace are administrator inputs.
# Verify each component before walking through it. A sticky shared parent
# such as /tmp is safe only because we also check its direct child. The
# base itself must always be private to the administrator for writes.
# All snapshots retain original ownership (cp -a) behind a private
# timestamp directory. The shared base stays readable for recovery markers.
backup_prepare_store() {
    sudo python3 -c '
import os, stat, sys
base = sys.argv[1]
parts = [p for p in base.split("/") if p and p != "."]
if not os.path.isabs(base) or not parts or ".." in parts:
    sys.exit(f"Unsafe backup base {base!r}: require an absolute non-root path without ..")
os.umask(0o022)
cursor = "/"
for i, part in enumerate(parts):
    cursor = os.path.join(cursor, part)
    try:
        os.mkdir(cursor, 0o755)
    except FileExistsError:
        pass
    st = os.lstat(cursor)
    sticky_parent = i < len(parts) - 1 and st.st_mode & stat.S_ISVTX
    if (not stat.S_ISDIR(st.st_mode) or st.st_uid not in (0, os.geteuid())
            or (st.st_mode & 0o022 and not sticky_parent)):
        sys.exit(f"Unsafe backup base {base!r}: check ownership, symlinks and permissions of {cursor!r}")
' "$BACKUP_BASE_DIR"
}

backup_file() {
    local target="$1"

    # Track the path of the backup we create so manifest_add_entry can record
    # it; without this, rollback falls back to the oldest glob match.
    BACKUP_LAST_PATH=""
    # Ancestor metadata captured for this backup (see the header
    # contract): JSON list of {path,uid,gid,mode} for the existing
    # source ancestors, or "" when not captured (dry-run, missing or
    # relative target, capture failure). Reset on every exit path
    # alongside BACKUP_LAST_PATH so a stale capture can never thread
    # into a later record.
    BACKUP_LAST_ANCESTORS_JSON=""
    [ -z "$target" ] && return 0

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $target (if exists)"
        return 0
    fi

    local absence=0
    path_absent "$target" || absence=$?
    if { [ "${2:-}" = absent ] && [ "$absence" -ne 0 ]; } || { [ "${2:-}" = regular ] && [ "$absence" -ne 1 ]; }; then
        log_error "Baseline changed before backup of $target."
        return 1
    fi
    if [ "$absence" -eq 2 ]; then
        log_error "Cannot verify whether $target exists; refusing to skip its backup."
        return 1
    fi
    if [ "$absence" -eq 1 ]; then
        local timestamp
        timestamp="$(date '+%Y%m%d_%H%M%S%N')" || return 1
        # Both staging and publication append the absolute target to a
        # new directory. Never allow either path to climb out of it.
        case "$target" in
            /*) ;;
            *)
                log_error "Refusing to back up a relative target: $target"
                return 1
                ;;
        esac
        # Normalize only the stored suffix. Keep the original source path
        # for cp and the manifest because its parents can be symlinks.
        local snapshot_suffix="$target"
        case "/$target/" in
            */../*)
                if ! snapshot_suffix="$(python3 -c '
import sys
parts = []
for part in sys.argv[1].split("/"):
    if part == "..":
        if not parts:
            sys.exit(1)
        parts.pop()
    elif part not in ("", "."):
        parts.append(part)
if not parts:
    sys.exit(1)
# Preserve trailing newlines across shell command substitution.
print("/" + "/".join(parts) + ".")
' "$target")"; then
                    log_error "Refusing to back up $target: backup path is outside the backup base."
                    return 1
                fi
                snapshot_suffix="${snapshot_suffix%.}"
                ;;
        esac
        local backup_path="$BACKUP_BASE_DIR/$timestamp$snapshot_suffix"
        if ! _backup_path_is_confined "$backup_path"; then
            local quoted_backup_path="" quoted_target=""
            printf -v quoted_backup_path '%q' "$backup_path"
            printf -v quoted_target '%q' "$target"
            log_error "Refusing to back up $quoted_target to $quoted_backup_path: backup path is outside the backup base (or python3 is unavailable to verify confinement); refusing to continue without a confined backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        # Capture source ancestor metadata as DATA (never chown the
        # backup tree — see the header contract). Identical range and
        # stat-follow semantics as the former chown loop: absolute
        # targets only, dirname(target) up to but excluding "/", only
        # existing dirs, os.stat (follow) keyed by the LOGICAL
        # ancestor path (a symlinked level records the resolved real
        # dir's uid/gid/mode — the recreated destination parent is a
        # real dir and must take the resolved dir's metadata). One
        # python3 helper emits the whole JSON list so paths with
        # tabs/newlines survive encoding; a per-ancestor OSError warns
        # (stderr) and skips that entry. A per-ancestor path that is
        # not encodable as UTF-8 (a non-UTF8 ancestor name, decoded
        # with surrogateescape) likewise warns and skips only that
        # entry: UTF-8 ancestors above it are still recorded (the
        # rule is per full ancestor path, so every level at/below a
        # non-UTF8 segment is skipped while levels above it are
        # not), and the manifest writer's strict $9 encode check can
        # never reject the whole threaded list — which would abort
        # the install and delete the just-made backup, breaking the
        # warn-only contract; restore falls back per-entry for the
        # skipped level(s) instead. The cursor is normpath'd each
        # iteration (logical keying unchanged) so recorded paths are
        # normalized for targets bearing "//", "/./" or ".."
        # segments, which the rollback reader would otherwise drop.
        # A total capture failure
        # (rc!=0/empty stdout) is warn-only: the cp -a below stays the
        # fatal boundary, and the record is written without the field
        # so restore takes the legacy fallback. Capture runs BEFORE
        # mkdir/cp (source state at backup decision). python3 is
        # already a hard dependency here (_backup_path_is_confined
        # above fails closed without it).
        case "$target" in
            /*)
                local ancestors_capture="" ancestors_capture_rc=0
                local -a capture_cmd=(python3)
                if ((EUID != 0)); then capture_cmd=(sudo python3); fi
                ancestors_capture="$("${capture_cmd[@]}" -c '
import json, os, stat, sys
target = sys.argv[1]
entries = []
cursor = os.path.dirname(target) or "/"
while True:
    cursor = os.path.normpath(cursor)
    if cursor == "//":
        cursor = "/"
    if cursor != "/":
        try:
            cursor.encode("utf-8")
            st = os.stat(cursor)
        except UnicodeEncodeError as e:
            print(f"Warning: ancestor {cursor!r} for backup of {target!r} is not encodable as UTF-8: {e}; skipping its ancestor metadata", file=sys.stderr)
        except FileNotFoundError:
            pass  # Missing ancestors have no metadata to preserve.
        except OSError as e:
            print(f"Warning: could not stat ancestor {cursor!r} for backup of {target!r}: {e}; skipping its ancestor metadata", file=sys.stderr)
        else:
            if stat.S_ISDIR(st.st_mode):
                entries.append({"path": cursor, "uid": st.st_uid, "gid": st.st_gid, "mode": stat.S_IMODE(st.st_mode)})
    if cursor == "/":
        break
    nxt = os.path.dirname(cursor)
    if nxt == cursor:
        break
    cursor = nxt
print(json.dumps(entries))
' "$target")" || ancestors_capture_rc=$?
                if [ "$ancestors_capture_rc" -ne 0 ] || [ -z "$ancestors_capture" ]; then
                    log_warn "Could not capture ancestor metadata for $target; ancestor metadata not recorded, restore will fall back to the legacy recreated-parent ownership for this backup"
                    BACKUP_LAST_ANCESTORS_JSON=""
                else
                    BACKUP_LAST_ANCESTORS_JSON="$ancestors_capture"
                fi
                ;;
        esac
        # Check mkdir/cp/mv explicitly: callers invoke backup_file in an
        # OR-list (backup_file ... || return 1), which suppresses errexit
        # for the whole function body, so an unchecked failure here would
        # be logged as success and the installer would overwrite the
        # original with no backup to roll back to.
        if ! backup_prepare_store; then
            log_error "Failed to create backup directory $BACKUP_BASE_DIR; refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        # Stage under a hidden first-level component: the legacy glob
        # "$BACKUP_BASE_DIR/*/<target>" never matches a leading dot, so a
        # partial copy can never be mistaken for a real backup. A SIGKILL
        # between mktemp and cleanup can leave a .staging.* dir behind; it
        # is glob-invisible and sweeping it belongs to the crash-orphan
        # follow-up (#55), not here.
        local staging_root staging_path
        if ! staging_root="$(sudo mktemp -d "$BACKUP_BASE_DIR/.staging.XXXXXX")"; then
            log_error "Failed to create staging directory for $target; refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        staging_path="$staging_root$snapshot_suffix"
        if ! sudo mkdir -p "$(dirname "$staging_path")"; then
            sudo rm -rf -- "$staging_root"
            log_error "Failed to create staging directory for $target; refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        if ! sudo cp -a "$target" "$staging_path"; then
            sudo rm -rf -- "$staging_root"
            log_error "Failed to back up $target; refusing to overwrite the original without a backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        if [ "${2:-}" = regular ] && ! sudo python3 -c '
import os, stat, sys
st = os.lstat(sys.argv[1])
sys.exit(0 if stat.S_ISREG(st.st_mode) and st.st_size else 1)
' "$staging_path"; then
            sudo rm -rf -- "$staging_root"
            log_error "Staged backup of $target is not a nonempty regular file."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        # Fsync the staged copy before publishing it: a backup that
        # only exists in page cache must not authorize overwriting the
        # original it is supposed to protect.
        if ! backup_fsync_file "$staging_path"; then
            sudo rm -rf -- "$staging_root"
            log_error "Failed to sync the staged backup of $target to disk; refusing to overwrite the original without a durable backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        # Publish atomically under a fresh root: the timestamp can collide
        # (two backups of one target in the same second), and mkdir is the
        # atomic claim, so neither backup can overwrite the other.
        # Block traversal before publishing cp -a leaves whose original
        # owner must survive restore but must not be able to edit them.
        # Apply this to every snapshot: a system directory can contain
        # user-owned descendants, and refresh may inherit the user scope.
        local backup_root="$timestamp" n=0
        while ! sudo mkdir -m 700 "$BACKUP_BASE_DIR/$backup_root" 2> /dev/null; do
            # Only an existing root means a collision; anything else
            # (read-only/full backup dir) is a real error, not a reason to
            # spin through 1000 attempts.
            if ! sudo test -d "$BACKUP_BASE_DIR/$backup_root" 2> /dev/null; then
                sudo rm -rf -- "$staging_root"
                log_error "Failed to create backup directory $BACKUP_BASE_DIR/$backup_root for $target; refusing to continue without a backup."
                BACKUP_LAST_PATH=""
                BACKUP_LAST_ANCESTORS_JSON=""
                return 1
            fi
            n=$((n + 1))
            if [ "$n" -gt 1000 ]; then
                sudo rm -rf -- "$staging_root"
                log_error "Failed to allocate a unique backup directory for $target; refusing to continue without a backup."
                BACKUP_LAST_PATH=""
                BACKUP_LAST_ANCESTORS_JSON=""
                return 1
            fi
            backup_root="$timestamp.$n"
        done
        backup_path="$BACKUP_BASE_DIR/$backup_root$snapshot_suffix"
        if ! sudo python3 -c '
import os, sys
os.umask(0o022)
# Each published ancestor gets an explicit mode, including intermediate
# levels where makedirs otherwise inherits a potentially writable ACL.
cursor = "/"
for part in os.path.dirname(sys.argv[1]).split("/"):
    cursor = os.path.join(cursor, part)
    try:
        os.mkdir(cursor, 0o755)
    except FileExistsError:
        if not os.path.isdir(cursor):
            raise
' "$backup_path"; then
            sudo rm -rf -- "$staging_root" "$BACKUP_BASE_DIR/$backup_root"
            log_error "Failed to create backup directory for $target (expected $backup_path); refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        if ! sudo mv "$staging_path" "$backup_path"; then
            sudo rm -rf -- "$staging_root" "$BACKUP_BASE_DIR/$backup_root"
            log_error "Failed to publish backup for $target at $backup_path; refusing to overwrite the original without a backup."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        sudo rm -rf -- "$staging_root"
        if ! backup_fsync_parents "$backup_path"; then
            sudo rm -rf -- "$BACKUP_BASE_DIR/$backup_root"
            log_error "Failed to sync backup directories for $target; refusing to overwrite the original."
            BACKUP_LAST_PATH=""
            BACKUP_LAST_ANCESTORS_JSON=""
            return 1
        fi
        log_info "Backed up existing file: $target -> $backup_path"
        BACKUP_LAST_PATH="$backup_path"
    fi
}

manifest_add_entry() {
    # $1=target $2=component $3=was_existing $4=backup_path
    # [$5=refresh mode] [$6=user] [$7=require-existing]
    # $3 must be 0 or 1 (rc4 before any write, incl. dry-run), except the
    # internal require-existing merge ($7=1 with $5=0) where "" is
    # accepted and ignored (register_dependency_if_tracked).
    # Mode $5:
    #   omitted  = legacy replace/replace-baseline semantics for existing
    #              direct 4-arg callers (main compatibility);
    #   "0"      = merge preserving the first-install baseline (co-owner
    #              append, idempotent same-owner no-op skips the save);
    #   "1"      = force refresh: update was_existing/installed_at/
    #              backup_path to the newly taken backup while preserving
    #              existing co-owners (plus the caller if new).
    # With $7=1 the write only merges into an already-tracked record: if
    # no record for $1 exists when the python writer re-reads the manifest
    # it exits rc=3 before any write (and this wrapper returns 3) instead
    # of creating a new record or manifest file. Other failures return 1.
    # Records are keyed by canonical target and reference-counted by owner:
    # "components" holds the deduplicated owner list (first owner mirrored
    # in legacy "component"); an ownership-neutral sole-owner write keeps a
    # legacy record without "components" legacy (popping "components" also
    # normalizes [] to absent). A record dict unchanged by the merge skips
    # save_or_exit so reinstall stays byte-identical.
    # [$6=user: owning username for user-scoped records; empty = system]
    # [$7=require-existing: 1 = merge only into an already-tracked record]
    # [$8=removed: "" (default) applies nothing — a new record omits the
    # "removed" key entirely (pre-existing writer output byte-shape for
    # every existing caller) and a merge preserves any existing flag;
    # "true"/"false" sets the flag in the same atomic write as the
    # baseline record/co-owner merge. Any other value refuses rc=1
    # before any write (also under DRY_RUN).]
    # [$9=ancestors_json: "" (default, every pre-threaded caller)
    # applies nothing — a new record omits "ancestors" and a merge
    # preserves any existing field, EXCEPT a force refresh ($5=1),
    # which pops the field when no validated non-empty list is
    # threaded in (see the header contract). A non-empty value must
    # be a JSON list of {path,uid,gid[,mode]} entries; the python
    # writer validates it strictly (absolute path string, type-int
    # uid/gid in [0, 2^31-1], type-int mode in [0, 0o7777] when
    # present) and refuses rc=1 byte-preserving on malformed input.
    # Dry-run validates the same metadata. Legacy four-argument refresh
    # preserves existing ancestors when the caller omits metadata.]
    if [ -z "${1:-}" ] || [ -z "${2:-}" ] || [ "$#" -lt 3 ]; then
        log_error "manifest_add_entry requires a target, component and was_existing argument."
        return 4
    fi
    local target="$1"
    local component="$2"
    local was_existing="$3" # 1 = yes, 0 = created new
    local backup_path="${4:-}"
    local refresh_mode="${5-default}"
    local user="${6:-}"
    # Preserve the six-argument #46 interface. Numeric values cannot
    # name a valid user, and the new explicit form supplies $7.
    local require_existing="${7:-0}"
    if [ "$#" -eq 6 ] && { [ "$user" = 1 ] || [ "$user" = 0 ]; }; then
        require_existing="$user"
        user=""
    fi
    # was_existing is the rollback decision (restore-original vs delete):
    # empty/bogus must never coerce to false and mint an empty-backup
    # record for a pre-existing file. The sole legal empty form is the
    # require-existing merge above, which ignores $3 entirely.
    case "$was_existing" in
        0 | 1) ;;
        "")
            if [ "$require_existing" = "1" ] && [ "$refresh_mode" = "0" ]; then
                : # legal internal merge: record must exist, $3 ignored
            else
                log_error "manifest_add_entry requires a was_existing argument of 0 or 1 for $target (component $component); got an empty value."
                return 4
            fi
            ;;
        *)
            local quoted_was_existing=""
            printf -v quoted_was_existing '%q' "$was_existing"
            log_error "Invalid was_existing $quoted_was_existing for manifest record of $target (component $component); refusing to record it (expected 0 or 1)."
            return 4
            ;;
    esac
    local quoted_user="" quoted_target=""
    # See backup_file_manifest_aware: =~ ^...$ matches before a
    # trailing newline, so reject control chars explicitly first.
    case "$user" in
        *$'\n'* | *$'\r'* | *[[:cntrl:]]*)
            printf -v quoted_user '%q' "$user"
            printf -v quoted_target '%q' "$target"
            log_error "Invalid user $quoted_user for manifest record of $quoted_target; refusing to record it."
            return 1
            ;;
    esac
    if [ -n "$user" ] && ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        printf -v quoted_user '%q' "$user"
        printf -v quoted_target '%q' "$target"
        log_error "Invalid user $quoted_user for manifest record of $quoted_target; refusing to record it."
        return 1
    fi
    local removed_arg="${8:-}"
    case "$removed_arg" in
        "" | true | false) ;;
        *)
            local quoted_removed=""
            printf -v quoted_removed '%q' "$removed_arg"
            printf -v quoted_target '%q' "$target"
            log_error "Invalid removed flag value $quoted_removed for manifest record of $quoted_target; refusing to record it (expected empty, true, or false)."
            return 1
            ;;
    esac
    # $9 ancestors JSON: threaded verbatim to the python writer (argv
    # [14], len-guarded), which validates it strictly before any write.
    # "" is the no-metadata shape for every pre-existing caller.
    local ancestors_arg="${9:-}"

    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/ /var/lib/alsa/}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if command -v python3 > /dev/null 2>&1; then
            local dry_out="" dry_rc=0
            dry_out="$(manifest_python "$_MANIFEST_PY_HELPERS"'
mp, target, refresh_mode, user, prefixes, ancestors, required = sys.argv[1:]
validated_ancestors(target, ancestors)
allowed_prefixes = tuple(prefixes.split())
data, kind, detail = load_manifest(mp)
if kind == "unreadable":
    sys.exit(3)
if kind == "corrupt":
    sys.exit(2)
data = data or {}
validate_users(data, mp, 2, groups=True)
rec = checked_target(data, mp, target, 2)
if required == "1" and rec is None:
    print("UNTRACKED")
    sys.exit(0)
eff_user = effective_user(rec, user, refresh_mode in ("default", "1"))
print("SCOPE_OK" if user_in_scope(target, eff_user) else "SCOPE_FAIL")
' "$MANIFEST_FILE" "$target" "$refresh_mode" "$user" "$allowed_prefixes" "$ancestors_arg" "$require_existing")" || dry_rc=$?
            if [ "$dry_rc" -eq 1 ]; then return 1; fi
            if [ "$dry_out" = UNTRACKED ]; then
                log_warn "Dry-run: require-existing target is not tracked."
                return 3
            fi
            if [ "$dry_rc" -ne 0 ]; then
                dry_out="INDETERMINATE"
            fi
            if [ "$dry_out" = "SCOPE_FAIL" ]; then
                local quoted_target=""
                printf -v quoted_target '%q' "$target"
                log_warn "Dry-run: a real run would abort recording $quoted_target: target is outside the effective user's home; refusing to record a user-scoped entry that rollback could never restore."
                return 1
            fi
            if [ "$dry_out" = "INDETERMINATE" ]; then
                local quoted_target=""
                printf -v quoted_target '%q' "$target"
                log_warn "Dry-run: scope check skipped for $quoted_target (install manifest corrupt or unreadable); a real run may abort here."
            fi
        else
            log_warn "Dry-run: python3 unavailable, cannot verify scope or metadata. Preview only, a real install would abort."
        fi
        if [ -n "$removed_arg" ]; then
            log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing removed=$removed_arg)"
        else
            log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing)"
        fi
        return 0
    fi

    # Append/merge entry using python with atomic file write. The writer
    # creates the manifest when absent (except require-existing); it must
    # never pre-create it with tee, which would block forever on a FIFO
    # manifest path.
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local py_rc=0
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
manifest_path = sys.argv[1]
target = sys.argv[2]
comp = sys.argv[3]
existing = sys.argv[4] == "1"
ts = sys.argv[5]
bp = sys.argv[6] if len(sys.argv) > 6 else ""
refresh_mode = sys.argv[7] if len(sys.argv) > 7 else "default"
rec_user, require_existing_arg, prefixes, removed_arg, ancestors_arg = sys.argv[8:13]
require_existing = require_existing_arg == "1"
allowed_prefixes = tuple(prefixes.split())
# Optional atomic service-record commit (B1): when svc_name is provided,
# upsert the captured per-user service state in the same manifest
# transaction as the file record so no file ownership is recorded without
# its service baseline.
svc_name = sys.argv[13] if len(sys.argv) > 13 else ""
svc_comp = sys.argv[14] if len(sys.argv) > 14 else ""
svc_user = sys.argv[15] if len(sys.argv) > 15 else ""
svc_enabled = sys.argv[16] if len(sys.argv) > 16 else "0"
svc_active = sys.argv[17] if len(sys.argv) > 17 else "0"
svc_unknown = sys.argv[18] if len(sys.argv) > 18 else "0"
svc_enabled_state = sys.argv[19] if len(sys.argv) > 19 else ""
svc_required_targets_raw = sys.argv[20] if len(sys.argv) > 20 else ""
svc_required_targets = []
deploy_pending = len(sys.argv) > 21 and sys.argv[21] == "1"
if svc_name:
    if svc_user and not re.fullmatch(r"[a-z_][a-z0-9_-]*", svc_user):
        print(f"Error: invalid user {svc_user!r} for service record of {svc_name}", file=sys.stderr)
        sys.exit(1)
    if not re.fullmatch(r"[A-Za-z0-9_.@:-]+", svc_name) or svc_name.startswith("-"):
        print(f"Error: invalid unit {svc_name!r} for service record (component {svc_comp!r}, user {svc_user})", file=sys.stderr)
        sys.exit(1)
    if not re.fullmatch(r"[A-Za-z0-9._][A-Za-z0-9._-]*", svc_comp or ""):
        print(f"Error: invalid component {svc_comp!r} for service record of {svc_name} (user {svc_user})", file=sys.stderr)
        sys.exit(1)
    if svc_enabled_state and not re.fullmatch(r"[A-Za-z0-9-]+", svc_enabled_state):
        print(f"Error: invalid enabled_state {svc_enabled_state!r} for service record of {svc_name} (user {svc_user})", file=sys.stderr)
        sys.exit(1)
    if svc_required_targets_raw:
        # Single absolute-path dependency (newline/control-char free).
        _rt = svc_required_targets_raw
        if any(c in _rt for c in ("\n", "\r")) or any(ord(c) < 32 or ord(c) == 127 for c in _rt):
            print(f"Error: invalid required_target for service record of {svc_name} (user {svc_user}): contains control characters", file=sys.stderr)
            sys.exit(1)
        if not _rt.startswith("/"):
            print(f"Error: invalid required_target {_rt!r} for service record of {svc_name} (user {svc_user}): must be an absolute path", file=sys.stderr)
            sys.exit(1)
        svc_required_targets = [_rt]
if svc_name and (svc_comp != comp or svc_user != rec_user or os.path.basename(target) != svc_name
                 or svc_enabled not in ("0", "1") or svc_active not in ("0", "1")
                 or svc_enabled_state != ("enabled" if svc_enabled == "1" else "disabled")):
    print(f"Error: captured service identity or baseline does not match file {target!r}", file=sys.stderr)
    sys.exit(1)
if removed_arg not in ("", "true", "false"):
    print(f"Error: invalid removed flag value {removed_arg!r} for manifest record of {target}", file=sys.stderr)
    sys.exit(1)
removed_set = None if removed_arg == "" else (removed_arg == "true")
# $9 ancestors JSON: "" = no incoming
# metadata; a non-empty value must validate strictly BEFORE any
# manifest write (this writer is the trusted construction site, so
# it is stricter than the lenient per-entry rollback reader). The
# validated list is rebuilt canonically (path/uid/gid[/mode] only).
# ancestors_list stays None for "" and is a list (possibly empty)
# for an explicitly threaded value: new records set the field only
# for a non-empty list, merges preserve, refresh replaces-or-pops.
ancestors_list = validated_ancestors(target, ancestors_arg)
if rec_user and not re.fullmatch(r"[a-z_][a-z0-9_-]*", rec_user):
    print(f"Error: invalid user {rec_user!r} for manifest record of {target}", file=sys.stderr)
    sys.exit(1)
# Mirror the bash guard before any write: bogus/empty was_existing must
# never mint was_existing=false. Only the require-existing merge
# (require_existing + refresh_mode "0") may pass "" (ignored there).
if sys.argv[4] not in ("0", "1"):
    if not (sys.argv[4] == "" and require_existing and refresh_mode == "0"):
        print(f"Error: invalid was_existing {sys.argv[4]!r} for manifest record of {target}; refusing to record it (expected 0 or 1)", file=sys.stderr)
        sys.exit(1)

data = load_for_write_or_exit(manifest_path)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
query_key = _target_key_safe(target)
if query_key is None:
    print(f"Error: install manifest {manifest_path}: target path cannot be canonicalized: {target!r}; refusing to record it.", file=sys.stderr)
    sys.exit(1)
if _path_unusable(target):
    print(f"Error: install manifest {manifest_path}: target path unusable (contains NUL or unencodable characters): {target!r}; refusing to record it.", file=sys.stderr)
    sys.exit(1)
if isinstance(comp, str) and _path_unusable(comp):
    print(f"Error: install manifest {manifest_path}: component unusable (contains NUL or unencodable characters): {comp!r}; refusing to record it.", file=sys.stderr)
    sys.exit(1)
if isinstance(bp, str) and _path_unusable(bp):
    print(f"Error: install manifest {manifest_path}: backup_path unusable (contains NUL or unencodable characters): {bp!r}; refusing to record it.", file=sys.stderr)
    sys.exit(1)
matching = [r for r in data["records"] if _record_matches_key(r, query_key)]
# Fail closed on a matching malformed record: it may be the only copy of the
# pre-install state, so never overwrite it with a new snapshot. valid_record
# includes the components owner-list schema, so a matching malformed
# "components" is refused here too.
if any(not valid_record(r) for r in matching):
    print(f"Error: install manifest {manifest_path}: matching record for {target} is malformed; refusing to overwrite it.", file=sys.stderr)
    sys.exit(1)
if len(matching) > 1:
    # More than one valid record for one target is ambiguous corrupt state
    # (writers key by target): refuse rather than collapsing rules silently
    # picking a winner.
    print(f"Error: install manifest {manifest_path}: duplicate valid records for {target}; refusing to overwrite them.", file=sys.stderr)
    sys.exit(1)
if any(_record_drifted(r) for r in matching):
    # A matching record whose live target drifted from its persisted
    # baseline may name a different referent than the snapshot this
    # writer would mint: refuse (byte-identical, no save) instead of
    # laundering the drift into a fresh record for the new referent.
    print(f"Error: install manifest {manifest_path}: matching record for {target} is drifted from its _canonical_key baseline; refusing to overwrite it.", file=sys.stderr)
    sys.exit(1)
# Never mint the contradictory state (created file with an original backup).
if not existing and bp:
    print(f"Error: install manifest {manifest_path}: refusing to record a created file with a backup_path.", file=sys.stderr)
    sys.exit(1)
if require_existing and not matching:
    # Require-existing: the record vanished since the caller check.
    # Nothing has been written yet, so exit rc=3 byte-preserving (and do
    # not create a manifest file for an absent manifest) instead of
    # creating a new record.
    print(f"Error: cannot register co-owner for {target}: target is not tracked in install manifest {manifest_path} (require-existing); refusing to create a new record", file=sys.stderr)
    sys.exit(3)

refresh = refresh_mode in ("1", "default")
existing_user = matching[0].get("user") if matching else None
eff_user = effective_user(matching[0] if matching else None, rec_user, refresh)
if eff_user and not user_in_scope(target, eff_user):
    print(f"Error: target {target} is outside the home of user {eff_user!r}; refusing to record a user-scoped entry that rollback could never restore", file=sys.stderr)
    sys.exit(1)
if matching:
    rec = matching[0]
    original = copy.deepcopy(rec)
    # Existing owner list: valid non-empty components, else legacy
    # [component] when non-empty. Dedup in encounter order for comparison
    # so duplicate hand-written owners normalize on an actual rewrite.
    if isinstance(rec.get("components"), list) and rec.get("components"):
        candidate_owners = rec["components"]
    elif isinstance(rec.get("component"), str) and rec.get("component"):
        candidate_owners = [rec["component"]]
    else:
        candidate_owners = []
    owners_before = []
    for owner in candidate_owners:
        if owner not in owners_before:
            owners_before.append(owner)
    all_legacy = ("components" not in rec) or rec.get("components") == []
    owners = list(owners_before)
    if comp and comp not in owners:
        owners.append(comp)
    changed_owners = owners != owners_before

    # Ownership-neutral sole-owner retain (generalized to all targets):
    # keep a legacy record without "components" legacy instead of turning
    # uncertain legacy ownership into an authoritative singleton list.
    # Popping also normalizes an empty [] owner list to absent. A rewrite
    # that changes owners or dedups components writes the explicit list.
    if all_legacy and not changed_owners and len(owners) == 1:
        rec.pop("components", None)
    elif changed_owners or rec.get("components") != owners:
        rec["components"] = owners
    if changed_owners or refresh:
        rec["component"] = owners[0] if owners else comp
        rec["target"] = target
        rec["_canonical_key"] = query_key
    if refresh:
        rec["was_existing"] = existing
        rec["installed_at"] = ts
        rec["backup_path"] = bp
        if rec_user:
            if existing_user and existing_user != rec_user:
                print(f"Warning: force refresh of {target} overwrites existing user scope {existing_user!r} with {rec_user!r}", file=sys.stderr)
            elif not existing_user:
                print(f"Warning: system record for {target} is being upgraded to user-scoped record for {rec_user!r}", file=sys.stderr)
            rec["user"] = rec_user
    elif rec_user and not existing_user:
        # Upgrade a legacy system record to user-scoped.
        print(f"Warning: system record for {target} is being upgraded to user-scoped record for {rec_user!r}", file=sys.stderr)
        rec["user"] = rec_user
    elif rec_user and existing_user and existing_user != rec_user:
        # An existing user field is first-wins like the baseline
        # backup fields; the incoming user is ignored.
        print(f"Warning: ignoring user {rec_user!r} for {target} because the existing record is already scoped to {existing_user!r} (first-wins)", file=sys.stderr)
    if removed_set is not None:
        rec["removed"] = removed_set
    if refresh and (refresh_mode != "default" or ancestors_arg):
        if ancestors_list:
            rec["ancestors"] = ancestors_list
        else:
            rec.pop("ancestors", None)
    if refresh:
        rec.pop("bootsequence_pkg_id", None)
    if rec == original and not svc_name:
        # Ownership-neutral no-op: preserve the manifest byte-for-byte
        # (no temp file, no os.replace).
        sys.exit(0)
else:
    new_rec = {
        "target": target,
        "component": comp,
        "components": [comp] if comp else [],
        "was_existing": existing,
        "installed_at": ts,
        "backup_path": bp,
        # Mint the own canonical baseline of this snapshot (never copy a
        # replaced baseline): a later ancestor flip must drift-refuse
        # against the referent this record was written for.
        "_canonical_key": query_key
    }
    if rec_user:
        new_rec["user"] = rec_user
    # $8 removed flag: omitted entirely when "" (absent = legacy
    # semantics for every pre-existing caller), else committed in the
    # same atomic write as the new baseline record.
    if removed_set is not None:
        new_rec["removed"] = removed_set
    # $9 ancestors metadata: set iff the validated threaded list is
    # non-empty; omitted when empty/absent (did-not-exist target,
    # relative target, total capture failure) — absent then selects
    # the legacy counterpart branch at rollback, which is exactly
    # right for those cases.
    if ancestors_list:
        new_rec["ancestors"] = ancestors_list
    if deploy_pending:
        new_rec["deploy_pending"] = True
    data["records"].append(new_rec)
if svc_name:
    validate_records_components_global(data, manifest_path, 1)
    existing_svc = checked_service(data, svc_name, svc_comp, svc_user)
    if deploy_pending and matching and not matching[0].get("deploy_pending") and (
            existing_svc is None or existing_svc.get("deploy_pending")):
        print(f"Error: cannot pair pending {svc_name} with a completed file record. Reconcile the legacy installation before retrying.", file=sys.stderr)
        sys.exit(1)
    user_suffix = f", user {svc_user}" if svc_user else ""
    if existing_svc is not None:
        if existing_svc.get("state_unknown") is True:
            print(f"Error: existing service record for {svc_name} (component {svc_comp}{user_suffix}) has unknown pre-install state; refusing to continue because rollback cannot safely restore service state. Repair or remove the record manually, then rerun.", file=sys.stderr)
            sys.exit(1)
        pending = existing_svc.get("rollback_phase")
        if pending:
            print(f"Error: service record for {svc_name} (component {svc_comp}{user_suffix}) has pending rollback phase {pending!r}; complete the previous uninstall/rollback before reinstalling. If rollback was completed manually, repair or remove the record, then rerun.", file=sys.stderr)
            sys.exit(1)
        # Upgrade legacy metadata without recapturing the original baseline.
        if svc_user and svc_required_targets:
            deps = existing_svc.get("required_targets", []) + svc_required_targets
            existing_svc["required_targets"] = list(dict.fromkeys(deps))
            existing_svc.setdefault("enabled_state", "enabled" if existing_svc["was_enabled"] else "disabled")
            if service_metadata_problem(existing_svc):
                print(f"Error: invalid legacy metadata for {svc_name}", file=sys.stderr)
                sys.exit(1)
        print(f"Note: service record for {svc_name} (component {svc_comp}{user_suffix}) already exists; keeping the first record (first record wins) and ignoring the newly captured state.", file=sys.stderr)
    else:
        if svc_unknown == "1":
            print(f"Error: refusing to persist unknown pre-install service state for {svc_name} (component {svc_comp}{user_suffix}); capture a known baseline before mutation.", file=sys.stderr)
            sys.exit(1)
        rec = {
            "name": svc_name, "component": svc_comp,
            "was_enabled": svc_enabled == "1", "was_active": svc_active == "1",
        }
        if svc_user:
            rec["user"] = svc_user
        if svc_enabled_state:
            rec["enabled_state"] = svc_enabled_state
        if ec_battery_service(rec):
            if len(sys.argv) > 26 and sys.argv[26]:
                rec["unit_file_state"] = sys.argv[26]
            svc_required_targets.extend(ec_battery_targets(*sys.argv[22:26]))
        if svc_required_targets:
            rec["required_targets"] = list(dict.fromkeys(svc_required_targets))
            if service_metadata_problem(rec):
                print(f"Error: invalid dependencies for {svc_name}", file=sys.stderr)
                sys.exit(1)
        if deploy_pending:
            rec["deploy_pending"] = True
        data["services"].append(rec)
save_or_exit(manifest_path, data)
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "${backup_path:-}" "$refresh_mode" "$user" "$require_existing" "$allowed_prefixes" "$removed_arg" "$ancestors_arg" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_NAME:-}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_COMPONENT:-}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_USER:-}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_WAS_ENABLED:-0}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_WAS_ACTIVE:-0}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_UNKNOWN:-0}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_ENABLED_STATE:-}}" \
        "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_REQUIRED_TARGETS:-}}" \
        "${CROS_MANIFEST_DEPLOY_PENDING:+1}" \
        "${CROS_EC_BATTERY_DEFAULT:-}" "${CROS_EC_CONTROL_BIN:-}" "${CROS_EC_LIB_DIR:-}" "${CROS_EC_ETOOL_BIN:-}" "${CROS_MANIFEST_COMMIT_CAPTURED_SERVICE:+${CROS_CAPTURED_SVC_UNIT_FILE_STATE:-}}" || py_rc=$?
    # Propagate the writer rc=3 (require-existing: record vanished)
    # distinctly; every other failure keeps the historical rc=1.
    if [ "$py_rc" -eq 3 ]; then
        return 3
    fi
    if [ "$py_rc" -ne 0 ]; then
        return 1
    fi
}

manifest_set_removed_flag() {
    # $1=target $2=component $3=true|false — set the transaction flag on
    # manifest records for $1 attributable to $2, using rollback's
    # precedence (a valid non-empty "components" list wins; otherwise
    # the legacy "component" field): "removed" records whether
    # the installer actually removed the pre-existing target (#48
    # finding 3). The audio legacy deploy commits false atomically
    # with its baseline backup via backup_file_manifest_aware $5 /
    # manifest_add_entry $8 (plus this helper as a fail-closed
    # pre-mark for already-tracked records), verifies it by read-back,
    # and sets true only after the rm succeeds and absence is
    # verified. manifest_add_entry $8="" never touches the flag
    # (absent = legacy semantics; an existing flag is preserved by
    # dict round-trip on refresh). Absent manifest / no attributable
    # match: rc=0,
    # no file created or rewritten. Corrupt manifest: rc=1, warn, no
    # write (the file is preserved byte-for-byte).
    local target="${1:-}"
    local component="${2:-}"
    local removed="${3:-}"
    # Missing/empty arguments are usage errors (rc4, before any write
    # incl. dry-run, which this function validates before previewing);
    # a non-empty invalid flag value keeps the historical rc1.
    if [ -z "$target" ]; then
        log_error "manifest_set_removed_flag requires a non-empty target argument."
        return 4
    fi
    if [ -z "$component" ]; then
        log_error "manifest_set_removed_flag requires a non-empty component argument for $target."
        return 4
    fi
    if [ -z "$removed" ]; then
        log_error "manifest_set_removed_flag requires a removed flag argument (true or false) for $target (component $component); got an empty value."
        return 4
    fi
    case "$removed" in
        true | false) ;;
        *)
            log_error "Invalid removed flag value '${removed}' for manifest record of $target; expected true or false."
            return 1
            ;;
    esac
    if [ "${DRY_RUN:-0}" = "1" ]; then
        local action
        action="$(manifest_python "$_MANIFEST_PY_HELPERS"'
mp, target, comp, removed = sys.argv[1:]
data, kind, detail = load_manifest(mp)
if kind in ("unreadable", "corrupt"):
    sys.exit(3 if kind == "unreadable" else 1)
rec = checked_target(data or {}, mp, target, 1)
print("set" if rec and comp in components_owners(rec) and rec.get("removed") is not (removed == "true") else "noop")
' "$MANIFEST_FILE" "$target" "$component" "$removed")" || return 1
        if [ "$action" = set ]; then
            log_dryrun "Would set removed=$removed in manifest for [$component] $target"
        else
            log_dryrun "No removed flag change for [$component] $target"
        fi
        return 0
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; cannot set the removed flag for $target in the install manifest."
        return 1
    fi
    local py_rc=0
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, target, comp, removed = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "true"
data = load_for_write_or_exit(mp, allow_missing_parent=True)
if data is None:
    sys.exit(0)
rec = checked_target(data, mp, target, 1)
if rec is not None and comp in components_owners(rec) and rec.get("removed") is not removed:
    rec["removed"] = removed
    save_or_exit(mp, data)
' "$MANIFEST_FILE" "$target" "$component" "$removed" || py_rc=$?
    if [ "$py_rc" -ne 0 ]; then
        return 1
    fi
}

manifest_clear_deploy_pending() {
    # $1=component $2=user(optional) $3=service_name(optional) $4=target1(optional) $5=target2(optional)
    # Clear deploy_pending markers after successful deployment. Fail closed:
    # manifest must exist/parse, and every named target/service must match a
    # pending record for this component+scope. File-only completion never
    # touches service markers. Missing/empty required arguments rc4
    # before any write; dry-run keeps its historical rc0 preview return
    # (see the dry-run pins in tests/manifest-required-args-test.sh).
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    local comp="${1:-}" user="${2:-}" svc_name="${3:-}" t1="${4:-}" t2="${5:-}"
    if [ -z "$comp" ]; then
        log_error "Cannot clear deploy_pending: component argument is required."
        return 4
    fi
    if [ -z "$svc_name" ] && [ -z "$t1" ] && [ -z "$t2" ]; then
        log_error "Cannot clear deploy_pending for component '$comp': a service_name, target1 or target2 argument is required (none specified)."
        return 4
    fi
    sudo python3 -c "$_MANIFEST_PY_HELPERS"'
mp, comp, user, svc_name, t1, t2 = sys.argv[1:7]
targets = [t for t in (t1, t2) if t]
data = load_for_write_or_exit(mp, allow_missing_parent=True)
if data is None:
    data = dict()
validate_records_components_global(data, mp, 1)
changed = False
errors = []
if svc_name:
    matched = checked_service(data, svc_name, comp, user)
    if matched is None:
        errors.append(f"service record for {svc_name!r} (component {comp!r}, scope {user!r}) not found")
    elif matched.get("deploy_pending") is True:
        del matched["deploy_pending"]
        changed = True
    # existing matching record but not pending: idempotent no-op

for t in targets:
    matched = checked_target(data, mp, t, 1)
    if matched and (comp not in components_owners(matched) or (matched.get("user") or "") != user):
        matched = None
    if matched is None:
        errors.append(f"file record for {t!r} (component {comp!r}, scope {user!r}) not found")
    elif matched.get("deploy_pending") is True:
        del matched["deploy_pending"]
        changed = True
    # existing matching record but not pending: idempotent no-op

if errors:
    for e in errors:
        print(f"Error: cannot clear deploy_pending for component {comp!r}: {e}", file=sys.stderr)
    sys.exit(1)
if not changed:
    sys.exit(0)
save_or_exit(mp, data)
' "$MANIFEST_FILE" "$comp" "$user" "$svc_name" "$t1" "$t2" || return 1
}

manifest_ec_battery_state() {
    # Classify before uninstall takes any direct service or EC action.
    # Only an unambiguous, completed, exclusively EC-owned system unit
    # permits the caller to act. A legacy file-only install must have
    # created the unit itself, not merely replaced an existing file.
    local rc=0
    manifest_python "$_MANIFEST_PY_HELPERS"'
mp, target = sys.argv[1:3]
data = load_or_exit(mp)
rec = checked_target(data, mp, target, 2)
services = [s for s in data.get("services", []) if isinstance(s, dict)
            and s.get("name") == "c640-battery-limit.service" and not service_scope(s)]
if len(services) > 1 or any(not valid_service(s) for s in services):
    sys.exit(2)
svc = services[0] if services else {}
if svc and rec and (rec.get("user") or components_owners(rec) != ["ec"]
                    or svc["component"] != "ec"
                    or bool(rec.get("deploy_pending")) != bool(svc.get("deploy_pending"))):
    print("Inconsistent battery service and unit ownership; repair the manifest before uninstall.", file=sys.stderr)
    sys.exit(2)
# Legacy installs could record a completed service without tracking a
# unit file. A foreign, pending or ambiguous file still blocks teardown.
if (not rec and svc and svc["component"] == "ec" and not svc.get("deploy_pending")
        and not svc.get("state_unknown") and not svc.get("rollback_phase")):
    print("managed")
elif (not rec or rec.get("user") or components_owners(rec) != ["ec"]
        or (svc and svc["component"] != "ec")):
    print("untracked")
elif rec.get("deploy_pending") or svc.get("deploy_pending"):
    print("pending")
elif svc.get("rollback_phase") == "needs_reload":
    print("reloading")
elif svc:
    print("managed" if not svc.get("state_unknown") else "untracked")
elif not rec["was_existing"]:
    print("legacy")
else:
    print("untracked")
' "$MANIFEST_FILE" "$1" || rc=$?
    case "$rc" in
        0) return 0 ;;
        1) echo untracked ;;
        *) return 2 ;;
    esac
}

rollback_component() {
    # Contract: empty/omitted $1 means "all" (legacy callers rely on
    # it); do not tighten '' to a usage error without migrating them.
    local target_comp="${1:-all}"
    log_section "Rolling Back / Uninstalling [$target_comp]"

    # Absent manifest: nothing to do. A non-regular path (directory, FIFO,
    # broken symlink) is NOT absent: it must fail below instead of being
    # treated as "nothing to rollback" or opened. rc=2 means we cannot even
    # prove absence (permission-hidden directory, no sudo probe): fail
    # loudly instead of claiming there is nothing to roll back.
    local absent_rc=0
    manifest_path_absent || absent_rc=$?
    if [ "$absent_rc" -eq 0 ]; then
        log_warn "No install manifest found at $MANIFEST_FILE. Nothing to rollback automatically."
        return 0
    fi
    if [ "$absent_rc" -eq 2 ] && [ "${DRY_RUN:-0}" != "1" ]; then
        log_error "Unreadable install manifest at $MANIFEST_FILE (permission denied); cannot determine whether it exists, refusing to roll back."
        return 1
    fi
    if [ "$absent_rc" -eq 2 ]; then
        # Dry-run policy: warn and preview, never abort a preview.
        log_warn "Unreadable install manifest at $MANIFEST_FILE (permission denied); dry-run preview only, a real rollback would abort."
    fi

    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/ /var/lib/alsa/}"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Rollback would process records in $MANIFEST_FILE for component: $target_comp"
        # Dry-run policy (mirrors backup_file_manifest_aware): a structurally
        # corrupt or unreadable manifest (load_manifest failure) warns loudly
        # but neither aborts the preview nor mutates anything; a real
        # rollback would fail before touching any file. Validation tries
        # plain python3 first and falls back to sudo -n, so a valid
        # world-readable manifest does not warn just because sudo is
        # unavailable. Per-record outcomes mirror the real services-first
        # partial-rollback loop: malformed file fields, malformed service
        # entries, and groups are classified per entry/attribution instead
        # of being reported as fatal; only structural load failures keep the
        # fatal no-files-modified warning, and unexpected preview errors say
        # the outcome is unknown. The preview itself never mutates anything.
        if ! command -v python3 > /dev/null 2>&1; then
            log_warn "Dry-run rollback: python3 unavailable, cannot validate install manifest $MANIFEST_FILE; a real rollback would fail. Preview only, nothing mutated."
        else
            local preview_rc=0
            manifest_python "$_MANIFEST_PY_HELPERS"'
import fnmatch, glob

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
shared_wp_target = sys.argv[3] if len(sys.argv) > 3 else ""
shared_modprobe_target = sys.argv[4] if len(sys.argv) > 4 else ""
allowed_prefixes = tuple(sys.argv[5].split()) if len(sys.argv) > 5 else ()
backup_base = sys.argv[6] if len(sys.argv) > 6 else ""

# (prefix, is_glob) pairs for system records; threaded through
# expected_prefixes so _prefix_contains never re-derives glob-ness
# from the string (which would misread literal brackets).
allowed_prefix_pairs = tuple((p, _is_glob_pattern(p)) for p in allowed_prefixes)

def in_scope(path):
    # Same (prefix, is_glob) matching as _matches_user_prefixes (and
    # the TOCTOU _prefix_contains recheck): literals are
    # strict descendants only (never a literal prefix root;
    # "/" contains everything), globs are fnmatch against the
    # pattern itself and against base+"/*" so a slashless glob
    # pattern still covers targets at depth beneath it. Glob
    # entries must NOT also use unconditional startswith, which
    # would accept literal-pattern prefixes _prefix_contains
    # rejects (and would miss glob targets at depth).
    for p, is_glob in allowed_prefix_pairs:
        if is_glob:
            base = p.rstrip("/")
            if not base:
                return True
            if fnmatch.fnmatch(path, base) or fnmatch.fnmatch(path, base + "/*"):
                return True
        elif p == "/":
            return True
        else:
            base = p.rstrip("/")
            if not base or path.startswith(base + "/"):
                return True
    return False


def safe_label(value):
    # Preserve the familiar raw rendering for usable strings, but never
    # emit raw NUL/surrogate/non-string values into preview stdout.
    if isinstance(value, str) and not _path_unusable(value):
        return value
    return repr(value)

def record_problem(rec):
    # Mirror the real rollback per-record validation order (inside its
    # try block): target, was_existing, backup_path, usable paths,
    # _canonical_key baseline, contradictory created-file-with-backup.
    target = rec.get("target")
    if not isinstance(target, str) or not target:
        return "target is not a non-empty string"
    if not valid_user(rec.get("user", "")):
        return "user is not a valid username"
    if not isinstance(rec.get("deploy_pending", False), bool):
        return "deploy_pending is not a boolean"
    if not isinstance(rec.get("removed", True), bool):
        return "removed is not a boolean"
    if not isinstance(rec.get("was_existing"), bool):
        return "was_existing is not a real boolean"
    if "backup_path" in rec and not isinstance(rec["backup_path"], str):
        return "backup_path is not a string"
    if _path_unusable(target) or (
            isinstance(rec.get("backup_path"), str)
            and _path_unusable(rec["backup_path"])):
        return "path contains NUL or unencodable characters"
    if "_canonical_key" in rec:
        baseline = rec["_canonical_key"]
        if not isinstance(baseline, str) or not baseline or _path_unusable(baseline):
            return "_canonical_key is not a non-empty usable string"
    if rec["was_existing"] is False and rec.get("backup_path"):
        return "was_existing is false but backup_path is set"
    return None

def service_problem(svc):
    # Mirror valid_service field checks for a service already selected by
    # component (invalid components are handled before selection).
    name = svc.get("name")
    comp = svc.get("component")
    if not isinstance(name, str) or not name:
        return "name is not a non-empty string"
    if not isinstance(comp, str) or not comp:
        return "component is not a non-empty string"
    if not isinstance(svc.get("was_enabled"), bool):
        return "was_enabled is not a real boolean"
    if not isinstance(svc.get("was_active"), bool):
        return "was_active is not a real boolean"
    if _path_unusable(name) or _path_unusable(comp):
        return "name or component contains NUL or unencodable characters"
    return service_metadata_problem(svc)

def preview_find_backup(rec, target):
    # Read-only mirror of find_backup recorded-path containment/glob
    # fallback so preview can predict the valid-sibling restore outcome
    # without opening or changing anything.
    def containment_ok(candidate):
        stripped = candidate.rstrip("/") or "/"
        base_name = os.path.basename(stripped)
        if base_name in ("", ".", ".."):
            return False
        base_real = os.path.realpath(backup_base)
        parent_real = os.path.realpath(os.path.dirname(stripped) or ".")
        candidate_real = os.path.normpath(os.path.join(parent_real, base_name))
        return candidate_real.startswith(base_real + os.sep)
    if "backup_path" in rec and rec.get("backup_path"):
        recorded = rec["backup_path"].rstrip("/") or "/"
        if not containment_ok(recorded):
            return None
        try:
            recorded = verify_backup_snapshot(backup_base, recorded)
        except FileNotFoundError:
            return None
        return recorded
    legacy_target = target.rstrip("/") or "/"
    for match in legacy_backup_candidates(backup_base, legacy_target):
        match = match.rstrip("/") or "/"
        if not containment_ok(match):
            continue
        return match
    return None

data, kind, detail = load_manifest(manifest_path)
if kind == "absent":
    sys.exit(1)
if kind == "unreadable":
    sys.exit(3)
if kind == "corrupt":
    print(f"Error: corrupt install manifest {manifest_path}: {detail}" + _diag_suffix(manifest_path), file=sys.stderr)
    sys.exit(2)

records = data.get("records", [])
services = data.get("services", [])
groups = data.get("groups", [])

dup_service_keys = _dup_keys(
    services,
    lambda s: (s["component"], s["name"], service_scope(s)) if isinstance(s, dict)
    and isinstance(s.get("component"), str) and s["component"]
    and isinstance(s.get("name"), str) and s["name"] else None)
dup_group_keys = _dup_keys(
    groups,
    lambda g: (g["component"], g["group"], g["user"]) if isinstance(g, dict)
    and isinstance(g.get("component"), str) and g["component"]
    and isinstance(g.get("group"), str) and g["group"]
    and isinstance(g.get("user"), str) and g["user"] else None)

# Rollback effective keys mirror the real records loop: freeze initial target
# keys, simulate the protective baseline fill in memory (on copies; preview
# never persists or mutates the manifest), then prefer each record usable
# persisted baseline over its frozen live key. Duplicate classification uses
# only this effective-key set, so a drifted baseline and a live-collision
# record with distinct effective keys are not both called duplicates.
initial_target_keys = [
    _target_key_safe(r["target"]) if isinstance(r, dict)
    and isinstance(r.get("target"), str) and r["target"] else None
    for r in records]
simulated_records = [
    dict(r) if isinstance(r, dict) else r for r in records]
has_selected_record = any(
    _selected_for_baseline(rec, target_comp)
    and initial_target_keys[i] is not None
    for i, rec in enumerate(simulated_records))
if has_selected_record:
    for i, rec in enumerate(simulated_records):
        if (isinstance(rec, dict)
                and initial_target_keys[i] is not None
                and not _path_unusable(initial_target_keys[i])
                and "_canonical_key" not in rec):
            rec["_canonical_key"] = initial_target_keys[i]
effective_keys = []
for i, rec in enumerate(simulated_records):
    baseline_key = _baseline_key(rec)
    if baseline_key is not None:
        effective_keys.append(baseline_key)
    else:
        effective_keys.append(
            initial_target_keys[i] if i < len(initial_target_keys) else None)
dup_effective_targets = _dup_keys(effective_keys, lambda k: k)

def record_is_duplicate(rec_index):
    rec = records[rec_index]
    if not isinstance(rec, dict):
        return False
    ek = effective_keys[rec_index]
    return ek is not None and ek in dup_effective_targets

# Only structural load failures above are fatal before any mutation. Every
# record-level problem (including invalid was_existing/baseline/contradiction,
# malformed service fields, and groups) is classified here with the same
# attribution/partial-rollback policy as the real rollback loops; clones of
# mixed fixtures pin preview claims against the real partial result.

release_owners = rollback_release_plan(data, target_comp, shared_wp_target, shared_modprobe_target)

safe_target_comp = safe_label(target_comp)

if any(not isinstance(svc, dict) for svc in services):
    print("Dry-run rollback preview: malformed service entry (not an object) would fail a real rollback (service failure counted, malformed service record kept); valid services and sibling records may still be processed and persisted (partial rollback).")

# Services preview mirrors the real services-first pass: invalid components
# fail every component before filtering; other-component entries are kept
# untouched without validation (an informative note for malformed ones);
# selected entries check duplicates before valid_service, then classify
# malformed fields as attributed failures with partial-rollback wording.
preview_service_users = set()
for svc in services:
    if not isinstance(svc, dict):
        continue
    svc_comp = svc.get("component")
    svc_name = svc.get("name")
    if not isinstance(svc_comp, str) or not svc_comp:
        print(f"Dry-run rollback preview: malformed service record {svc!r} (component is not a non-empty string) would fail a real rollback for every component (service failure counted, malformed service record kept); valid services and sibling records may still be processed and persisted (partial rollback).")
        continue
    if target_comp != "all" and svc_comp != target_comp:
        detail = service_problem(svc)
        if detail is not None:
            print(f"Dry-run rollback preview: malformed service record {svc!r} ({detail}) is not attributed to {safe_target_comp}: a real rollback would keep it untouched and it would not fail the {safe_target_comp} rollback.")
        continue
    if (isinstance(svc_name, str) and svc_name
            and (svc_comp, svc_name, service_scope(svc)) in dup_service_keys):
        print(f"Dry-run rollback preview: duplicate service record for component {safe_label(svc_comp)} name {safe_label(svc_name)}; a real rollback would refuse it, keep all duplicate records, and fail the rollback.")
        continue
    detail = service_problem(svc)
    if detail is not None:
        print(f"Dry-run rollback preview: malformed service record {svc!r} ({detail}) attributed to {safe_target_comp}: a real rollback would fail this service record and keep it; valid services and sibling file records may still be processed and persisted (partial rollback).")
    elif valid_user(svc.get("user", "")) and svc.get("user"):
        preview_service_users.add(svc["user"])
# Groups are never processed by rollback_component (only used as legacy
# materialization evidence): report duplicate group keys and malformed
# groups neutrally, without falsely claiming a rollback refusal/failure.
for grp in groups:
    if not isinstance(grp, dict):
        print(f"Dry-run rollback preview: malformed group record {grp!r}; manifest validation rejects it, but rollback does not process groups and would leave it untouched.")
        continue
    grp_comp = grp.get("component")
    grp_name = grp.get("group")
    grp_user = grp.get("user")
    if (isinstance(grp_comp, str) and grp_comp
            and isinstance(grp_name, str) and grp_name
            and isinstance(grp_user, str) and grp_user
            and (grp_comp, grp_name, grp_user) in dup_group_keys):
        print(f"Dry-run rollback preview: duplicate group record for component {safe_label(grp_comp)} group {safe_label(grp_name)} user {safe_label(grp_user)}; manifest validation rejects duplicate group keys, but rollback does not process groups and would leave them untouched.")
        continue
    if not valid_group(grp):
        print(f"Dry-run rollback preview: malformed group record {grp!r}; manifest validation rejects it, but rollback does not process groups and would leave it untouched.")

PROTECTED_DIRS = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root"}

for rec_index, rec in enumerate(records):
    owners_list = []
    comp = ""
    attributed = False
    try:
        if not isinstance(rec, dict):
            print(f"Dry-run rollback preview: malformed record (not an object) {rec!r} would fail a real rollback for every component and be kept; services may already have been restored before the failure and valid sibling records may still be processed and persisted (partial rollback).")
            continue
        comp = rec.get("component", "")
        target = rec.get("target", "")
        # Component validation comes first in the real records loop (before
        # owner-list parsing): an invalid/missing component fails every
        # component even when "components" is also malformed.
        if not isinstance(comp, str) or not comp:
            print(f"Dry-run rollback preview: malformed record {rec!r} (component is not a non-empty string) would fail a real rollback for every component and be kept; services may already have been restored before the failure and valid sibling records may still be processed and persisted (partial rollback).")
            continue
        owners_list, attributed, owners_problem = rollback_owners(rec, target_comp)
        if owners_problem is not None:
            if attributed:
                print(f"Dry-run rollback preview: malformed record {rec!r} ({owners_problem}) attributed to {safe_target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
            else:
                print(f"Dry-run rollback preview: malformed record {rec!r} ({owners_problem}) is not attributed to {safe_target_comp}: a real rollback would keep it untouched and it would not fail the {safe_target_comp} rollback.")
            continue
        problem = record_problem(rec)
        if not attributed:
            if problem is not None:
                print(f"Dry-run rollback preview: malformed record {rec!r} ({problem}) is not attributed to {safe_target_comp}: a real rollback would keep it untouched and it would not fail the {safe_target_comp} rollback.")
            continue
        if problem is not None:
            print(f"Dry-run rollback preview: malformed record {rec!r} ({problem}) attributed to {safe_target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
            continue
        if "_rollback_quarantine" in rec:
            print(f"Dry-run rollback preview: quarantined record for target {target}; a real rollback would refuse it, keep the record, and fail the rollback (quarantined for manual review; remove _rollback_quarantine and _canonical_key only after repairing the manifest).")
            continue
        if effective_keys[rec_index] is None:
            print(f"Dry-run rollback preview: malformed record {rec!r} (target cannot be canonicalized) attributed to {safe_target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
            continue
        if record_is_duplicate(rec_index):
            print(f"Dry-run rollback preview: duplicate record for target {target}; a real rollback would refuse it, keep all duplicate records, and fail the rollback (record quarantined for manual review; remove _rollback_quarantine and _canonical_key only after repairing the manifest).")
            continue
        if _record_drifted(rec):
            print(f"Dry-run rollback preview: target {target} changed from its _canonical_key baseline; a real rollback would refuse it, keep the record, and fail the rollback (record quarantined for manual review for drift).")
            continue
        normalized_target = target.rstrip("/") or "/"
        if os.path.basename(normalized_target) in (".", ".."):
            print(f"Dry-run rollback preview: malformed record {rec!r} (target final component is {os.path.basename(normalized_target)!r}) attributed to {safe_target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
            continue
        # Match the real rollback, which normalizes trailing slashes before
        # filesystem checks/messages.
        target = normalized_target
        owners_list, remaining_owners, materialized_counterpart, materialized_evidence = release_owners(
            rec, target, owners_list)
        real = _target_key(target)
        rec_user_value = rec.get("user") or None
        if rec_user_value:
            home = rollback_file_home(rec_user_value, target, preview_service_users)
            if home is None:
                print(f"Dry-run rollback preview: cannot verify home for {rec_user_value!r}; would retain {target} for retry.")
                continue
            _lits, _hatches = user_scope_prefixes(rec_user_value, home)
            scoped = _matches_user_prefixes(real, _lits, _hatches)
        else:
            # System targets retain the strict resolved-path guard. An
            # in-scope link can still point to a protected or external
            # location. User overrides operate on the link itself.
            resolved = os.path.realpath(target)
            scoped = in_scope(real) and resolved not in PROTECTED_DIRS and in_scope(resolved)
        if real in PROTECTED_DIRS or not scoped:
            if rec_user_value:
                # Attributable user-scoped out-of-scope: the real
                # rollback counts a failure (rc=1) and keeps the
                # record, so the preview classifies it would-fail.
                # Non-attributable user records never reach here
                # (kept untouched earlier); system records keep the
                # rc=0 skip wording below.
                print(f"Dry-run rollback preview: record {target} would fail as out-of-scope for user {rec_user_value!r} (user-scoped record attributable to {target_comp}) and keep the record (rc=1); home/NSS may have moved; fix scope and re-run uninstall.")
            else:
                print(f"Dry-run rollback preview: record {target} would be skipped as out-of-scope and kept untouched.")
            continue
        # A pending removal can only be released after scope validation.
        if "removed" in rec and rec["removed"] is False:
            if remaining_owners:
                remaining_str = ", ".join(safe_label(owner) for owner in remaining_owners)
                print(f"Dry-run rollback preview: record {target} was never removed by install (removed=false); a real rollback would release {target_comp} without touching the file and keep it for other owners ({remaining_str}).")
                continue
            try:
                os.lstat(target)
            except FileNotFoundError:
                pass
            else:
                print(f"Dry-run rollback preview: record {target} was never removed by install (removed=false); a real rollback would preserve the current file untouched and drop the record (install never removed this target; preserving current file).")
                continue
            if not rec.get("was_existing", False):
                print(f"Dry-run rollback preview: record {target} was never confirmed removed (removed=false) and is absent; a real rollback would drop the record without creating anything (was_existing=false, nothing to restore).")
                continue
            backup_found = preview_find_backup(rec, target)
            backup_problem = "no backup was found"
            if rec.get("backup_path") and not backup_found:
                recorded = rec["backup_path"].rstrip("/") or "/"
                if (os.path.basename(recorded) in ("", ".", "..")
                        or not _target_key(recorded).startswith(os.path.realpath(backup_base) + os.sep)):
                    backup_problem = "recorded backup is outside the backup base"
                else:
                    backup_problem = "recorded backup is missing"
            if backup_found is not None:
                print(f"Dry-run rollback preview: record {target} was never confirmed removed (removed=false) and is absent; a real rollback would reconcile the uncertain removal by restoring from backup {backup_found} and dropping the record (reconciling against recorded backup).")
            else:
                print(f"Dry-run rollback preview: record {target} was never confirmed removed (removed=false) and is absent and {backup_problem}; a real rollback would fail (rc=1) and keep the record (keeping record for manual recovery; never silently discard).")
            continue
        if rec.get("deploy_pending") and not remaining_owners:
            if not rec["was_existing"] and not os.path.lexists(target):
                print(f"Dry-run rollback preview: absent new file {target} would drop its deploy-pending record.")
            else:
                print(f"Dry-run rollback preview: deploy-pending file record for {target} has unverified deployment outcome; a real rollback would fail and keep it for manual reconciliation.")
            continue
        if materialized_counterpart is not None:
            print(f"Dry-run rollback preview: legacy shared record {target} would be KEPT via materialized co-owner {materialized_counterpart} (evidence: {materialized_evidence}); a real rollback would release {target_comp} without touching the file.")
            continue
        if remaining_owners:
            remaining_str = ", ".join(safe_label(owner) for owner in remaining_owners)
            print(f"Dry-run rollback preview: shared record {target} would be KEPT for other owners ({remaining_str}) after releasing {target_comp}; the file would be left in place.")
            continue
        recreated = False
        if rec_user_value and preserve_audio_override(rec):
            try:
                os.lstat(target)
                recreated = True
            except FileNotFoundError:
                pass
        if recreated:
            backup_found = preview_find_backup(rec, target)
            if backup_found:
                print(f"Dry-run rollback preview: preserve recreated override {target} and retain original backup {backup_found}.")
            else:
                print(f"Dry-run rollback preview: missing original backup for recreated override {target}; would fail and keep record.")
            continue
        # Valid non-shared record: predict the read-only filesystem outcome
        # (mirroring the real restore/remove branches) without opening or
        # mutating anything; any unexpected probe error is caught below and
        # reported as an unknown outcome.
        was_existing = rec["was_existing"]
        if rec_user_value and os.path.isdir(target) and not os.path.islink(target):
            print(f"Dry-run rollback preview: a user directory conflicts with {target}; would fail and keep record.")
            continue
        if not os.path.lexists(target):
            if not was_existing:
                print(f"Dry-run rollback preview: record {target} was created by install and is already gone; its record would be dropped.")
            else:
                backup = preview_find_backup(rec, target)
                if backup:
                    print(f"Dry-run rollback preview: record {target} would be RESTORED from {backup} and its record dropped; a restore failure would keep the record and fail the rollback.")
                else:
                    print(f"Dry-run rollback preview: record {target} would fail: it existed before install but is missing and no usable backup was found; the record would be kept and the rollback would fail (partial rollback).")
        elif not was_existing:
            print(f"Dry-run rollback preview: record {target} would be REMOVED (created by install) and its record dropped; a removal failure would keep the record and fail the rollback.")
        else:
            backup = preview_find_backup(rec, target)
            if backup and os.path.isdir(backup) and not os.path.islink(backup) and not (os.path.isdir(target) and not os.path.islink(target)):
                print(f"Dry-run rollback preview: record {target} would fail: a directory backup cannot replace the existing non-directory entry; the record would be kept and the rollback would fail (partial rollback).")
            elif backup:
                print(f"Dry-run rollback preview: record {target} would be RESTORED from {backup} and its record dropped; a restore failure would keep the record and fail the rollback.")
            else:
                print(f"Dry-run rollback preview: record {target} would fail: it existed before install and no usable backup was found; the record would be kept and the rollback would fail (partial rollback).")
    except Exception as e:
        # Per-record isolation: the handler prints only {rec!r} (repr
        # escapes NUL/lone surrogates) and the exception type name --
        # never str(e) or a raw target, both of which may themselves be
        # unencodable (e.g. a lone-surrogate target). An unexpected
        # exception means the real outcome cannot be determined here:
        # say so explicitly instead of promising a definite failure.
        problem = f"unpreviewable record ({type(e).__name__})"
        if attributed:
            print(f"Dry-run rollback preview: {problem} {rec!r} attributed to {safe_target_comp}: the real rollback outcome for this record is unknown (it may fail and be kept, or proceed); valid sibling records may still be processed and persisted (partial rollback).")
        else:
            print(f"Dry-run rollback preview: {problem} {rec!r} is not attributed to {safe_target_comp}: the real rollback outcome for this record is unknown (it may be left untouched or processed under another selection).")
        continue
' "$MANIFEST_FILE" "$target_comp" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET" "$allowed_prefixes" "$BACKUP_BASE_DIR" || preview_rc=$?
            if [ "$preview_rc" -eq 2 ] || [ "$preview_rc" -eq 3 ]; then
                log_warn "Dry-run rollback: install manifest $MANIFEST_FILE is corrupt or unreadable; a real rollback would fail without modifying any files. Fix or remove it manually."
            elif [ "$preview_rc" -ne 0 ]; then
                log_warn "Dry-run rollback preview could not complete (unexpected preview error); treat per-record outcomes as unknown and fix the manifest/preview issue."
            fi
        fi
        return 0
    fi

    if command -v python3 > /dev/null 2>&1; then
        local py_rc=0
        # Feed the program on stdin. The shared helpers and rollback
        # executor together exceed the Linux per-argument size limit.
        sudo python3 - "$MANIFEST_FILE" "$target_comp" "$BACKUP_BASE_DIR" "$allowed_prefixes" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET" \
            "${CROS_EC_BATTERY_DEFAULT:-}" "${CROS_EC_CONTROL_BIN:-}" "${CROS_EC_LIB_DIR:-}" "${CROS_EC_ETOOL_BIN:-}" "${2:-}" <<< "$_MANIFEST_PY_HELPERS"$'\n'"$_BACKUP_SYNC_PY"'
import copy, glob, fnmatch, shutil, tempfile, subprocess

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
backup_base = sys.argv[3]
allowed_prefixes = tuple(sys.argv[4].split())
shared_wp_target = sys.argv[5] if len(sys.argv) > 5 else ""
shared_modprobe_target = sys.argv[6] if len(sys.argv) > 6 else ""

# (prefix, is_glob) pairs for system records; threaded through
# expected_prefixes so _prefix_contains never re-derives glob-ness
# from the string (which would misread literal brackets).
allowed_prefix_pairs = tuple((p, _is_glob_pattern(p)) for p in allowed_prefixes)

def in_scope(path):
    # Same (prefix, is_glob) matching as _matches_user_prefixes (and
    # the TOCTOU _prefix_contains recheck): literals are
    # strict descendants only (never a literal prefix root;
    # "/" contains everything), globs are fnmatch against the
    # pattern itself and against base+"/*" so a slashless glob
    # pattern still covers targets at depth beneath it. Glob
    # entries must NOT also use unconditional startswith, which
    # would accept literal-pattern prefixes _prefix_contains
    # rejects (and would miss glob targets at depth).
    for p, is_glob in allowed_prefix_pairs:
        if is_glob:
            base = p.rstrip("/")
            if not base:
                return True
            if fnmatch.fnmatch(path, base) or fnmatch.fnmatch(path, base + "/*"):
                return True
        elif p == "/":
            return True
        else:
            base = p.rstrip("/")
            if not base or path.startswith(base + "/"):
                return True
    return False

def _prefix_contains(path, prefixes):
    # Boundary-aware containment for the TOCTOU parent recheck: the
    # prefix root itself counts (a target directly inside the home
    # has the home as its parent), as does anything beneath it.
    # Prefixes are (prefix, is_glob) pairs threaded from scope
    # construction: literals are matched by startswith only (a
    # bracket in a literal home stays literal), globs by fnmatch,
    # and the root "/" prefix contains everything.
    for p, is_glob in prefixes:
        if p == "/":
            return True
        base = p.rstrip("/")
        if not base:
            return True
        if is_glob:
            if fnmatch.fnmatch(path, base) or fnmatch.fnmatch(path, base + "/*"):
                return True
        elif path == base or path.startswith(base + "/"):
            return True
    return False

def _verify_parent_still_in_scope(target, expected_prefixes):
    # Verify the resolved parent against the original scope. This
    # check alone cannot close a check/use window. Destination parent
    # and staging fds pin publication and cleanup during restore.
    # Initial parent creation and unrelated pathname-based removal
    # still rely on trusted ancestors. Source traversal likewise relies
    # on the validated backup tree staying under administrative control.
    if expected_prefixes is None:
        return
    # Parent-resolved (NOT dirname(realpath(target))): the final
    # component is never resolved, so a target that IS an
    # outside-pointing symlink does not fail here — only a parent
    # component swapped/resolving outside the scope does. Derived
    # from the scope path itself: dirname(_target_key(t)) is
    # realpath(dirname(t)) for normal targets, while a final
    # "."/".." target yields the parent OF its realpath (e.g.
    # "/home/alice/.." -> parent "/"), which is correctly outside
    # the user scope instead of the fake child of the home.
    parent_now = os.path.dirname(_target_key(target))
    if not _prefix_contains(parent_now, expected_prefixes):
        raise RuntimeError(f"target {target} parent {parent_now} is no longer within its expected scope (possible symlink swap); refusing to mutate")

def _capture_expected_parent(canonical_key):
    # Frozen parent identity, captured by the rollback caller at
    # drift-check time from the frozen canonical target key (never
    # recomputed inside restore): (canonical parent path, parent
    # (dev, ino) or None when the parent does not exist yet, nearest
    # existing ancestor path, ancestor (dev, ino)). The ancestor
    # anchor binds the fresh-parent case: a parent that does not exist
    # at capture time has no inode to pin, but its canonical path plus
    # the verified existing ancestor still detects an alias flip that
    # redirects pathname creation into another tree.
    canonical_parent = os.path.dirname(canonical_key) or "/"
    anchor_path = canonical_parent
    while True:
        try:
            anchor_st = os.stat(anchor_path)
            break
        except (FileNotFoundError, NotADirectoryError):
            # NotADirectoryError means a parent component is a
            # non-directory, so no usable parent directory exists at
            # or below that component: treat it like a missing parent
            # and ascend to the nearest stat-able ancestor. This stays
            # fail-closed downstream: makedirs through the file
            # refuses, the post-makedirs _verify_expected_parent
            # (allow-missing off, so it stats the parent) and the
            # O_DIRECTORY opens in _open_expected_parent all refuse,
            # so the record is retained pre-publication rather than
            # acted on.
            # PermissionError deliberately propagates instead: denial
            # is not evidence of absence (the component may exist
            # behind a search-denied ancestor), and ascending would
            # fabricate a missing-parent anchor above an unverified
            # existing component, downgrading parent_id to None and
            # weakening the inode binding if permissions change
            # mid-window. The per-record handler keeps the record.
            ancestor = os.path.dirname(anchor_path)
            if ancestor == anchor_path:
                raise RuntimeError(f"target parent {canonical_parent} has no existing ancestor")
            anchor_path = ancestor
    anchor_id = (anchor_st.st_dev, anchor_st.st_ino)
    parent_id = anchor_id if anchor_path == canonical_parent else None
    return (canonical_parent, parent_id, anchor_path, anchor_id)

def _verify_expected_parent(target, expected_parent, allow_missing_parent=False):
    # Revalidate the live parent against the frozen identity: the
    # canonical parent path must be unchanged, the frozen ancestor
    # must still be the same inode at the same canonical path, and a
    # parent that existed at capture must still be the same inode.
    # With allow_missing_parent, a parent that did not exist at
    # capture (parent_id None) need not exist yet (pre-makedirs); its
    # canonical path and anchor are still checked.
    if expected_parent is None:
        return
    canonical_parent, parent_id, anchor_path, anchor_id = expected_parent
    parent_now = os.path.dirname(_target_key(target))
    if parent_now != canonical_parent:
        raise RuntimeError(f"target {target} parent changed during restore: frozen parent {canonical_parent} now resolves to {parent_now}; refusing to mutate")
    try:
        anchor_now = os.stat(anchor_path)
    except OSError as exc:
        raise RuntimeError(f"target {target} frozen ancestor {anchor_path} unavailable during restore: {exc}") from exc
    if (anchor_now.st_dev, anchor_now.st_ino) != anchor_id:
        raise RuntimeError(f"target {target} frozen ancestor {anchor_path} changed during restore; refusing to mutate")
    if parent_id is None and allow_missing_parent:
        return
    try:
        parent_now_st = os.stat(canonical_parent)
    except OSError as exc:
        raise RuntimeError(f"target {target} frozen parent {canonical_parent} unavailable during restore: {exc}") from exc
    if parent_id is not None and (parent_now_st.st_dev, parent_now_st.st_ino) != parent_id:
        raise RuntimeError(f"target {target} frozen parent {canonical_parent} changed during restore; refusing to mutate")

def _open_expected_parent(expected_parent):
    # Open the frozen canonical parent by walking from the verified
    # anchor fd (O_NOFOLLOW per component), so an alias flip of the
    # pathname parent cannot redirect the pin: the returned fd is the
    # directory under the captured ancestor inode, and its final
    # identity must match the captured parent inode when one exists.
    canonical_parent, parent_id, anchor_path, anchor_id = expected_parent
    fd = os.open(anchor_path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        anchor_now = os.fstat(fd)
        if (anchor_now.st_dev, anchor_now.st_ino) != anchor_id:
            raise RuntimeError(f"frozen ancestor {anchor_path} changed before parent open; refusing to mutate")
        rel = os.path.relpath(canonical_parent, anchor_path)
        if rel != ".":
            for component in rel.split(os.sep):
                if component in ("", "."):
                    continue
                next_fd = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                os.close(fd)
                fd = next_fd
        if parent_id is not None:
            final_now = os.fstat(fd)
            if (final_now.st_dev, final_now.st_ino) != parent_id:
                raise RuntimeError(f"frozen parent {canonical_parent} changed before parent open; refusing to mutate")
        return fd
    except BaseException:
        with suppress(OSError):
            os.close(fd)
        raise

def user_home_candidates(user, resolved_home=None):
    # Home candidates for wants-symlink cleanup, derived from the base
    # canonical single-home scope (user_scope_prefixes above): the one
    # canonical home (pw_dir only when it really is the home of <user>, else
    # the /home/<user> fallback; /root/ only for root) plus any exact
    # test-sandbox hatch prefix for <root>/home/<user>/ (or /root/).
    # Glob hatch patterns are not literal directories and are skipped.
    literals, hatch = user_scope_prefixes(user, resolved_home)
    candidates = []
    for prefix, _is_glob in literals + hatch:
        if _is_glob or any(c in prefix for c in "*?["):
            continue
        cand = prefix.rstrip("/")
        if cand and cand not in candidates:
            candidates.append(cand)
    return candidates

def cleanup_wants_links(home_candidates, unit_name):
    # Remove only installer-created wants enablement links for a
    # tracked user service record: a symlink named exactly
    # <unit_name> under a real <home>/.config/systemd/user/*.wants/
    # directory whose lexically resolved target is exactly the home
    # unit path <home>/.config/systemd/user/<unit_name> for a
    # canonical home candidate. So a leftover enablement symlink
    # cannot resurrect a unit whose service record is dropped, but a
    # foreign/pre-existing link (e.g. one pointing at a lower-priority
    # /etc/systemd/user/<unit_name>) is preserved, as are regular
    # files/directories with that name.
    #
    # Traversal never follows symlinks in the user-controlled part of
    # the path: every component (.config, systemd, user, then each
    # *.wants entry) is opened relative to the previous directory fd
    # with O_NOFOLLOW|O_DIRECTORY, and the link itself is lstat-ed,
    # read and unlinked relative to the wants directory fd. Ancestors
    # above the home itself are kernel-resolved (candidates are
    # canonical realpathd homes whose ancestors are system dirs).
    # Owner-execution decision: the unlink is done by this (root)
    # rollback process via dirfd+nofollow after target verification;
    # sudo -u <user> rm would reintroduce path traversal through the
    # user-writable home. The target-match check is therefore the
    # recorded-owner equivalence: only a link verified to belong to
    # this home unit is removed.
    #
    # Returns True iff cleanup FAILED for a required tracked link:
    # a target-matched removal failed, or traversal was refused
    # (symlink/ENOTDIR/ELOOP/other OSError) at a component or wants
    # entry that exists. Missing structure is "nothing" (False), and
    # foreign-only links are preserved (False). Never raises: OSError
    # (and ValueError for NUL/surrogate names) per candidate is caught
    # and converted to the FAILED/nothing outcome above. Callers
    # decide retryability per site: ghost drops are best-effort,
    # vanished/created-unit drops keep the service record on FAILED.
    if not isinstance(unit_name, str) or not unit_name or "/" in unit_name or "\x00" in unit_name or unit_name in (".", ".."):
        print(f"  [WARN] refusing wants cleanup for invalid unit name {unit_name!r}", file=sys.stderr)
        return False
    import stat as _stat
    failed = False
    for home in home_candidates or []:
        if not isinstance(home, str) or not home or "\x00" in home:
            continue
        home_lex = home.rstrip("/") or "/"
        unit_dir_lex = "/.config/systemd/user" if home_lex == "/" else home_lex + "/.config/systemd/user"
        expected_target = unit_dir_lex + "/" + unit_name
        _fds = []
        try:
            try:
                parent_fd = os.open(home_lex, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            except FileNotFoundError:
                continue
            except PermissionError as e:
                # Unreadable real home (e.g. non-root test run): cannot
                # inspect it, but O_NOFOLLOW would have returned ELOOP
                # for a symlink, not EACCES/EPERM, so this is not a
                # traversal risk. Skip this candidate; production
                # rollback runs as root and can read real homes.
                print(f"  [WARN] skipping unreadable home {home_lex!r} while cleaning wants links for {unit_name}: {e}", file=sys.stderr)
                continue
            except (OSError, ValueError) as e:
                print(f"  [WARN] refusing to follow symlinked/inaccessible home {home_lex!r} while cleaning wants links for {unit_name}: {e}", file=sys.stderr)
                failed = True
                continue
            _fds.append(parent_fd)
            _missing = False
            _refused = False
            for _comp in (".config", "systemd", "user"):
                try:
                    _next_fd = os.open(_comp, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
                except FileNotFoundError:
                    _missing = True
                    break
                except (OSError, ValueError) as e:
                    print(f"  [WARN] refusing to follow symlinked ancestor {_comp!r} under {home_lex!r} while cleaning wants links for {unit_name}: {e}", file=sys.stderr)
                    _refused = True
                    break
                _fds.append(_next_fd)
                parent_fd = _next_fd
            if _missing:
                continue
            if _refused:
                failed = True
                continue
            unit_fd = parent_fd
            try:
                _entries = sorted(os.listdir(unit_fd))
            except (OSError, ValueError) as e:
                print(f"  [WARN] failed to list wants dirs under {unit_dir_lex} for {unit_name}: {e}", file=sys.stderr)
                failed = True
                continue
            for _entry in _entries:
                if not _entry.endswith(".wants"):
                    continue
                try:
                    _st = os.stat(_entry, dir_fd=unit_fd, follow_symlinks=False)
                except FileNotFoundError:
                    continue
                except (OSError, ValueError) as e:
                    print(f"  [WARN] failed to stat wants entry {_entry!r} under {unit_dir_lex} for {unit_name}: {e}", file=sys.stderr)
                    failed = True
                    continue
                if _stat.S_ISLNK(_st.st_mode):
                    # A symlinked *.wants entry could redirect to a
                    # directory holding an installer link we must not
                    # reach by following it: refused traversal = FAILED.
                    print(f"  [WARN] refusing to follow symlinked wants dir {unit_dir_lex}/{_entry} while cleaning wants links for {unit_name}", file=sys.stderr)
                    failed = True
                    continue
                if not _stat.S_ISDIR(_st.st_mode):
                    continue
                try:
                    _wants_fd = os.open(_entry, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=unit_fd)
                except (OSError, ValueError) as e:
                    print(f"  [WARN] refusing to open wants dir {unit_dir_lex}/{_entry} for {unit_name}: {e}", file=sys.stderr)
                    failed = True
                    continue
                try:
                    try:
                        _lst = os.stat(unit_name, dir_fd=_wants_fd, follow_symlinks=False)
                    except FileNotFoundError:
                        continue
                    except (OSError, ValueError) as e:
                        print(f"  [WARN] failed to stat wants link {_entry}/{unit_name} under {unit_dir_lex}: {e}", file=sys.stderr)
                        failed = True
                        continue
                    if not _stat.S_ISLNK(_lst.st_mode):
                        continue
                    try:
                        _raw = os.readlink(unit_name, dir_fd=_wants_fd)
                    except (OSError, ValueError) as e:
                        print(f"  [WARN] failed to read wants link {_entry}/{unit_name} under {unit_dir_lex}: {e}", file=sys.stderr)
                        failed = True
                        continue
                    _wants_lex = unit_dir_lex + "/" + _entry
                    _resolved = os.path.normpath(_raw if os.path.isabs(_raw) else os.path.join(_wants_lex, _raw))
                    if _resolved != expected_target:
                        print(f"  [PRESERVED FOREIGN WANTS SYMLINK] {_wants_lex}/{unit_name} -> {_raw!r} (not the installer-created link to {expected_target} for {unit_name}); leaving in place")
                        continue
                    try:
                        os.unlink(unit_name, dir_fd=_wants_fd)
                    except (OSError, ValueError) as e:
                        print(f"  [WARN] failed to remove wants symlink {_wants_lex}/{unit_name}: {e}", file=sys.stderr)
                        failed = True
                        continue
                    print(f"  [REMOVED WANTS SYMLINK] {_wants_lex}/{unit_name} (wants enablement for removed unit {unit_name})")
                finally:
                    try:
                        os.close(_wants_fd)
                    except OSError:
                        pass
        except (OSError, ValueError) as e:
            print(f"  [WARN] wants cleanup for {unit_name} under {home_lex!r} failed: {e}", file=sys.stderr)
            failed = True
        finally:
            for _fd in reversed(_fds):
                try:
                    os.close(_fd)
                except OSError:
                    pass
    return failed

def find_backup(rec, target):
    # Prefer the backup recorded at install time. This is the
    # package-upgrade-safe path: after an alsa-ucm-conf upgrade the
    # installer refreshes the record, and rollback restores the upgraded
    # file instead of the first-install original.
    #
    # A record with a non-empty backup_path whose file is GONE from disk
    # is stale (e.g. the refreshed V2 backup was deleted): return None so
    # the caller fails loudly and keeps the record — never guess an older
    # backup by globbing, which would silently restore the wrong version.
    # The glob fallback applies ONLY to records with no recorded path
    # (legacy manifests without the key, or "" recorded by fallback
    # writers such as fix-graphics), and picks the oldest match.
    def containment_ok(candidate):
        # Containment: a candidate must not point rollback at an arbitrary
        # file (e.g. /etc/shadow) outside the backup tree. Resolve only the
        # PARENT: the backup itself is legitimately allowed to be a symlink
        # (an absolute link such as /etc/alternatives/x -> /usr/bin/y would
        # otherwise resolve outside and be refused, breaking uninstall of
        # pre-existing symlinks). A relative-path escape still resolves out,
        # and so does a symlinked timestamp dir or subdirectory.
        #
        # The candidate must lie strictly INSIDE the tree, never be the
        # base itself: no legitimate candidate equals backup_base (writers
        # publish <base>/<timestamp><target> and glob matches are
        # <base>/*/<target>), so the old candidate == base_real allowance
        # is dropped. Basenames "", ".", ".." are rejected outright and
        # the joined path is normalized with normpath: without that,
        # "<base>/.." joined to its parent (the base) and
        # "<base>/ts1/.." both passed a naive startswith check while
        # naming the parent of the base / the base itself.
        # A trailing slash (directory backup_path) names the same entry;
        # strip it before the basename rules so it is not rejected as "".
        stripped = candidate.rstrip("/") or "/"
        base_name = os.path.basename(stripped)
        if base_name in ("", ".", ".."):
            return False
        base_real = os.path.realpath(backup_base)
        parent_real = os.path.realpath(os.path.dirname(stripped) or ".")
        candidate_real = os.path.normpath(os.path.join(parent_real, base_name))
        return candidate_real.startswith(base_real + os.sep)

    if "backup_path" in rec and rec.get("backup_path"):
        recorded_backup = rec["backup_path"].rstrip("/") or "/"
        if not containment_ok(recorded_backup):
            print(f"  [FAILED] recorded backup {recorded_backup} is outside the backup directory {backup_base}; ignoring it and keeping record.", file=sys.stderr)
            return None
        try:
            recorded_backup = verify_backup_snapshot(backup_base, recorded_backup)
        except OSError as e:
            print(f"  [FAILED] cannot verify recorded backup {recorded_backup!r} ({type(e).__name__}); keeping record.", file=sys.stderr)
            return None
        return recorded_backup
    # Escape glob metacharacters: a target like /etc/foo[1] must not match
    # the backup of /etc/foo1.
    legacy_target = target.rstrip("/") or "/"
    try:
        legacy_matches = legacy_backup_candidates(backup_base, legacy_target)
    except OSError as e:
        print(f"  [FAILED] cannot inspect legacy backup candidates below {backup_base} ({type(e).__name__}); keeping record for retry.", file=sys.stderr)
        return None
    for match in legacy_matches:
        match = match.rstrip("/") or "/"
        if not containment_ok(match):
            print(f"  [FAILED] legacy backup {match} is outside the backup directory {backup_base}; skipping it.", file=sys.stderr)
            continue
        return match
    return None

def _chown_entry(src, dst):
    # lchown the entry itself (never follow a symlink) to the backup owner.
    # As root this is a hard failure so the record is kept and retried;
    # unprivileged callers cannot chown foreign owners, so it is
    # best-effort there.
    st = os.lstat(src)
    try:
        os.lchown(dst, st.st_uid, st.st_gid)
    except OSError:
        if os.geteuid() == 0:
            raise

def _copystat_entry(src, dst):
    # Mode/times/xattrs are applied LAST because chown clears setuid/setgid
    # and file capabilities. Symlinks are never followed nor given a chmod.
    is_link = os.path.islink(src)
    try:
        shutil.copystat(src, dst, follow_symlinks=not is_link)
    except (NotImplementedError, OSError):
        if os.geteuid() == 0:
            raise
        # Unprivileged: still re-apply the mode when possible.
        if not is_link:
            try:
                os.chmod(dst, stat.S_IMODE(os.lstat(src).st_mode))
            except OSError:
                pass

def _restore_tree_metadata(src_root, dst_root):
    # Directory restore: chown every entry first (chown clears setuid/setgid
    # and capabilities), then re-apply mode/times/xattrs deepest-first so
    # child writes cannot clobber directory timestamps afterwards.
    entries = ["."]
    for root, dirs, files in os.walk(src_root):
        rel = os.path.relpath(root, src_root)
        for name in dirs + files:
            entries.append(os.path.normpath(os.path.join(rel, name)))

    def entry_paths(rel):
        if rel == ".":
            return src_root, dst_root
        return os.path.join(src_root, rel), os.path.join(dst_root, rel)

    for rel in entries:
        _chown_entry(*entry_paths(rel))
    for rel in sorted(entries, key=lambda p: p.count(os.sep), reverse=True):
        _copystat_entry(*entry_paths(rel))

def _validated_ancestors(rec, target):
    # Parse the optional "ancestors" metadata field for one record.
    # Returns None for a LEGACY record (field absent or not a list;
    # a non-list field warns and is ignored as legacy) — the caller
    # then uses the pre-existing counterpart-mapped parent logic.
    # Returns a dict {normalized path: (uid, gid, mode|None)} for a
    # NEW-format record (any list value, even empty after entry
    # validation — the list shape is the discriminator that its
    # backup-tree ancestors are root stubs, never counterparts).
    # Per-entry validation is lenient (plan §3.4): an invalid entry
    # warns (naming "ancestors") and is dropped, falling back
    # per-entry at restore time — NEVER a per-record failure, because
    # ancestors are auxiliary to the confined cp -a file restore.
    # An invalid mode drops only the mode (ownership still applies);
    # duplicate paths are first-wins.
    if "ancestors" not in rec:
        return None
    raw = rec.get("ancestors")
    if not isinstance(raw, list):
        print(f"Warning: ignoring malformed \"ancestors\" field for {target}: value is not a list; treating the record as legacy for recreated-parent ownership", file=sys.stderr)
        return None
    parent_norm = os.path.normpath(os.path.dirname(target) or "/")
    validated = {}
    for ent in raw:
        if not isinstance(ent, dict):
            print(f"Warning: dropping invalid \"ancestors\" entry for {target}: entry {ent!r} is not an object; recreated-parent ownership will fall back for that path", file=sys.stderr)
            continue
        path = ent.get("path")
        if not isinstance(path, str) or not path.startswith("/") or "\x00" in path:
            print(f"Warning: dropping invalid \"ancestors\" entry for {target}: path {path!r} is not an absolute path string; recreated-parent ownership will fall back for that path", file=sys.stderr)
            continue
        try:
            path.encode("utf-8")
        except Exception:
            print(f"Warning: dropping invalid \"ancestors\" entry for {target}: path {path!r} is not encodable as UTF-8; recreated-parent ownership will fall back for that path", file=sys.stderr)
            continue
        if os.path.normpath(path) != path:
            print(f"Warning: dropping invalid \"ancestors\" entry for {target}: path {path!r} is not normalized; recreated-parent ownership will fall back for that path", file=sys.stderr)
            continue
        if not (path == "/" or parent_norm == path or parent_norm.startswith(path.rstrip("/") + "/")):
            print(f"Warning: dropping invalid \"ancestors\" entry for {target}: path {path!r} is not an ancestor of the target parent {parent_norm!r}; recreated-parent ownership will fall back for that path", file=sys.stderr)
            continue
        uid = ent.get("uid")
        gid = ent.get("gid")
        if type(uid) is not int or type(gid) is not int or not (0 <= uid <= 2**31 - 1) or not (0 <= gid <= 2**31 - 1):
            print(f"Warning: dropping invalid \"ancestors\" entry for {target}: uid/gid {uid!r}/{gid!r} for {path!r} are not integers in [0, 2^31-1]; recreated-parent ownership will fall back for that path", file=sys.stderr)
            continue
        mode = None
        if "mode" in ent:
            _mode_val = ent["mode"]
            if type(_mode_val) is int and 0 <= _mode_val <= 0o7777:
                mode = _mode_val
            else:
                print(f"Warning: ignoring invalid \"ancestors\" mode {_mode_val!r} for {target} at {path!r}: not an integer in [0, 0o7777]; applying recorded ownership without a recorded mode", file=sys.stderr)
        if path in validated:
            print(f"Warning: ignoring duplicate \"ancestors\" entry for {target} at {path!r}; first entry wins", file=sys.stderr)
            continue
        validated[path] = (uid, gid, mode)
    return validated

from contextlib import contextmanager, ExitStack, suppress

@contextmanager
def _open_regular_backup(src):
    # Do not block on a FIFO substituted after the tree preflight.
    fd = os.open(src, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as source:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError(f"not a regular backup file: {src!r}")
        yield source

def _copy_regular_file(src, dst):
    with _open_regular_backup(src) as source, open(dst, "wb") as output:
        shutil.copyfileobj(source, output)
    return dst

def _fsync_dir_best_effort(d):
    # Best-effort directory fsync after a replace so the rename itself
    # is durable; filesystems without directory fsync must not fail a
    # completed restore.
    try:
        fd = os.open(d or ".", os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass

@contextmanager
def _user_leaf_parent(target, prefixes, expected_parent=None):
    parent, leaf = os.path.split(target)
    if leaf in ("", ".", ".."):
        raise RuntimeError("invalid user file target")
    # Same frozen-parent binding as the system path: verify the
    # canonical parent and anchor before opening, pin the parent by
    # walking from the verified anchor fd, and re-check the pinned
    # identity after the open. Residual window: a parent freshly
    # created by pathname makedirs in restore_backup (parent_id was
    # None at capture) is bound by the canonical-path/anchor checks
    # around creation plus the created-inode check threaded in as
    # expected_parent; an alias flip during makedirs itself can at
    # most create empty directories in the wrong tree, never publish.
    _verify_expected_parent(target, expected_parent)
    if expected_parent is not None:
        pfd = _open_expected_parent(expected_parent)
    else:
        pfd = os.open(parent, os.O_PATH | os.O_DIRECTORY)
    try:
        pinned_parent = os.readlink(f"/proc/self/fd/{pfd}")
        if not _prefix_contains(pinned_parent, prefixes):
            raise RuntimeError("user file parent outside its recorded scope")
        _verify_parent_still_in_scope(target, prefixes)
        _verify_expected_parent(target, expected_parent)
        if expected_parent is not None:
            if pinned_parent != expected_parent[0]:
                raise RuntimeError("user file parent changed during rollback")
            if expected_parent[1] is not None:
                pinned_st = os.fstat(pfd)
                if (pinned_st.st_dev, pinned_st.st_ino) != expected_parent[1]:
                    raise RuntimeError("user file parent changed during rollback")
        if not os.path.samestat(os.fstat(pfd), os.stat(parent)):
            raise RuntimeError("user file parent changed during rollback")
        yield pfd, leaf
    finally:
        os.close(pfd)

def _remove_user_leaf(target, prefixes, expected_parent=None):
    # An absent parent or leaf is already reconciled. Permission errors
    # and directory conflicts must keep the record. Never recurse.
    try:
        os.lstat(target)
    except FileNotFoundError:
        # The pathname lstat above cannot distinguish the leaf
        # legitimately absent under the frozen parent from an alias
        # flipped (after the drift-check capture) to a same-scope
        # tree that lacks the leaf. Revalidate the frozen parent
        # identity before consuming the record: a mismatch raises
        # and the caller retains the record (the frozen file in the
        # original tree is then not orphaned). allow_missing_parent
        # keeps the legitimate case working: a parent that did not
        # exist at capture (parent_id None) and is still absent under
        # the verified anchor is already reconciled, while a parent
        # that existed at capture must still be that same inode.
        _verify_expected_parent(target, expected_parent, allow_missing_parent=True)
        print(f"  [NOTE] {target} was created by install and is already gone; dropping record.")
        return
    with _user_leaf_parent(target, prefixes, expected_parent) as (pfd, leaf):
        _verify_expected_parent(target, expected_parent)
        os.unlink(leaf, dir_fd=pfd)
        try:
            os.stat(leaf, dir_fd=pfd, follow_symlinks=False)
        except FileNotFoundError:
            print(f"  [REMOVED FILE] {target}")
            return
        raise RuntimeError(f"user file {target} still exists after removal")

def _restore_user_leaf(source, target, prefixes, expected_parent=None):
    # The parent is writable by the session owner. Pin it and the private
    # staging directory, and never reopen a staged regular file by name.
    with _user_leaf_parent(target, prefixes, expected_parent) as (pfd, leaf), ExitStack() as stack:
        pinned = f"/proc/self/fd/{pfd}"
        stage = tempfile.mkdtemp(dir=pinned, prefix=".rollback-")
        dfd = os.open(stage, os.O_DIRECTORY | os.O_NOFOLLOW)
        stack.callback(os.close, dfd)
        directory = os.fstat(dfd)
        if directory.st_uid != os.geteuid() or directory.st_mode & 0o077:
            raise RuntimeError("unsafe user restore staging directory")

        created = False
        def cleanup():
            if created:
                with suppress(FileNotFoundError):
                    os.unlink("entry", dir_fd=dfd)
            with suppress(FileNotFoundError):
                if os.path.samestat(directory, os.lstat(stage)):
                    os.rmdir(stage)

        stack.callback(cleanup)
        staged = f"/proc/self/fd/{dfd}/entry"
        st = os.lstat(source)
        if stat.S_ISLNK(st.st_mode):
            os.symlink(os.readlink(source), "entry", dir_fd=dfd)
            created = True
            _chown_entry(source, staged)
            _copystat_entry(source, staged)
        else:
            fd = os.open("entry", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=dfd)
            created = True
            with os.fdopen(fd, "wb") as output, _open_regular_backup(source) as original:
                if not stat.S_ISREG(st.st_mode) or not os.path.samestat(st, os.fstat(original.fileno())):
                    raise RuntimeError("changed user restore source")
                shutil.copyfileobj(original, output)
                output.flush()
                try:
                    os.fchown(fd, st.st_uid, st.st_gid)
                except OSError:
                    if os.geteuid() == 0:
                        raise
                # Restore xattrs, modes (including setid) and times after
                # chown, through the still-open file descriptor.
                _copystat_entry(source, f"/proc/self/fd/{fd}")
                os.fsync(fd)
        _verify_parent_still_in_scope(target, prefixes)
        _verify_expected_parent(target, expected_parent)
        if expected_parent is not None and expected_parent[1] is not None:
            pinned_st = os.fstat(pfd)
            if (pinned_st.st_dev, pinned_st.st_ino) != expected_parent[1]:
                raise RuntimeError("user restore parent changed before publication")
        if not os.path.samestat(os.fstat(pfd), os.stat(os.path.dirname(target))):
            raise RuntimeError("user restore parent changed before publication")
        os.replace("entry", leaf, src_dir_fd=dfd, dst_dir_fd=pfd)
        created = False
        _verify_expected_parent(target, expected_parent)
        _fsync_dir_best_effort(pinned)

def _discard_restore_entry(dfd):
    # Never descend through a symlink. Linux rmtree uses fd-relative
    # traversal internally, including for descendants of a directory.
    try:
        mode = os.stat("entry", dir_fd=dfd, follow_symlinks=False).st_mode
    except FileNotFoundError:
        return
    if stat.S_ISDIR(mode):
        if not shutil.rmtree.avoids_symlink_attacks:
            raise RuntimeError("safe directory cleanup unavailable")
        shutil.rmtree(f"/proc/self/fd/{dfd}/entry")
    else:
        os.unlink("entry", dir_fd=dfd)

def _private_restore_stage(st):
    # A setgid parent gives mkdtemp the same group and setgid bit.
    # Neither grants access while group and other permissions are zero.
    return st.st_uid == os.geteuid() and stat.S_IMODE(st.st_mode) in (0o700, 0o2700)

def _trusted_restore_parent(pfd):
    parent = os.fstat(pfd)
    return parent.st_uid == os.geteuid() and not parent.st_mode & 0o022

def _restore_stage_path(parent, stage, dfd):
    if dfd is not None:
        with suppress(OSError):
            return os.readlink(f"/proc/self/fd/{dfd}")
    return os.path.join(parent, os.path.basename(stage))

def _cleanup_restore_stage(pfd, stage, directory, dfd, marker, parent):
    # Cleanup must never replace a build error or invalidate a verified
    # publication. Do not remove a replacement at the old stage name.
    try:
        if directory is None:
            # The initial lstat failed, so the stage identity was never
            # verified: warn (via the handler below) and preserve it
            # rather than removing an unverified directory or leaking
            # it silently.
            raise RuntimeError("restore stage identity unverified")
        if marker is not None:
            _discard_restore_entry(dfd)
            with suppress(FileNotFoundError):
                os.unlink(marker, dir_fd=dfd)
        elif not _trusted_restore_parent(pfd):
            # Without a marker only remove an empty directory whose
            # creation we can trust, never unverified contents.
            raise RuntimeError("cannot verify unmarked stage in writable parent")
        if not os.path.samestat(directory, os.lstat(stage)):
            raise RuntimeError("restore stage identity changed")
        os.rmdir(os.path.basename(stage), dir_fd=pfd)
    except Exception as exc:
        path = _restore_stage_path(parent, stage, dfd)
        with suppress(OSError):
            print(f"Warning: restore stage cleanup failed for {path!r}: {exc!r}", file=sys.stderr)

def _build_marker(pfd, dfd, prefix):
    parent, stage = os.fstat(pfd), os.fstat(dfd)
    return f"building-v1-{parent.st_ino}-{stage.st_dev}-{stage.st_ino}-{prefix}"

def _recover_restore_builds(pfd, prefix):
    import fcntl
    if not _trusted_restore_parent(pfd):
        return
    # Only a private, idle, marked build can be discarded. The marker
    # is removed and the stage synced BEFORE exchange, so a displaced
    # original can never qualify. Leave legacy and ambiguous temps alone.
    for name in os.listdir(pfd):
        if not name.startswith(prefix):
            continue
        try:
            dfd = os.open(name, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=pfd)
        except OSError:
            continue
        try:
            st = os.fstat(dfd)
            if not _private_restore_stage(st):
                continue
            fcntl.flock(dfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            marker = _build_marker(pfd, dfd, prefix)
            names = set(os.listdir(dfd))
            if names not in ({marker}, {marker, "entry"}):
                continue
            info = os.stat(marker, dir_fd=dfd, follow_symlinks=False)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or info.st_nlink != 1 or info.st_size or stat.S_IMODE(info.st_mode) != 0o600):
                continue
            _discard_restore_entry(dfd)
            os.unlink(marker, dir_fd=dfd)
            if os.path.samestat(st, os.stat(name, dir_fd=pfd, follow_symlinks=False)):
                os.rmdir(name, dir_fd=pfd)
        except OSError:
            continue  # Busy, changed or not safely removable.
        finally:
            os.close(dfd)

def _exchange_restore_entry(dfd, pfd, leaf):
    # Linux RENAME_EXCHANGE handles nonempty directories and mixed types
    # atomically. Failure must never fall back to a two-rename gap. The
    # caller gates the one mixed case that must stay a conflict: a
    # directory entry over an existing non-directory target.
    import ctypes
    rename = ctypes.CDLL(None, use_errno=True).renameat2
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(dfd, b"entry", pfd, os.fsencode(leaf), 2) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), leaf)

def restore_backup(original_backup, target, rec_user=None, expected_prefixes=None, rec_ancestors=None, expected_parent=None):
    # Atomic restore: build the restored content at a unique temp sibling
    # in the target parent directory, then rename it into place. Any
    # validation/copy failure removes only the temp and leaves the
    # current target untouched; the caller keeps the record for retry.
    # Validate the backup type (and, for dirs, every entry) BEFORE
    # building/swapping anything, so a bogus backup (e.g. a socket, or a
    # fifo/socket inside a directory backup that copytree would choke
    # or block on) fails this record without destroying the target.
    original_backup = original_backup.rstrip("/") or "/"
    if not (os.path.islink(original_backup) or os.path.isdir(original_backup) or os.path.isfile(original_backup)):
        raise RuntimeError(f"backup {original_backup} is not a file, directory, or symlink")
    if os.path.isdir(original_backup) and not os.path.islink(original_backup):
        if rec_user:
            raise RuntimeError("user recovery requires a regular file or symlink, not a directory")
        for root, dirs, files in os.walk(original_backup):
            for entry in dirs + files:
                entry_path = os.path.join(root, entry)
                if not (os.path.islink(entry_path) or os.path.isdir(entry_path) or os.path.isfile(entry_path)):
                    raise RuntimeError(f"backup entry {entry_path} is not a file, directory, or symlink")
    parent = os.path.dirname(target)
    # TOCTOU recheck before the first mutation (makedirs): the
    # expected prefixes were established when the record was
    # validated; refuse to proceed if the parent has been swapped
    # out of scope since. The caller keeps the record (per-record
    # failure) and siblings proceed.
    _verify_parent_still_in_scope(target, expected_prefixes)
    # Frozen-parent recheck before makedirs: expected_parent was
    # captured by the caller at drift-check time (canonical parent
    # path + dev/ino of the parent when it existed, else of its
    # nearest existing ancestor). A same-scope alias flip since the
    # drift check is refused here instead of pinning the wrong tree.
    _verify_expected_parent(target, expected_parent, allow_missing_parent=True)
    # Ownership helper (used for newly created parents below and for
    # the restored entries after the swap): the lstat owner of the
    # backup counterpart ALWAYS wins (cp -a preserved the original
    # uid/gid, including non-primary groups and root-owned originals
    # in a user home). The record user is a FALLBACK only, when the
    # counterpart is missing or lstat fails; with no resolvable
    # fallback, warn and return None (keep the current owner, no
    # chown) — never homogenise to the record user.
    def _counterpart_owner(counterpart_path, restored_path):
        try:
            counterpart_stat = os.lstat(counterpart_path)
            return (counterpart_stat.st_uid, counterpart_stat.st_gid)
        except OSError as e:
            if rec_user:
                try:
                    pw = cached_owner(rec_user)
                    return (pw.pw_uid, pw.pw_gid)
                except KeyError:
                    print(f"Warning: cannot resolve user {rec_user!r} for ownership of restored {restored_path} (backup counterpart {counterpart_path} unavailable: {e}); keeping current owner", file=sys.stderr)
                    return None
            print(f"Warning: could not lstat backup counterpart {counterpart_path} for restored {restored_path}: {e}; keeping current owner", file=sys.stderr)
            return None
    # Record which ancestors of the target parent do not yet exist
    # BEFORE makedirs, so exactly the newly created chain can be
    # chowned afterwards (root-created parents would otherwise stay
    # root-owned and unwritable by the owning user).
    missing_parents = []
    _cursor = parent
    while _cursor and not os.path.lexists(_cursor):
        missing_parents.append(_cursor)
        _next_cursor = os.path.dirname(_cursor)
        if _next_cursor == _cursor:
            break
        _cursor = _next_cursor
    if parent:
        os.makedirs(parent, exist_ok=True)
    # Revalidate the frozen parent immediately after makedirs: an
    # alias flipped during creation (after the pre-makedirs check
    # passed) must be refused before any chown, staging or pinning
    # touches the wrong tree; at most empty directories were created
    # there. When the parent did not exist at capture time, bind the
    # just-created parent inode (stated via its frozen canonical
    # path, under the verified anchor) for the fd-level checks below
    # and in the user-leaf path.
    _verify_expected_parent(target, expected_parent)
    effective_parent = expected_parent
    if expected_parent is not None and expected_parent[1] is None and parent:
        _created_parent = os.stat(expected_parent[0])
        effective_parent = (expected_parent[0], (_created_parent.st_dev, _created_parent.st_ino), expected_parent[2], expected_parent[3])
    if missing_parents and os.geteuid() == 0:
        # TOCTOU recheck before chowning the new chain, mirroring the
        # restored-entry ownership below.
        # A failure here raises (per-record failure, record kept)
        # before the build/swap, leaving the target untouched.
        # Ownership/mode source per recreated parent:
        # - NEW-format records (rec_ancestors is a dict, see
        #   _validated_ancestors): the RECORDED ancestor metadata,
        #   matched by normalized logical path. The backup-tree
        #   ancestors of a new-format record are root/admin-owned
        #   store dirs (backup_file no longer chowns them), so the
        #   counterpart must NEVER be consulted in this branch. A
        #   missing/invalid entry warns and falls back to the record
        #   user (primary gid), else warns and keeps the current
        #   owner. A recorded mode is applied with chmod AFTER the
        #   lchown (chown may clear setid bits), overriding the
        #   makedirs umask mode for this dir only.
        # - LEGACY records (rec_ancestors is None: field absent or
        #   non-list): dirname(original_backup) corresponds to
        #   dirname(target) for recorded and glob-fallback backups
        #   alike, so a created dir maps to its counterpart via its
        #   relpath from the target parent (bounded below before
        #   trusting it); a missing counterpart takes the record-user
        #   fallback inside _counterpart_owner (or warn + leave, for
        #   system records). Modes are NOT restored in this branch:
        #   legacy backups recorded no ancestor modes (backup
        #   ancestors carry ownership only), so a counterpart chmod
        #   would restore the mkdir -p default, not the source mode;
        #   created dirs keep their makedirs default mode.
        # Pre-existing parents are never in missing_parents, so they
        # keep their current owner AND mode in both branches.
        _verify_parent_still_in_scope(target, expected_prefixes)
        _backup_parent_norm = os.path.normpath(os.path.dirname(original_backup))
        _backup_parent_real = os.path.realpath(_backup_parent_norm)
        _base_real = os.path.realpath(backup_base)
        _base_prefix = "/" if _base_real == "/" else _base_real.rstrip("/") + "/"
        for _new_dir in missing_parents:
            # Per-dir TOCTOU recheck before the chown of this dir (in
            # addition to the pre-loop recheck above): a parent
            # swapped out of scope during the loop must not be
            # chowned through the escape. A failure raises
            # (per-record failure, record kept) like the pre-loop
            # recheck.
            # A missing scope root may itself need restoration. Never
            # apply recorded metadata to its out-of-scope ancestors.
            _verify_parent_still_in_scope(target, expected_prefixes)
            _verify_expected_parent(target, effective_parent)
            if expected_prefixes is not None and not _prefix_contains(_target_key(_new_dir), expected_prefixes):
                continue
            if os.path.islink(_new_dir):
                raise RuntimeError(f"recreated directory {_new_dir} became a symlink")
            _new_owner = None
            _new_mode = None
            if rec_ancestors is not None:
                # New-format record: recorded metadata only (never
                # the root-stub backup counterpart). Exact
                # normalized-path match; no match warns and falls
                # back to the record user, else warn + keep current.
                _ancestor_key = os.path.normpath(_new_dir)
                _ancestor_meta = rec_ancestors.get(_ancestor_key)
                if _ancestor_meta is not None:
                    _new_owner = (_ancestor_meta[0], _ancestor_meta[1])
                    _new_mode = _ancestor_meta[2]
                elif rec_user:
                    print(f"Warning: ancestors metadata for {target} has no valid entry for newly created parent directory {_new_dir}; falling back to record user {rec_user!r} for its ownership", file=sys.stderr)
                    try:
                        _pw = cached_owner(rec_user)
                        _new_owner = (_pw.pw_uid, _pw.pw_gid)
                    except KeyError:
                        print(f"Warning: ancestors metadata for {target} has no valid entry for newly created parent directory {_new_dir} and record user {rec_user!r} cannot be resolved; keeping current owner", file=sys.stderr)
                        _new_owner = None
                else:
                    print(f"Warning: ancestors metadata for {target} has no valid entry for newly created parent directory {_new_dir} and no record user fallback is available; keeping current owner", file=sys.stderr)
                    _new_owner = None
            else:
                # Legacy record: bound the mapped counterpart before
                # trusting it. A created parent maps via its relpath
                # from the target parent, so the leaf parent maps to
                # dirname(backup) itself and grandparents map to its
                # ancestors in the backup tree. Require the
                # parent-resolved (realpath -m equivalent: realpath
                # on the normpath-joined path) mapped path to be
                # dirname(backup) itself, under it, or an ancestor
                # of it — and strictly under the real backup base in
                # every case. A mapped path outside that bound (e.g.
                # a shallow hand-seeded backup_path joined with
                # enough ".." segments to walk above the base, or a
                # backup-tree symlink resolving outside the base) is
                # not used for ownership: fall back to the record
                # user if resolvable, else warn and skip the chown.
                _counterpart_dir = os.path.normpath(os.path.join(os.path.dirname(original_backup), os.path.relpath(_new_dir, parent)))
                _counterpart_real = os.path.realpath(_counterpart_dir)
                _counterpart_parent_prefix = "/" if _backup_parent_real == "/" else _backup_parent_real.rstrip("/") + "/"
                _counterpart_root_prefix = "/" if _counterpart_real == "/" else _counterpart_real.rstrip("/") + "/"
                _in_bound = (
                    _counterpart_real != _base_real
                    and _counterpart_real.startswith(_base_prefix)
                    and (
                        _counterpart_real == _backup_parent_real
                        or _counterpart_real.startswith(_counterpart_parent_prefix)
                        or _backup_parent_real.startswith(_counterpart_root_prefix)
                    )
                )
                if _in_bound:
                    _new_owner = _counterpart_owner(_counterpart_dir, _new_dir)
                elif rec_user:
                    try:
                        _pw = cached_owner(rec_user)
                        _new_owner = (_pw.pw_uid, _pw.pw_gid)
                    except KeyError:
                        print(f"Warning: cannot resolve user {rec_user!r} for ownership of newly created parent directory {_new_dir} (mapped backup counterpart {_counterpart_dir} is outside the backup base); keeping current owner", file=sys.stderr)
                        _new_owner = None
                else:
                    print(f"Warning: mapped backup counterpart {_counterpart_dir} for newly created parent directory {_new_dir} is outside the backup base and no record user fallback is available; keeping current owner", file=sys.stderr)
                    _new_owner = None
            # Apply both operations to the same scoped directory without
            # following a final link or re-resolving a renamed ancestor.
            ancestor_fd = os.open(_new_dir, os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                pinned = os.readlink(f"/proc/self/fd/{ancestor_fd}")
                if expected_prefixes is not None and not _prefix_contains(pinned, expected_prefixes):
                    raise RuntimeError(f"recreated directory {_new_dir} moved outside scope")
                if effective_parent is not None:
                    _expected_new_dir = os.path.normpath(os.path.join(effective_parent[0], os.path.relpath(_new_dir, parent)))
                    if pinned != _expected_new_dir:
                        raise RuntimeError(f"recreated directory {_new_dir} moved outside its frozen parent")
                if _new_owner is not None:
                    os.fchown(ancestor_fd, *_new_owner)
                if _new_mode is not None:
                    os.fchmod(ancestor_fd, _new_mode)
            finally:
                os.close(ancestor_fd)
    if rec_user:
        return _restore_user_leaf(original_backup, target, expected_prefixes, effective_parent)
    import fcntl, hashlib
    leaf = os.path.basename(target)
    prefix = ".rollback-" + hashlib.sha256(os.fsencode(leaf)).hexdigest() + "-"
    with ExitStack() as stack:
        if effective_parent is not None:
            # Pin the frozen parent from the verified anchor fd so a
            # pathname alias flip cannot redirect the pin.
            pfd = _open_expected_parent(effective_parent)
        else:
            pfd = os.open(parent or ".", os.O_RDONLY | os.O_DIRECTORY)
        stack.callback(os.close, pfd)
        pinned = f"/proc/self/fd/{pfd}"

        def verify_parent():
            _verify_parent_still_in_scope(target, expected_prefixes)
            pinned_parent = os.readlink(pinned)
            if expected_prefixes is not None and not _prefix_contains(pinned_parent, expected_prefixes):
                raise RuntimeError(f"pinned parent of {target} outside scope")
            if effective_parent is not None:
                _verify_expected_parent(target, effective_parent)
                if pinned_parent != effective_parent[0]:
                    raise RuntimeError(f"pinned parent of {target} changed during restore")
                if effective_parent[1] is not None:
                    pinned_st = os.fstat(pfd)
                    if (pinned_st.st_dev, pinned_st.st_ino) != effective_parent[1]:
                        raise RuntimeError(f"pinned parent of {target} changed during restore")
            if not os.path.samestat(os.fstat(pfd), os.stat(parent or ".")):
                raise RuntimeError(f"parent of {target} changed during restore")

        verify_parent()
        _recover_restore_builds(pfd, prefix)
        # This rollback worker is single-threaded. Keep a restrictive
        # caller umask from stripping owner access before open.
        previous_mask = os.umask(0o077)
        try:
            stage = tempfile.mkdtemp(dir=pinned, prefix=prefix)
        finally:
            os.umask(previous_mask)
        dfd = None
        marker = None
        disposable = True
        directory = None
        try:
            directory = os.lstat(stage)
            if not stat.S_ISDIR(directory.st_mode) or directory.st_uid != os.geteuid():
                raise RuntimeError("unsafe system restore staging directory")
            dfd = os.open(stage, os.O_DIRECTORY | os.O_NOFOLLOW)
            stack.callback(os.close, dfd)
            fcntl.flock(dfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if (not os.path.samestat(directory, os.fstat(dfd)) or os.listdir(dfd)
                    or not os.path.samestat(directory, os.lstat(stage))):
                raise RuntimeError("system restore staging directory changed")
            if not _private_restore_stage(os.fstat(dfd)):
                # Only normalize an empty, pinned stage under a parent
                # whose entries cannot be exchanged by another user.
                if not _trusted_restore_parent(pfd):
                    raise RuntimeError("unsafe system restore staging directory")
                os.fchmod(dfd, 0o700)
                if not _private_restore_stage(os.fstat(dfd)) or os.listdir(dfd):
                    raise RuntimeError("unsafe system restore staging directory")
            marker_name = _build_marker(pfd, dfd, prefix)
            marker_fd = os.open(marker_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=dfd)
            marker = marker_name
            try:
                os.fchmod(marker_fd, 0o600)
            finally:
                os.close(marker_fd)
            tmp = f"/proc/self/fd/{dfd}/entry"
            # Apply metadata inside the private directory, before publication.
            if os.path.islink(original_backup):
                os.symlink(os.readlink(original_backup), "entry", dir_fd=dfd)
                _chown_entry(original_backup, tmp)
                _copystat_entry(original_backup, tmp)
            elif os.path.isdir(original_backup):
                shutil.copytree(original_backup, tmp, symlinks=True, copy_function=_copy_regular_file)
                _restore_tree_metadata(original_backup, tmp)
            else:
                _copy_regular_file(original_backup, tmp)
                _chown_entry(original_backup, tmp)
                _copystat_entry(original_backup, tmp)
            _fsync_tree(tmp)
            os.unlink(marker, dir_fd=dfd)
            _fsync_directory(dfd, stage)
            verify_parent()
            try:
                old = os.stat(leaf, dir_fd=pfd, follow_symlinks=False)
            except FileNotFoundError:
                old = None
            new = os.stat("entry", dir_fd=dfd, follow_symlinks=False)
            if old is not None and stat.S_ISDIR(new.st_mode) and not stat.S_ISDIR(old.st_mode):
                # Deliberate conflict (pre-exchange contract): a directory
                # backup cannot replace an existing non-directory entry.
                # Exchanging here would publish the directory, delete the
                # displaced file/symlink in stage cleanup and consume the
                # record, breaking retry-after-removing-the-conflict
                # semantics that rollback consumers (e.g. the audio
                # deferred ALSA restore) rely on. Fail before any swap: the
                # finally cleanup discards the built entry, the target stays
                # untouched and the caller keeps the record for retry once
                # the conflicting entry is removed. Directory-over-directory
                # and file/symlink-over-directory remain exchangeable, as
                # they were under the previous rename-aside swap.
                raise RuntimeError(f"directory backup cannot replace non-directory entry {target}; remove the conflicting entry and re-run rollback to restore it")
            if old and (stat.S_ISDIR(old.st_mode) or stat.S_ISDIR(new.st_mode)):
                disposable = False
                try:
                    _exchange_restore_entry(dfd, pfd, leaf)
                except (OSError, ImportError, AttributeError):
                    disposable = True  # syscall failed or was unavailable
                    raise
            else:
                os.replace("entry", leaf, src_dir_fd=dfd, dst_dir_fd=pfd)
            if not disposable:
                # Persist the displaced entry before disposing of it.
                _fsync_directory(dfd, stage)
            _fsync_directory(pfd, parent)
            verify_parent()
            if not os.path.samestat(new, os.stat(leaf, dir_fd=pfd, follow_symlinks=False)):
                raise RuntimeError(f"restored target {target} changed during publication")
            if not disposable and not os.path.samestat(old, os.stat("entry", dir_fd=dfd, follow_symlinks=False)):
                raise RuntimeError(f"unexpected displaced entry during restore of {target}")
            disposable = True
        finally:
            if not disposable:
                with suppress(OSError):
                    print(f"Warning: keeping possible original in {_restore_stage_path(parent, stage, dfd)!r} for manual recovery", file=sys.stderr)
            else:
                _cleanup_restore_stage(pfd, stage, directory, dfd, marker, parent)

# Full structural validation; a corrupt/unreadable manifest aborts loudly
# and preserves the file byte-for-byte (no tmp write / os.replace happens
# on this path). A manifest that vanished meanwhile is a no-op.
if not lock_manifest(manifest_path, allow_missing_parent=True):
    sys.exit(0)
data, kind, detail = load_manifest(manifest_path)
if kind == "absent":
    sys.exit(0)
if kind == "unreadable":
    print(f"Error: unreadable install manifest {manifest_path}: {detail}", file=sys.stderr)
    sys.exit(1)
if kind == "corrupt":
    print(f"Error: corrupt install manifest {manifest_path}: {detail}" + _diag_suffix(manifest_path), file=sys.stderr)
    sys.exit(1)

# Deepcopy: the baseline fill below mutates record dicts in place, and the
# final-write changed comparison must still see the pre-fill records.
original_records = copy.deepcopy(data.get("records", []))
original_services = copy.deepcopy(data.get("services", []))

# Duplicate keys are GLOBAL (computed over every record, not just the
# selected component): two individually valid file records for one target
# may claim contradictory originals, and executing them sequentially
# would restore-then-delete (or vice versa) and report success. The
# loops below refuse every record whose key is duplicated - keeping all
# copies untouched - while valid siblings of other keys still roll back.
# Extraction is tolerant (dict records with a non-empty string target,
# resp. component+name): malformed entries keep failing per-record below,
# and a single record with extra fields counts exactly once.
# Freeze the canonical key of each record NOW, before any mutation: a record
# that restores/removes a symlinked parent changes how later targets
# resolve, so a live recomputation would let an initially-duplicate
# record escape the duplicate set (deleting the new referent) or let two
# initially-distinct records silently collide. The file loop compares
# its current key against this snapshot and refuses on drift. The freeze
# is made DURABLE before any mutation: when this run selects at least
# one record, every record whose target canonicalizes and that lacks a
# "_canonical_key" baseline gets its initial key persisted as that
# baseline (protective write below, before the service/file loops), so
# a later invocation - possibly for a different component, possibly
# after the ancestor flip this very run performed - trusts the stored
# baseline (when a usable non-empty string) as the effective key,
# read lexically and never re-resolved, instead of re-snapshotting
# the flipped referent. A stored baseline is trusted only lexically:
# its ancestors are not re-resolved at read time, so when the
# baseline own ancestor flips (a real dir restored as a symlink
# elsewhere) the stored string still names the pre-flip referent and
# the drift refuses; handcrafted symlink-spelled baselines likewise
# drift-refuse for manual repair (deliberate fail-closed semantics).
# If that protective write fails, save_or_exit exits before any
# mutation, so no run can lose the only copy of the old key; the
# quarantine markers written at the end then only ever land on an
# already-baselined manifest.
# Zero-match runs fill nothing and write nothing. On top of the
# baseline, a duplicate or drift refusal also PERSISTS a
# "_rollback_quarantine" marker on the kept record copy (see the file
# loop): on every later run the marker makes the record invalid to
# validate/readers/writers and rollback refuses it unchanged before
# the duplicate/drift checks, so a quarantined record can never become
# executable by stealth on a rerun - only a manual manifest repair
# that removes the marker AND the baseline (and the duplicate partner
# / drift cause) lets it execute again. Scope-skip records get NO
# marker but DO get a baseline when a selected rollback runs: a
# selected ancestor record may flip their referent, and the baseline
# is what lets their own later run drift-refuse instead of acting on
# the new referent. Malformed/NUL records get no marker; a record
# whose target cannot canonicalize (initial key None) or whose initial
# key is unusable (e.g. NUL in the basename) gets no baseline either,
# and its own per-entry validation refuses it every run regardless.
# Extraction is tolerant via _target_key_safe (None for a
# non-dict/non-string/empty target or one that cannot be
# canonicalized): malformed entries are reported by their own
# per-entry validation below, never by a global traceback here.
initial_target_keys = [
    _target_key_safe(rec["target"]) if isinstance(rec, dict)
    and isinstance(rec.get("target"), str) and rec["target"] else None
    for rec in data.get("records", [])]
baseline_records = data.get("records", [])


has_selected_record = any(
    _selected_for_baseline(rec, target_comp)
    and initial_target_keys[i] is not None
    for i, rec in enumerate(baseline_records))
filled_baseline = False
if has_selected_record:
    for i, rec in enumerate(baseline_records):
        if isinstance(rec, dict) and initial_target_keys[i] is not None \
                and not _path_unusable(initial_target_keys[i]) \
                and "_canonical_key" not in rec:
            rec["_canonical_key"] = initial_target_keys[i]
            filled_baseline = True
    if filled_baseline:
        # Persist baselines BEFORE the service/file loops mutate
        # anything; save_or_exit exits(1) on failure with no traceback.
        save_or_exit(manifest_path, data)
# Effective key per record: the stored baseline when usable
# (_baseline_key: a non-empty string, not _path_unusable), read
# lexically, else this run frozen snapshot. Lexical reading here
# mirrors the readers/validate helpers exactly, so a handcrafted
# baseline spelling that differs only lexically (empty segments such
# as "//", "." segments, a trailing slash) reads undrifted everywhere
# instead of drift-quarantining only in rollback; legit minted/filled
# baselines are already canonical keys and fixed points of the
# lexical normalization, so their effective key is unchanged. A
# handcrafted symlink-spelled baseline is NOT remapped: it compares
# lexically against the live key and drift-refuses for manual repair.
# Duplicate detection and the file-loop drift comparison both use
# it, so a baseline written by an earlier run pins the pre-flip
# referent across component boundaries and retries.
effective_target_keys = []
for i, rec in enumerate(baseline_records):
    baseline_key = _baseline_key(rec)
    if baseline_key is not None:
        effective_target_keys.append(baseline_key)
    else:
        effective_target_keys.append(
            initial_target_keys[i] if i < len(initial_target_keys) else None)
dup_targets = _dup_keys(effective_target_keys, lambda k: k)
dup_services = _dup_keys(
    data.get("services", []),
    lambda s: (s["component"], s["name"], service_scope(s)) if isinstance(s, dict)
    and isinstance(s.get("component"), str) and s["component"]
    and isinstance(s.get("name"), str) and s["name"] else None)

release_owners = rollback_release_plan(data, target_comp, shared_wp_target, shared_modprobe_target)

# Service state is restored in two phases around the file records: teardown
# (disable/stop) BEFORE files are touched, restore (enable/start) AFTER them
# plus a daemon-reload. File records may delete or recreate unit files, so
# enabling/starting earlier would act on the wrong unit file.
#
# Only documented rc+stdout token pairs from the is-enabled/is-active
# queries count as a known state; everything else (bus down, permission,
# timeout, exec failure) is UNKNOWN and keeps the record. Per-entry
# isolation: a malformed record or a failed action keeps that service
# record and counts a failure (overall rc=1 below).
services = data.get("services", [])
remaining_services = []
deferred_services = []
quiesced_cdclk = None
service_failures = 0
matched_services = 0


def _int_env(name, default):
    try:
        value = int(os.environ.get(name, default))
    except ValueError:
        value = int(default)
    return value if value > 0 else int(default)


SYSTEMCTL_QUERY_TIMEOUT = _int_env("CROS_SYSTEMCTL_QUERY_TIMEOUT", 10)
SYSTEMCTL_ACTION_TIMEOUT = _int_env("CROS_SYSTEMCTL_ACTION_TIMEOUT", 30)
SYSTEMCTL_STARTSTOP_TIMEOUT = _int_env("CROS_SYSTEMCTL_STARTSTOP_TIMEOUT", 120)


def systemctl(*args):
    # Never raise: OSError/timeout become a returncode None sentinel so the
    # deferred phase can always reach the manifest write.
    verb = args[0] if args else ""
    cmd = " ".join(args)
    if verb in ("is-enabled", "is-active"):
        timeout = SYSTEMCTL_QUERY_TIMEOUT
    elif verb in ("start", "stop", "restart"):
        timeout = SYSTEMCTL_STARTSTOP_TIMEOUT
    else:
        timeout = SYSTEMCTL_ACTION_TIMEOUT
    try:
        # errors=replace: unit output with invalid UTF-8 must never raise a
        # UnicodeDecodeError out of the wrapper.
        return subprocess.run(["systemctl"] + list(args), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, errors="replace",
                              timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f"  [FAILED] systemctl {cmd} timed out after {timeout}s", file=sys.stderr)
        return subprocess.CompletedProcess(["systemctl"] + list(args), None, "", "timeout")
    except OSError as e:
        print(f"  [FAILED] systemctl {cmd} could not run: {e}", file=sys.stderr)
        return subprocess.CompletedProcess(["systemctl"] + list(args), None, "", str(e))


def report_systemctl_failure(action, name, result):
    detail_msg = (result.stderr or "").strip()
    what = f"{action} {name}".strip()
    print(f"  [FAILED] systemctl {what} failed (rc={result.returncode})" + (f": {detail_msg}" if detail_msg else ""), file=sys.stderr)


def _token(result):
    lines = (result.stdout or "").splitlines()
    return lines[0].strip() if lines else ""


def _valid_invocation_id(value):
    # Mirrors the installer valid_invocation_id: exactly 32 lowercase
    # hex chars and not all zero (an all-zero/empty id never identifies
    # a real invocation).
    return (isinstance(value, str) and len(value) == 32
            and all(c in "0123456789abcdef" for c in value)
            and value.strip("0") != "")



def restore_battery_policy(svc, retry_reload):
    deferred_unit = svc["name"]
    pre_invocation_id = ""
    pre_active_at_restore = False
    # Prior-policy enablement: the persisted exact
    # UnitFileState decides runtime vs persistent
    # enable for the known systemd vocabulary
    # {enabled, enabled-runtime, disabled, static,
    # linked, indirect, masked, not-found}. A falsy
    # unit_file_state is a legacy boolean-only record,
    # synthesised from was_enabled. Any OTHER string
    # token (alias, generated, transient,
    # masked-runtime, linked-runtime, bad, ...) maps
    # to the boolean policy instead: enable iff
    # was_enabled, verified with the legacy acceptance
    # classes below — an exotic token must never be
    # handed to systemctl as a policy, nor trusted as
    # an exact-match expectation the fake/real show
    # may never reproduce after a boolean restore.
    unit_file_state = svc.get("unit_file_state")
    legacy_unit_file_state = not unit_file_state
    known_unit_file_states = ("enabled", "enabled-runtime", "disabled", "static", "linked", "indirect", "masked", "not-found")
    exotic_unit_file_state = (not legacy_unit_file_state
                              and unit_file_state not in known_unit_file_states)
    if legacy_unit_file_state or exotic_unit_file_state:
        policy = "enabled" if svc["was_enabled"] else "disabled"
    else:
        policy = unit_file_state
    # A failed disable --now can leave persistent enablement after a
    # successful stop. The first attempt verifies and retains that failure.
    # On a retry the unit file may already have been consumed, so reconcile
    # enablement here without stopping a restored service a second time.
    check_enablement = retry_reload and policy in ("disabled", "enabled-runtime", "not-found")
    if svc["was_active"] or check_enablement:
        pre_result = systemctl("show", "--all", deferred_unit, "-p", "LoadState", "-p", "ActiveState", "-p", "UnitFileState", "-p", "InvocationID")
        if pre_result.returncode != 0:
            report_systemctl_failure("show", deferred_unit, pre_result)
            raise RuntimeError((pre_result.stderr or "").strip() or f"systemctl show exited {pre_result.returncode}")
        pre_state = {}
        for pre_line in (pre_result.stdout or "").splitlines():
            if "=" in pre_line:
                pre_key, pre_value = pre_line.split("=", 1)
                pre_state[pre_key] = pre_value
        if not all(key in pre_state for key in ("LoadState", "ActiveState", "UnitFileState")) or (
                svc["was_active"] and "InvocationID" not in pre_state):
            raise ValueError("incomplete systemctl show report before deferred restore")
        pre_invocation_id = pre_state.get("InvocationID", "").strip()
        pre_active_at_restore = pre_state["ActiveState"] in ("active", "activating", "deactivating")
        if pre_active_at_restore and not _valid_invocation_id(pre_invocation_id):
            raise ValueError("active unit has no valid InvocationID before deferred restore")
        if check_enablement and pre_state["UnitFileState"] == "enabled":
            result = systemctl("disable", deferred_unit)
            if result.returncode != 0:
                report_systemctl_failure("disable", deferred_unit, result)
                raise RuntimeError("could not clear persistent enablement during battery policy retry")
        elif check_enablement and policy in ("disabled", "not-found") and pre_state["UnitFileState"] == "enabled-runtime":
            result = systemctl("disable", "--runtime", deferred_unit)
            if result.returncode != 0:
                report_systemctl_failure("disable --runtime", deferred_unit, result)
                raise RuntimeError("could not clear runtime enablement during battery policy retry")
    failed_detail = None
    if policy == "enabled-runtime":
        result = systemctl("enable", "--runtime", deferred_unit)
        if result.returncode != 0:
            report_systemctl_failure("enable --runtime", deferred_unit, result)
            failed_detail = (result.stderr or "").strip() or f"systemctl enable --runtime exited {result.returncode}"
    elif policy == "enabled":
        result = systemctl("enable", deferred_unit)
        if result.returncode != 0:
            report_systemctl_failure("enable", deferred_unit, result)
            failed_detail = (result.stderr or "").strip() or f"systemctl enable exited {result.returncode}"
    if failed_detail is None and svc["was_active"]:
        # Already active at restore time: restart, not
        # start (start is a no-op on an active unit and
        # would leave the pre-restore invocation running
        # the restored files). Inactive: start as before.
        action = "restart" if pre_active_at_restore else "start"
        result = systemctl(action, deferred_unit)
        if result.returncode != 0:
            report_systemctl_failure(action, deferred_unit, result)
            failed_detail = (result.stderr or "").strip() or f"systemctl {action} exited {result.returncode}"
    if failed_detail is not None:
        raise RuntimeError(failed_detail)
    result = systemctl("show", "--all", deferred_unit, "-p", "LoadState", "-p", "ActiveState", "-p", "UnitFileState", "-p", "InvocationID")
    if result.returncode != 0:
        report_systemctl_failure("show", deferred_unit, result)
        raise RuntimeError((result.stderr or "").strip() or f"systemctl show exited {result.returncode}")
    state = {}
    for line in (result.stdout or "").splitlines():
        if "=" in line:
            state_key, state_value = line.split("=", 1)
            state[state_key] = state_value
    if not all(key in state for key in ("LoadState", "ActiveState", "UnitFileState")):
        raise ValueError("incomplete systemctl show report")
    # Legacy/exotic boolean-enabled restores cannot
    # distinguish persistent from runtime enablement:
    # accept the whole rc-0 enabled class (the
    # classify_is_enabled rc-0 tokens and the
    # never-enabled rc-0 static/indirect/linked
    # states a plain enable of such a unit leaves
    # behind). Exotic boolean-disabled restores
    # accept the disabled class (every rc-1
    # disabled-class token plus rc-0 static/indirect),
    # or a genuinely absent unit. Everything else
    # (incl. legacy disabled and every known token)
    # must match exactly, loaded.
    not_found_ok = ((legacy_unit_file_state or exotic_unit_file_state or unit_file_state == "not-found") and not svc["was_enabled"]
                    and not svc["was_active"]
                    and state["LoadState"] == "not-found"
                    and state["UnitFileState"] in ("", "not-found")
                    and state["ActiveState"] == "inactive")
    if not_found_ok:
        load_state_ok = True
        unit_file_state_ok = True
    elif (legacy_unit_file_state or exotic_unit_file_state) and svc["was_enabled"]:
        load_state_ok = state["LoadState"] == "loaded"
        unit_file_state_ok = state["UnitFileState"] in ("enabled", "enabled-runtime", "static", "linked", "indirect")
    elif (legacy_unit_file_state or exotic_unit_file_state) and not svc["was_enabled"]:
        load_state_ok = state["LoadState"] == "loaded"
        unit_file_state_ok = state["UnitFileState"] in ("disabled", "masked", "masked-runtime", "linked", "linked-runtime", "static", "indirect")
    else:
        load_state_ok = state["LoadState"] == "loaded"
        unit_file_state_ok = state["UnitFileState"] == policy
    if not load_state_ok \
            or not unit_file_state_ok \
            or state["ActiveState"] != ("active" if svc["was_active"] else "inactive"):
        raise ValueError("could not verify restored policy: systemd state does not match the recorded state")
    if svc["was_active"]:
        # The restored active unit must be a NEW
        # invocation running the restored files: a
        # valid post-restore InvocationID, different
        # from a non-empty pre-restore one (an inactive
        # unit pre-restore id is empty here, or the
        # retained last id on a real manager, which a
        # genuine start supersedes). Unchanged, missing,
        # or invalid ids retain the record below.
        post_invocation_id = state.get("InvocationID", "").strip()
        if not _valid_invocation_id(post_invocation_id):
            raise ValueError("restored active unit has no valid InvocationID")
        if pre_invocation_id and post_invocation_id == pre_invocation_id:
            raise ValueError("restored active unit did not start a new invocation")

def classify_is_enabled(result):
    key = (result.returncode, _token(result))
    if key == (0, "enabled"):
        return "enabled"
    if key == (1, "disabled"):
        return "disabled"
    if key == (4, "not-found"):
        return "absent"
    return "unknown"


def classify_is_active(result):
    key = (result.returncode, _token(result))
    if key == (0, "active"):
        return "active"
    if key == (3, "inactive"):
        return "inactive"
    if key == (4, "inactive"):
        return "absent"
    return "unknown"


def verified_absence(prefix, name):
    # A failed cat can mean a dead manager or a transient read error.
    # Verify on the same bus, requiring a coherent set of explicit states.
    def query(*args):
        result = subprocess.run(prefix + list(args), stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, errors="replace", timeout=5)
        return result.returncode, result.stdout.strip()
    if query("show-environment")[0] != 0:
        print(f"  [FAILED] systemctl cat {name} failed and systemd manager is unavailable; keeping service record for retry", file=sys.stderr)
        return False
    rc, load = query("show", "--property=LoadState", "--value", "--", name)
    if rc != 0 or load != "not-found":
        print(f"  [FAILED] {name}: unit LoadState is {load!r} (not verified absent); keeping service record for retry", file=sys.stderr)
        return False
    active = query("is-active", "--", name)
    enabled = query("is-enabled", "--", name)
    if (active not in ((3, "inactive"), (4, "inactive"))
            or enabled not in ((1, "disabled"), (1, "not-found"), (4, "not-found"), (1, ""))):
        print(f"  [FAILED] {name}: absence not confirmed by active and enabled queries ({active!r}, {enabled!r}); keeping service record for retry", file=sys.stderr)
        return False
    return True

# Older EC captures did not record battery dependencies. Include known
# runtime paths even when the recorded dependency list is partial.
def service_target_keys(svc):
    paths = svc.get("required_targets")
    targets = list(paths) if isinstance(paths, list) else []
    if ec_battery_service(svc):
        targets.extend(ec_battery_targets(*sys.argv[7:11]))
    return {_target_key_safe(t) for t in targets if isinstance(t, str) and t.startswith("/")} - {None}

# Battery units require teardown before their runtime files are changed,
# even for a legacy baseline with no explicit phase metadata.
def phased_service(svc):
    return ec_battery_service(svc) or isinstance(svc, dict) and any(k in svc for k in (
        "user", "enabled_state", "deploy_pending", "rollback_phase",
        "required_targets", "state_unknown"))

phased_services = []
restored_services = []
teardown_done_services = []
reload_candidates = []
retrying_battery_reload = False

for svc in services:
    try:
        if not isinstance(svc, dict):
            raise ValueError(f"malformed service record (not an object): {svc!r}")
        # Unattributable component: fail it BEFORE the filter (which would
        # otherwise skip it for a specific component, and let "all" act on
        # it): keep the record, count a failure, call no systemctl.
        if not isinstance(svc.get("component"), str) or not svc["component"]:
            raise ValueError(f"malformed service record (component is not a non-empty string): {svc!r}")
        if target_comp != "all" and svc.get("component") != target_comp:
            remaining_services.append(svc)
            continue
        # Duplicate (component, name): refuse BEFORE valid_service and any
        # systemctl call - teardown of one copy plus a deferred positive
        # action for another would be order-dependent. Keep every copy,
        # count a failure, never defer.
        svc_name = svc.get("name")
        svc_comp = svc["component"]
        if isinstance(svc_name, str) and svc_name and (svc_comp, svc_name, service_scope(svc)) in dup_services:
            print(f"  [FAILED] duplicate service record for {svc_name} (component: {svc_comp}); keeping all duplicate records and making no service changes.", file=sys.stderr)
            service_failures += 1
            remaining_services.append(svc)
            continue
        matched_services += 1
        # Real booleans only: null/0/1/"false" would silently pick the
        # wrong systemctl action, so refuse before calling systemctl at all.
        if phased_service(svc):
            phased_services.append(svc)
            remaining_services.append(svc)
            continue
        if not valid_service(svc):
            raise ValueError(f"malformed service record (name must be a non-empty string and was_enabled/was_active must be real booleans): {svc!r}")
        name = svc["name"]
        failed = False
        if not svc["was_enabled"]:
            result = systemctl("disable", name)
            if result.returncode != 0:
                if classify_is_enabled(systemctl("is-enabled", name)) in ("disabled", "absent"):
                    print(f"  [NOTE] {name} is already disabled; no teardown needed for that dimension.")
                else:
                    failed = True
                    report_systemctl_failure("disable", name, result)
        if not svc["was_active"]:
            result = systemctl("stop", name)
            if result.returncode != 0:
                if classify_is_active(systemctl("is-active", name)) in ("inactive", "absent"):
                    print(f"  [NOTE] {name} is already inactive; no teardown needed for that dimension.")
                else:
                    failed = True
                    report_systemctl_failure("stop", name, result)
        if failed:
            # Keep the unit and its executable together if the graphics
            # installer cannot quiesce the service. Retry the same service
            # baseline before consuming files on a later uninstall.
            if svc_comp == "graphics" and name == "chell-cdclk-fix.service":
                print("  [FAILED] CDCLK service teardown failed; retaining graphics files and records for retry.", file=sys.stderr)
                sys.exit(1)
            service_failures += 1
            remaining_services.append(svc)
            continue
        if svc["was_enabled"] or svc["was_active"]:
            deferred_services.append(svc)
            remaining_services.append(svc)
        elif svc_comp == "graphics" and name == "chell-cdclk-fix.service":
            # Keep proof of ownership until the unit and its baseline
            # can be retired together in one atomic manifest update.
            quiesced_cdclk = svc
            remaining_services.append(svc)
    except Exception as e:
        print(f"  [FAILED] restoring service state failed: {e}", file=sys.stderr)
        service_failures += 1
        remaining_services.append(svc)

service_users = set()
for svc in phased_services:
    try:
        problem = service_metadata_problem(svc)
        if problem:
            raise ValueError(f"malformed service record ({problem}): {svc!r}")
        if not valid_service(svc):
            raise ValueError(f"malformed service record (name must be a non-empty string and was_enabled/was_active must be real booleans): {svc!r}")
        name = svc["name"]
        svc_user = svc.get("user")
        if svc_user:
            service_users.add(svc_user)
        print(f"Restoring service state: {name}" + (f" (user: {svc_user})" if svc_user else ""))
        if svc.get("deploy_pending") is True:
            if any(isinstance(rec, dict) and not rec.get("deploy_pending")
                   and isinstance(rec.get("target"), str)
                   and os.path.basename(rec["target"].rstrip("/")) == name
                   and (rec.get("user") or "") == service_scope(svc)
                   and svc["component"] in components_owners(rec)
                   for rec in data.get("records", [])):
                print(f"  [FAILED] pending service {name} has a completed unit file record; reconcile the legacy installation before retrying.", file=sys.stderr)
                service_failures += 1
                continue
            # Pending deployment never reached enablement. Preserve its
            # baseline until the related file records have converged.
            print(f"  [PENDING NO-OP] {name}: leaving service state and wants links untouched until file reconciliation.")
            teardown_done_services.append(svc)
            continue
        if svc.get("state_unknown"):
            # Pre-install state was never captured (user bus was
            # unavailable at install time): skip state actions entirely.
            # The record is appended to restored_services immediately,
            # so it is dropped from the persisted manifest regardless
            # of the outcome for the file records (they are processed
            # and persisted independently below). Touching the service
            # here would mean guessing at state we never observed.
            print(f"  [SKIPPED UNKNOWN STATE] {name}: leaving service state untouched.")
            restored_services.append(svc)
            continue
        if svc_user:
            # Per-user unit (#47): address the owner bus explicitly:
            # sudo strips XDG_RUNTIME_DIR, so set it via env for the
            # target user manager.
            # Resolve the account once, in a bounded subprocess, before any
            # service mutation. Reuse this home for dependent file scope.
            if svc_user not in rollback_accounts:
                rollback_accounts[svc_user] = lookup_rollback_account(svc_user)
            account = rollback_accounts[svc_user]
            if account is None or account is missing_account:
                print(f"  [FAILED] cannot determine UID and home for user {svc_user!r} for {name}; retaining service record and wants links.", file=sys.stderr)
                service_failures += 1
                continue
            uid = account.pw_uid
            resolved_home = account.pw_dir
            prefix = ["sudo", "-u", svc_user, "env", "-u", "DBUS_SESSION_BUS_ADDRESS", f"XDG_RUNTIME_DIR=/run/user/{uid}", "systemctl", "--user"]
            # Probe owner-bus reachability directly (rc only; error
            # text varies by systemd version/locale and is logged,
            # never classified on). A user record whose owner bus is
            # unreachable at rollback time is not a vanished unit:
            # keep the record for a retry when the user is logged in
            # instead of dropping it as missing.
            probe_detail = ""
            try:
                probe_result = subprocess.run(prefix + ["show-environment"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=5)
                bus_unavailable = probe_result.returncode != 0
                probe_detail = (probe_result.stderr or "").strip()
            except subprocess.TimeoutExpired:
                bus_unavailable = True
                probe_detail = "show-environment timed out after 5s"
            except OSError as exc:
                bus_unavailable = True
                probe_detail = f"could not launch show-environment: {exc}"
        else:
            prefix = ["systemctl"]
            probe_detail = ""
            bus_unavailable = False
        desired_enabled_state = svc.get("enabled_state")
        if desired_enabled_state not in ("enabled", "disabled"):
            desired_enabled_state = "enabled" if svc.get("was_enabled") else "disabled"
        desired_enabled = desired_enabled_state == "enabled"
        failed = False
        if bus_unavailable:
            detail = probe_detail
            print(f"  [FAILED] systemctl --user show-environment failed for {name} (user bus unavailable)" + (f": {detail}" if detail else ""), file=sys.stderr)
            service_failures += 1
            continue
        if svc.get("rollback_phase") == "needs_reload":
            if ec_battery_service(svc):
                retrying_battery_reload = True
            # Prior pass already completed teardown; retry reload+phaseC.
            # B2: do not mark restored until file+phase C postconditions pass.
            teardown_done_services.append(svc)
            reload_candidates.append((svc, name, list(prefix), svc.get("was_active"), desired_enabled, bool(svc_user)))
            continue
        # The EC installer already gated disable --now before hardware
        # restoration. Persist the phase for retries without repeating it.
        if ec_battery_service(svc) and sys.argv[11] == name and target_comp == "ec":
            svc["rollback_phase"] = "needs_reload"
            teardown_done_services.append(svc)
            reload_candidates.append((svc, name, list(prefix), svc["was_active"], desired_enabled, False))
            continue
        cat_timed_out = False
        cat_detail = ""
        try:
            cat_result = subprocess.run(prefix + ["cat", name], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=5)
            unit_exists = cat_result.returncode == 0
            cat_detail = (cat_result.stderr or "").strip()
        except subprocess.TimeoutExpired:
            cat_timed_out = True
            unit_exists = False
            cat_detail = "cat timed out after 5s"
        if not unit_exists:
            if cat_timed_out or not verified_absence(prefix, name):
                label = "systemctl --user" if svc_user else "systemctl"
                print(f"  [FAILED] {label} cat {name} failed; keeping service record for retry: {cat_detail}", file=sys.stderr)
                service_failures += 1
                continue
            has_matching_unit_file_record = any(
                isinstance(r, dict)
                and svc["component"] in components_owners(r)
                and (r.get("user") or None) == svc_user
                and isinstance(r.get("target"), str)
                and os.path.basename(r["target"].rstrip("/")) == name
                for r in data.get("records", [])
            )
            if has_matching_unit_file_record:
                print(f"  [VERIFIED ABSENT] {name}: unit file absent and service inactive/disabled; scheduling phase C to reconcile original baseline.")
                teardown_done_services.append(svc)
                svc["rollback_phase"] = "needs_reload"
                reload_candidates.append((svc, name, list(prefix), svc.get("was_active"), desired_enabled, bool(svc_user)))
                continue
            positive_baseline = desired_enabled or bool(svc.get("was_active"))
            if positive_baseline:
                print(f"  [FAILED] {name}: unit file absent and service inactive/disabled, but original baseline requires restore and no matching unit file record exists; keeping service record for manual reconciliation.", file=sys.stderr)
                service_failures += 1
                continue
            print(f"  [VERIFIED ABSENT] {name}: unit file absent, service inactive/disabled, no matching unit file record, and no positive baseline to restore; dropping service record.")
            restored_services.append(svc)
            continue
        # Teardown deployed definition before file restore: stop first,
        # then disable links. Phase C re-applies desired enablement/start
        # against the restored definition after daemon-reload.
        teardown_actions = [["stop", name], ["disable", name]]
        for action in teardown_actions:
            try:
                result = subprocess.run(prefix + action, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=10)
            except subprocess.TimeoutExpired:
                failed = True
                print(f"  [FAILED] systemctl {action[0]} {name} timed out after 10s", file=sys.stderr)
                continue
            if result.returncode != 0:
                failed = True
                detail = (result.stderr or "").strip()
                print(f"  [FAILED] systemctl {action[0]} {name} failed (rc={result.returncode})" + (f": {detail}" if detail else ""), file=sys.stderr)
        if failed:
            service_failures += 1
            continue
        if svc_user and not desired_enabled and not svc.get("state_unknown"):
            # Desired restored state is "not enabled". A leftover wants
            # link pointing at this exact home unit target can still
            # resurrect it on next boot. Clean only target-verified
            # links. desired_enabled=True will be re-enabled in phase C.
            if cleanup_wants_links(user_home_candidates(svc_user, resolved_home), name):
                print(f"  [FAILED] wants-symlink cleanup for {name} (user {svc_user}) failed or was refused; keeping service record for retry", file=sys.stderr)
                service_failures += 1
                continue
        # B2: teardown done, but do not drop the service record until
        # matching file records are resolved and phase C succeeds.
        teardown_done_services.append(svc)
        svc["rollback_phase"] = "needs_reload"
        reload_candidates.append((svc, name, list(prefix), svc.get("was_active"), desired_enabled, bool(svc_user)))
    except Exception as e:
        print(f"  [FAILED] restoring service state failed: {e}", file=sys.stderr)
        service_failures += 1
# R3 (P2#3): keep dependent unit file records when the matching
# service record is still pending so a plain retry can converge state.
# B2: services whose teardown completed (needs_reload) are not in
# restored_services until phase C succeeds, but their file phase must
# still run; only still-pending (no teardown / failed) services block.
# B4: also keep required_targets (e.g. helper scripts) referenced by
# pending service records so a dependent unit file cannot be removed
# while the service definition is still pending.
kept_service_units = set()
kept_dependency_targets = set()
teardown_done_set = {id(s) for s in teardown_done_services}
for svc in remaining_services:
    if not phased_service(svc):
        continue
    if not isinstance(svc, dict):
        continue
    if target_comp != "all" and svc.get("component") != target_comp:
        continue
    if svc in restored_services or id(svc) in teardown_done_set:
        continue
    _svc_name = svc.get("name")
    _svc_comp = svc.get("component")
    _svc_user = svc.get("user")
    if isinstance(_svc_comp, str) and _svc_comp:
        if not isinstance(_svc_user, str) or not _svc_user:
            _svc_user = None
        if isinstance(_svc_name, str) and _svc_name:
            kept_service_units.add((_svc_comp, _svc_user, _svc_name))
        kept_dependency_targets.update((_svc_comp, key) for key in service_target_keys(svc))

records = data.get("records", [])
remaining_records = []
failures = 0
matched = 0
# A record for the requested component that failed validation/restore: it
# was attributable and attempted, so it also suppresses "nothing to
# rollback" (unlike an out-of-scope skip, which stays silent by design).
attributable_failures = 0
# Matching-component records skipped as protected/out-of-scope below.
# Other-component records never reach that branch (continued earlier), so
# they cannot inflate this counter. A scope skip alone is NOT a failure
# (with no deferred services the run still succeeds, records kept, and the
# nothing-to-rollback warning still fires), but it DOES gate deferred
# enable/start: the matching unit-file record was not restored, so acting
# on it would be acting on the installed file.
scope_skips = 0
PROTECTED_DIRS = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root"}

for rec_index, rec in enumerate(records):
    if not isinstance(rec, dict):
        print(f"  [FAILED] malformed record (not an object): {rec!r}", file=sys.stderr)
        remaining_records.append(rec)
        failures += 1
        continue
    comp = rec.get("component")
    target = rec.get("target")
    # A component that is not a non-empty string cannot be attributed to
    # any component: surface it instead of silently skipping it.
    if not isinstance(comp, str) or not comp:
        print(f"  [FAILED] malformed record (component is not a non-empty string): {rec!r}", file=sys.stderr)
        remaining_records.append(rec)
        failures += 1
        continue
    # Strict owner parsing from "components": a valid non-empty list must
    # start with the legacy component field; absent/empty falls back to
    # the legacy "component". A malformed or contradictory list cannot be
    # trusted for ownership: an attributed record (legacy component or
    # "all") is an isolated failure kept for retry, while an unattributed
    # one is left untouched without failing the run.
    owners, attributed, owner_problem = rollback_owners(rec, target_comp)
    if owner_problem is not None:
        if attributed:
            print(f"  [FAILED] malformed record ({owner_problem}): {rec!r}", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
            attributable_failures += 1
        else:
            remaining_records.append(rec)
        continue
    if not attributed:
        remaining_records.append(rec)
        continue

    # Per-record isolation: type/scope validation and the restore itself
    # all run inside this try, so one malformed or failing record cannot
    # abort rollback of its siblings. Successes are persisted (dropped
    # from the manifest below); failures keep their record and fail the
    # run overall.
    try:
        if not isinstance(target, str) or not target:
            raise ValueError(f"malformed record (target is not a non-empty string): {rec!r}")
        if not isinstance(rec.get("deploy_pending", False), bool):
            raise ValueError(f"malformed record (deploy_pending is not a boolean): {rec!r}")
        if not valid_user(rec.get("user", "")):
            raise ValueError(f"malformed record (user is not a valid username): {rec!r}")
        rec_user = rec.get("user") or None
        if not isinstance(rec.get("removed", True), bool):
            raise ValueError(f"malformed record (removed is not a boolean): {rec!r}")
        # Real booleans only: 0/1/"false"/null/missing are corrupt, never
        # coerced, or a typo could make rollback delete an original file.
        if not isinstance(rec.get("was_existing"), bool):
            raise ValueError(f"malformed record (was_existing is not a real boolean): {rec!r}")
        if "backup_path" in rec and not isinstance(rec["backup_path"], str):
            raise ValueError(f"malformed record (backup_path is not a string): {rec!r}")
        # Unusable paths (embedded NUL / unencodable) are malformed per
        # record (the valid_record rule): refuse here, inside the try, so
        # canonicalization and filesystem ops below never see them and a
        # valid sibling still rolls back.
        if _path_unusable(target) or (isinstance(rec.get("backup_path"), str) and _path_unusable(rec["backup_path"])):
            raise ValueError(f"malformed record (path contains NUL or unencodable characters): {rec!r}")
        # A present "_canonical_key" baseline (written by an earlier
        # run protective write) must be a usable non-empty string:
        # an invalid-typed/empty/NUL/surrogate baseline is malformed
        # per record (kept unmarked via the except path, siblings
        # unaffected), mirroring valid_record. Absent is legacy-fine;
        # equality with the live key is the drift check below, never
        # required here.
        if "_canonical_key" in rec:
            _stored_baseline = rec["_canonical_key"]
            if not isinstance(_stored_baseline, str) or not _stored_baseline or _path_unusable(_stored_baseline):
                raise ValueError(f"malformed record (_canonical_key is not a non-empty usable string): {rec!r}")
        # Contradictory state: a created file cannot have an original
        # backup. Never let it reach the unlink/rmtree branch, which would
        # delete the target and ignore the backup.
        if rec["was_existing"] is False and rec.get("backup_path"):
            raise ValueError(f"contradictory record (was_existing is false but backup_path is set): {rec!r}")
        # Quarantined in an earlier run (duplicate/drift refusal persisted
        # the marker): refuse unchanged BEFORE the duplicate/drift checks
        # below, so the record can never execute on a rerun. The marker is
        # already present - append rec unchanged (never rewrite or
        # duplicate it) and count an attributable failure. The global dup
        # snapshot above still counted the key of this record; harmless, since
        # this check fires first for this record. Malformed/NUL records
        # never reach here (validation above already raised), so they get
        # no marker; scope-skip records below likewise get none.
        if "_rollback_quarantine" in rec:
            print(f"  [FAILED] quarantined record for target {target}; keeping record. record quarantined for manual review; remove _rollback_quarantine and _canonical_key only after repairing the manifest.", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
            attributable_failures += 1
            continue
        # Duplicate target (global key, any component): refuse BEFORE the
        # scope check / any mutation. Executing both copies sequentially
        # would restore-then-delete (or the reverse) and report success;
        # keep every copy, count an attributable failure, and continue
        # with valid siblings. The key is the effective baseline (the
        # persisted "_canonical_key" when usable, else the frozen
        # snapshot), never a live recomputation: an earlier record in
        # this same run
        # may have restored/removed a symlinked parent, changing how
        # this target now resolves. A record frozen as a duplicate stays
        # refused for the whole run; a non-duplicate whose current key
        # drifted from its initial key is refused as drifted instead of
        # silently operating on the new referent (which may be an
        # unrelated original file). Both refusals persist a
        # "_rollback_quarantine" marker on the kept copy so the refusal
        # survives reruns until manual repair removes it (and the
        # persisted "_canonical_key" baseline).
        initial_key = effective_target_keys[rec_index] if rec_index < len(effective_target_keys) else None
        if initial_key is None:
            raise ValueError(f"malformed record (target cannot be canonicalized): {rec!r}")
        if initial_key in dup_targets:
            print(f"  [FAILED] duplicate record for target {target}; keeping all duplicate records and leaving the target untouched. record quarantined for manual review; remove _rollback_quarantine and _canonical_key only after repairing the manifest.", file=sys.stderr)
            rec_copy = dict(rec)
            rec_copy["_rollback_quarantine"] = {"reason": "duplicate", "key": initial_key}
            remaining_records.append(rec_copy)
            failures += 1
            attributable_failures += 1
            continue
        frozen_key = initial_target_keys[rec_index] if rec_index < len(initial_target_keys) else None
        current_key = _target_key_safe(target)
        # Dual drift comparison: current must match BOTH the effective
        # key (persisted baseline when usable, else the frozen
        # snapshot) AND the frozen snapshot of this run. The frozen arm
        # guards an in-run flip even when a stored baseline happens to
        # equal the post-flip live key (which the effective arm alone
        # would pass and then act on the new referent); the quarantine
        # key below remains the effective key.
        # The service can already be gone on a file-only retry. Bound
        # every lookup and never re-enter NSS to resolve ownership.
        record_home = rollback_file_home(rec_user, target, service_users) if rec_user else None
        account_failed = bool(rec_user) and record_home is None
        if current_key != initial_key or (frozen_key is not None and current_key != frozen_key):
            snapshot_detail = f"; in-run snapshot was {frozen_key}" if frozen_key is not None and frozen_key != initial_key else ""
            print(f"  [FAILED] target {target} changed during rollback (was {initial_key}, now {current_key}{snapshot_detail}); keeping record and leaving the target untouched. record quarantined for manual review; remove _rollback_quarantine and _canonical_key only after repairing the manifest.", file=sys.stderr)
            if rec_user and not account_failed and not user_in_scope(target, rec_user, record_home):
                print(f"Warning: user-scoped record for {target!r} is out of scope; fix scope and re-run uninstall after repairing the quarantined record.", file=sys.stderr)
            rec_copy = dict(rec)
            rec_copy["_rollback_quarantine"] = {"reason": "drift", "key": initial_key}
            remaining_records.append(rec_copy)
            failures += 1
            attributable_failures += 1
            continue
        # Drift check passed (current == initial == frozen): capture
        # the frozen canonical parent identity NOW, from the initial
        # key, and thread it into restore/_remove_user_leaf. The
        # identity is never recomputed from the live tree inside
        # restore, so a same-scope alias flip after this check but
        # before the parent fd is pinned is detected and refuses
        # (record retained) instead of restoring into the wrong tree.
        expected_parent = _capture_expected_parent(initial_key)
        # Normalize trailing slashes before every filesystem operation
        # below: a slashed symlink-to-dir otherwise reads as a real dir
        # (isdir true, islink false), so the delete branch would rmtree
        # through the link into its referent, and the dirname()/rename
        # in restore_backup would fail EINVAL on the slashed spelling.
        target = target.rstrip("/") or "/"
        # A target whose final component is "." or ".." denotes its parent
        # directory, not an entry in it: operating on it would empty the
        # referent/parent (rmtree/restore swap) while naming a child.
        # Refuse before scope/ops; the except path keeps the record.
        if os.path.basename(target) in (".", ".."):
            raise ValueError(f"malformed record (target final component is {os.path.basename(target)!r}): {rec!r}")
        was_existing = rec["was_existing"]
        owners, remaining_owners, materialized_counterpart, materialized_evidence = release_owners(
            rec, target, owners)
        real = _target_key(target)
        # Per-record scope: a user record is judged against its OWN
        # canonical user home; system records keep the allowed-prefix
        # logic. expected_prefixes threads that exact scope into
        # restore_backup for the TOCTOU parent recheck (and into the
        # remove/rmtree paths below).
        if rec_user:
            if account_failed:
                print(f"  [FAILED] cannot verify home for {rec_user!r}; retaining {target} for retry.", file=sys.stderr)
                remaining_records.append(rec)
                failures += 1
                attributable_failures += 1
                continue
            _lits, _hatches = user_scope_prefixes(rec_user, record_home)
            expected_prefixes = tuple(_lits) + tuple(_hatches)
            scoped = _matches_user_prefixes(real, _lits, _hatches)
        else:
            expected_prefixes = allowed_prefix_pairs
            # System targets retain the strict resolved-path guard. An
            # in-scope link can still point to a protected or external
            # location. User overrides operate on the link itself.
            resolved = os.path.realpath(target)
            scoped = in_scope(real) and resolved not in PROTECTED_DIRS and in_scope(resolved)
        if real in PROTECTED_DIRS or not scoped:
            # Out-of-scope records are deliberately kept but do not count as
            # matched: a component with only such records still warns. This
            # record IS for the selected component (other components were
            # continued above), so track the skip separately to gate any
            # deferred service actions for this component.
            scope_skips += 1
            print(f"  [SKIPPED OUT-OF-SCOPE TARGET] {target}", file=sys.stderr)
            if rec_user:
                print(f"Warning: user-scoped record for target {target!r} (user {rec_user!r}) attributable to {target_comp} is out of scope; skipping rollback for it, record kept. The original file cannot be restored while the target is outside the user home; home/NSS may have moved; fix scope and re-run uninstall.", file=sys.stderr)
                failures += 1
                attributable_failures += 1
            remaining_records.append(rec)
            continue
        matched += 1
        # Name the requesting component, not the legacy first owner in
        # "component": for a shared record rolled back by a non-first
        # owner the latter misattributes the rollback. For "all" there
        # is no single requester, so keep the per-record component.
        display_comp = comp if target_comp == "all" else target_comp
        print(f"Processing rollback for: {target} (component: {display_comp})")
        _base = os.path.basename(target.rstrip("/")) if isinstance(target, str) and target else ""
        _rec_user_key = rec_user if isinstance(rec_user, str) and rec_user else None
        if _base and any((owner, _rec_user_key, _base) in kept_service_units for owner in owners):
            print(f"  [FAILED] {target}: matching service record for {_base} (component {display_comp}) is still pending rollback; keeping file and record for retry.", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
            continue
        if any((owner, real) in kept_dependency_targets for owner in owners):
            print(f"  [FAILED] {target}: required by a pending service record (component {display_comp}); keeping file and record for retry.", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
            continue
        if remaining_owners:
            # Shared file with other owners remaining: release only this
            # component. The file (and its first-install baseline backup)
            # must stay in place for the remaining owners, so no
            # filesystem action happens here. Persist the record with
            # the remaining owners ("component" tracks the first
            # remaining owner for legacy readers).
            if materialized_counterpart is not None:
                print(f"  [MATERIALIZED CO-OWNER] {target}: legacy record listed only {target_comp}; counterpart {materialized_counterpart} has other manifest evidence ({materialized_evidence}); treating {materialized_counterpart} as co-owner and releasing {target_comp} without touching the file. Re-run the {materialized_counterpart} installer to confirm ownership; a full uninstall needs no reconciliation.")
            released = dict(rec)
            if rec_user and preserve_audio_override(rec):
                released["preserve_audio_override"] = True
            released["components"] = remaining_owners
            released["component"] = remaining_owners[0]
            # Logging an unencodable owner must neither interrupt a valid
            # release nor make the exception handler retain a second copy.
            remaining_str = ", ".join(repr(o) if _path_unusable(o) else o for o in remaining_owners)
            print(f"  [KEPT SHARED FILE] {target}: still owned by {remaining_str} after releasing {target_comp}; leaving file in place.")
            remaining_records.append(released)
            continue
        if rec.get("deploy_pending") is True:
            # Prepared-but-not-completed deployment: outcome is ambiguous
            # (artifact may be written, marker clear may have failed, or a
            # foreign replacement may exist). Do not delete/restore/disown
            # blindly; keep the record for manual reconciliation unless the
            # new-file artifact is already gone.
            try:
                os.lstat(target)
                present = True
            except FileNotFoundError:
                present = False
            if not was_existing and not present:
                print(f"  [NOTE] {target} was created by install and is already gone; dropping deploy-pending record.")
                continue
            state = "exists" if present else "missing"
            print(
                f"  [FAILED] {target}: deploy-pending file record has unverified deployment outcome "
                f"(was_existing={str(bool(was_existing)).lower()}, target_{state}); leaving file untouched and keeping record for manual reconciliation. Verify the file and backup, then rerun the original install with the same options before uninstalling. See docs/UNINSTALL.md.",
                file=sys.stderr,
            )
            remaining_records.append(rec)
            failures += 1
            continue
        # A confirmed audio removal only accounts for the old file.
        # A user may recreate it before a reinstall even reaches its
        # first journal write. Leave both versions available in that case.
        if rec_user and preserve_audio_override(rec):
            try:
                os.lstat(target)
            except FileNotFoundError:
                pass
            else:
                original_backup = find_backup(rec, target)
                if not original_backup:
                    raise RuntimeError("recreated override has no original backup; keeping record")
                print(f"  [RECREATED OVERRIDE] Preserving {target}. Original backup retained at {original_backup}.")
                continue
        if rec.get("removed") is False:
            try:
                os.lstat(target)
            except FileNotFoundError:
                print(f"  [UNCERTAIN REMOVAL] {target}: install never confirmed removal (removed=false); target absent, reconciling against recorded backup before dropping the record.")
            else:
                print(f"  [NOTE] {target}: install never removed this target; preserving current file and dropping record.")
                continue
        if rec_user and not was_existing:
            _remove_user_leaf(target, expected_prefixes, expected_parent)
            continue
        if not os.path.lexists(target):
            if not was_existing:
                print(f"  [NOTE] {target} was created by install and is already gone; dropping record.")
                continue
            # Missing originally-existing target: restore it from the
            # recorded backup instead of silently dropping the record.
            # This intentionally resurrects files deleted after install
            # (package upgrade / admin removal) and the legacy power
            # migration files the installer itself deletes (D3): rollback
            # must return the system to its pre-install state.
            original_backup = find_backup(rec, target)
            if not original_backup:
                print(f"  [FAILED] {target} existed before install but is now missing and no backup was found; keeping record.", file=sys.stderr)
                remaining_records.append(rec)
                failures += 1
                continue
            print(f"  [RESTORING MISSING FILE] {original_backup} -> {target}")
            restore_backup(original_backup, target, rec_user if isinstance(rec_user, str) else None, expected_prefixes, _validated_ancestors(rec, target), expected_parent)
            continue
        if not was_existing:
            _verify_parent_still_in_scope(target, expected_prefixes)
            if os.path.isdir(target) and not os.path.islink(target):
                shutil.rmtree(target)
                if os.path.lexists(target):
                    raise RuntimeError(f"directory {target} still exists after removal")
                print(f"  [REMOVED DIR] {target}")
            else:
                os.remove(target)
                if os.path.lexists(target):
                    raise RuntimeError(f"file {target} still exists after removal")
                print(f"  [REMOVED FILE] {target}")
            continue
        original_backup = find_backup(rec, target)
        if original_backup:
            print(f"  [RESTORING PREVIOUS BACKUP] {original_backup} -> {target}")
            restore_backup(original_backup, target, rec_user if isinstance(rec_user, str) else None, expected_prefixes, _validated_ancestors(rec, target), expected_parent)
        else:
            print(f"  [FAILED] {target} existed prior to install but no backup was found; leaving intact and keeping record.", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
    except Exception as e:
        print(f"  [FAILED] rollback of {target} failed: {e}", file=sys.stderr)
        remaining_records.append(rec)
        failures += 1
        attributable_failures += 1

if matched == 0 and matched_services == 0 and attributable_failures == 0 and failures == 0 and service_failures == 0:
    print(f"Warning: no manifest records matched component {target_comp}; nothing to rollback.", file=sys.stderr)

# Deferred service restore: the file records have been restored by now, so
# enabling/starting acts on the restored unit files. Gate positive actions on
# the file-restore result of this run (failures OR matching-component
# out-of-scope skips, whose unit files were not restored) and on
# daemon-reload: acting on a known-bad or stale unit file is worse than
# leaving the record for a retry. Every failure path keeps the deferred
# records and counts them (so a scope-skip gate fails the run rc=1 only
# when deferred services exist; scope-skipped-only runs stay rc=0).
if deferred_services:
    restored_ids = set()
    kept_deferred = []
    try:
        if failures > 0:
            print("  [FAILED] file restore failed; not applying deferred service actions.", file=sys.stderr)
            kept_deferred = list(deferred_services)
        elif scope_skips > 0:
            print(f"  [FAILED] {scope_skips} matching-component record(s) skipped out-of-scope; their files were not restored, so not applying deferred service actions.", file=sys.stderr)
            kept_deferred = list(deferred_services)
        else:
            reload_result = systemctl("daemon-reload")
            if reload_result.returncode != 0:
                report_systemctl_failure("daemon-reload", "", reload_result)
                kept_deferred = list(deferred_services)
            else:
                for svc in deferred_services:
                    try:
                        name = svc["name"]
                        failed = False
                        if svc["was_enabled"]:
                            result = systemctl("enable", name)
                            if result.returncode != 0:
                                failed = True
                                report_systemctl_failure("enable", name, result)
                        if svc["was_active"]:
                            # start, not restart: an already-active unit is a
                            # no-op; restart semantics are #64/#70 territory.
                            result = systemctl("start", name)
                            if result.returncode != 0:
                                failed = True
                                report_systemctl_failure("start", name, result)
                        if failed:
                            kept_deferred.append(svc)
                        else:
                            restored_ids.add(id(svc))
                    except Exception as e:
                        print(f"  [FAILED] deferred restore of {svc!r} failed: {e}", file=sys.stderr)
                        kept_deferred.append(svc)
    except Exception as e:
        # Backstop: the manifest write below must always be reached.
        print(f"  [FAILED] deferred service restore failed: {e}", file=sys.stderr)
        kept_deferred = [s for s in deferred_services if id(s) not in restored_ids]
    service_failures += len(kept_deferred)
    remaining_services = [s for s in remaining_services if id(s) not in restored_ids]

# Daemon-reload + phase C (restore enablement/start against the restored
# definition) after the file phase, before manifest persistence.
# Phase A disabled/stopped the deployed definition; here we reload unit
# definitions, then re-apply the original enablement state and start the
# service if it was active before install. Both system and user services
# are handled (with owner bus probe for user services). A probe/reload/
# action failure counts a service failure and keeps the record for retry.
# B2: only drop a service record after its matching unit file record(s)
# were resolved and phase C succeeded.
# EC uninstall promises a complete release, even for out-of-scope
# records that generic rollback otherwise preserves without an error.
if target_comp == "ec" and sys.argv[11]:
    unresolved = sum("ec" in components_owners(r) for r in remaining_records)
    if unresolved:
        print(f"Unresolved ec file records remain ({unresolved}); repair them and retry uninstall.", file=sys.stderr)
        if not failures:
            failures += 1

unresolved_unit_files = set()
for _rr in remaining_records:
    if not isinstance(_rr, dict):
        continue
    _rt = _rr.get("target")
    if not isinstance(_rt, str) or not _rt:
        continue
    _ru = _rr.get("user")
    if not isinstance(_ru, str) or not _ru:
        _ru = None
    _base = os.path.basename(_rt.rstrip("/"))
    if _base:
        unresolved_unit_files.update((owner, _ru, _base) for owner in components_owners(_rr))
for reload_svc, reload_name, reload_prefix, reload_was_active, desired_enabled, is_user_svc in reload_candidates:
    try:
        svc_comp = reload_svc.get("component")
        svc_user = reload_svc.get("user")
        if not isinstance(svc_user, str) or not svc_user:
            svc_user = None
        if isinstance(svc_comp, str) and (svc_comp, svc_user, reload_name) in unresolved_unit_files:
            print(f"  [FAILED] {reload_name}: matching unit file record is still pending; skipping phase C and keeping service record for retry", file=sys.stderr)
            service_failures += 1
            continue
        # B2/B4: also block phase C when a required runtime dependency file
        # record is still unresolved and phase C would need to (re)start/use
        # the service. Converged missing-unit / disable-only cases do not
        # need the helper at runtime.
        dep_blocked = False
        _req_targets = service_target_keys(reload_svc)
        if (desired_enabled or reload_was_active) and _req_targets:
            for _rr in remaining_records:
                if not isinstance(_rr, dict):
                    continue
                _rt = _rr.get("target")
                if (svc_comp in components_owners(_rr) and isinstance(_rt, str)
                        and _target_key_safe(_rt) in _req_targets):
                    print(f"  [FAILED] {reload_name}: required dependency file record is still pending ({_rt}); skipping phase C and keeping service record for retry", file=sys.stderr)
                    service_failures += 1
                    dep_blocked = True
                    break
        if dep_blocked:
            continue
        if ec_battery_service(reload_svc) and any("ec" in components_owners(r) for r in remaining_records):
            print(f"Service state for {reload_name} not restored: unresolved ec file records remain; keeping battery policy for retry.", file=sys.stderr)
            service_failures += 1
            continue
        reload_detail = ""
        reload_failed = False
        if is_user_svc:
            try:
                probe_result = subprocess.run(reload_prefix + ["show-environment"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=5)
                if probe_result.returncode != 0:
                    reload_failed = True
                    reload_detail = (probe_result.stderr or "").strip()
            except subprocess.TimeoutExpired:
                reload_failed = True
                reload_detail = "show-environment timed out after 5s"
            except OSError as exc:
                reload_failed = True
                reload_detail = f"could not launch show-environment: {exc}"
            if reload_failed:
                print(f"  [FAILED] systemctl --user show-environment failed for {reload_name} in reload phase (user bus unavailable)" + (f": {reload_detail}" if reload_detail else ""), file=sys.stderr)
                service_failures += 1
                if reload_svc in restored_services:
                    restored_services.remove(reload_svc)
                continue
        try:
            reload_result = subprocess.run(reload_prefix + ["daemon-reload"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=10)
            reload_failed = reload_result.returncode != 0
            reload_detail = (reload_result.stderr or "").strip()
        except subprocess.TimeoutExpired:
            reload_failed = True
            reload_detail = "daemon-reload timed out after 10s"
        if reload_failed:
            prefix_label = "systemctl --user" if is_user_svc else "systemctl"
            print(f"  [FAILED] {prefix_label} daemon-reload for {reload_name} failed" + (f": {reload_detail}" if reload_detail else ""), file=sys.stderr)
            service_failures += 1
            if reload_svc in restored_services:
                restored_services.remove(reload_svc)
            continue

        if ec_battery_service(reload_svc) and (sys.argv[11] == reload_name or reload_svc.get("unit_file_state")):
            try:
                restore_battery_policy(reload_svc, retrying_battery_reload)
            except Exception as exc:
                print(f"Could not restore {reload_name}: {exc}. Record retained; retry uninstall.", file=sys.stderr)
                service_failures += 1
            else:
                restored_services.append(reload_svc)
            continue
        unit_missing_after = False
        try:
            cat_check = subprocess.run(reload_prefix + ["cat", reload_name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True, timeout=5)
            unit_missing_after = cat_check.returncode != 0
        except subprocess.TimeoutExpired:
            print(f"  [FAILED] cat {reload_name} timed out after reload; keeping service record for retry", file=sys.stderr)
            service_failures += 1
            continue
        if unit_missing_after:
            if not verified_absence(reload_prefix, reload_name):
                service_failures += 1
                continue
            if (not desired_enabled) and (not reload_was_active):
                # Teardown+reload already converged and no enable/start
                # is desired; a removed installer-created unit cannot be
                # disabled again by name, but there is nothing to restore.
                if reload_svc not in restored_services:
                    restored_services.append(reload_svc)
                continue
            # Desired enabled/active but unit is missing: cannot restore.
            if is_user_svc:
                print(f"  [FAILED] {reload_name}: unit is absent after reload but enabled/active state must be restored; keeping service record for retry", file=sys.stderr)
            else:
                print(f"  [FAILED] {reload_name}: unit is absent after reload but enabled/active state must be restored; keeping service record for retry", file=sys.stderr)
            service_failures += 1
            if reload_svc in restored_services:
                restored_services.remove(reload_svc)
            continue
        phasec_actions = [["enable" if desired_enabled else "disable", reload_name]]
        if reload_was_active:
            phasec_actions.append(["start", reload_name])
        phasec_failed = False
        for action in phasec_actions:
            action_detail = ""
            action_failed = False
            try:
                action_result = subprocess.run(reload_prefix + action, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=10)
                action_failed = action_result.returncode != 0
                action_detail = (action_result.stderr or "").strip()
            except subprocess.TimeoutExpired:
                action_failed = True
                action_detail = f"{action[0]} timed out after 10s"
            if action_failed:
                prefix_label = "systemctl --user" if is_user_svc else "systemctl"
                print(f"  [FAILED] {prefix_label} {action[0]} {reload_name} failed" + (f": {action_detail}" if action_detail else ""), file=sys.stderr)
                phasec_failed = True
                break
        if phasec_failed:
            service_failures += 1
            if reload_svc in restored_services:
                restored_services.remove(reload_svc)
        else:
            if reload_svc not in restored_services:
                restored_services.append(reload_svc)
    except Exception as e:
        print(f"  [FAILED] reload/restore phase failed for {reload_name}: {e}", file=sys.stderr)
        service_failures += 1
        if reload_svc in restored_services:
            restored_services.remove(reload_svc)

for svc in teardown_done_services:
    if not svc.get("deploy_pending"):
        continue
    if any(isinstance(rec, dict) and svc["component"] in components_owners(rec)
           and isinstance(rec.get("target"), str)
           and ((os.path.basename(rec["target"].rstrip("/")) == svc["name"]
                 and (rec.get("user") or "") == service_scope(svc))
                or _target_key_safe(rec["target"]) in service_target_keys(svc))
           for rec in remaining_records):
        pending_name = svc["name"]
        print(f"  [FAILED] pending deployment of {pending_name} still has unresolved files; keeping service baseline.", file=sys.stderr)
        service_failures += 1
    else:
        restored_services.append(svc)
restored_scoped_ids = {id(s) for s in restored_services}
remaining_services = [s for s in remaining_services if id(s) not in restored_scoped_ids]
if quiesced_cdclk is not None:
    unit_pending = any(
        isinstance(r, dict) and "graphics" in components_owners(r)
        and isinstance(r.get("target"), str)
        and os.path.basename(r["target"].rstrip("/")) == quiesced_cdclk["name"]
        for r in remaining_records)
    if not unit_pending:
        remaining_services = [s for s in remaining_services if s is not quiesced_cdclk]
data["services"] = remaining_services

# Persist successes even when some records failed: remaining_records holds
# only other-component, out-of-scope, and failed records. Skip the write
# entirely when nothing changed (a zero-match rollback must not rewrite
# the manifest). A unique mkstemp temp in the manifest directory preserves
# the original mode/ownership, is cleaned up on any failure, and reports
# write errors instead of dying with a traceback.
data["records"] = remaining_records
changed = remaining_records != original_records or remaining_services != original_services
if changed:
    tmp_manifest = None
    fd = None
    try:
        st = os.stat(manifest_path)
        fd, tmp_manifest = tempfile.mkstemp(
            dir=os.path.dirname(manifest_path) or ".",
            prefix=".install-manifest-")
        try:
            os.fchown(fd, st.st_uid, st.st_gid)
        except OSError:
            pass
        os.fchmod(fd, stat.S_IMODE(st.st_mode))
        f = os.fdopen(fd, "w")
        fd = None
        with f:
            json.dump(data, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_manifest, manifest_path)
        # Best-effort directory fsync (durability of the rename itself):
        # filesystems without directory fsync must not fail a completed
        # write, so errors here are ignored (the file fsync above is the
        # hard failure).
        try:
            dir_fd = os.open(os.path.dirname(manifest_path) or ".", os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
        tmp_manifest = None
    except Exception as e:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp_manifest is not None:
            try:
                os.remove(tmp_manifest)
            except OSError:
                pass
        print(f"Error: cannot write install manifest {manifest_path}: {e}", file=sys.stderr)
        sys.exit(1)

total_failures = failures + service_failures
if total_failures:
    print(f"Error: rollback failed for {total_failures} record(s) ({failures} file, {service_failures} service); their manifest records were kept in the manifest.", file=sys.stderr)
    sys.exit(1)
' || py_rc=$?
        if [ "$py_rc" -ne 0 ]; then
            log_error "Rollback failed for component [$target_comp] (rc=$py_rc)."
            return "$py_rc"
        fi
    else
        log_error "python3 not found; automatic rollback is unavailable. Files may need manual restoration."
        return 1
    fi

    log_success "Rollback for component [$target_comp] finished!"
}
