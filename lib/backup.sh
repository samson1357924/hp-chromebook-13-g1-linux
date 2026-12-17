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
MANIFEST_DIR="${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}"
MANIFEST_FILE="$MANIFEST_DIR/install-manifest.json"

# Shared Python manifest helpers, embedded in every reader/writer below so
# all entry points classify the path and validate the schema identically.
# read -d '' stores the here-doc verbatim and returns nonzero at EOF only.
read -r -d '' _MANIFEST_PY_HELPERS << 'PY' || true
import datetime, json, os, shutil, stat, sys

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
        diag = mp + ".corrupt." + datetime.datetime.now().strftime("%Y%m%d%H%M%S%f")
        shutil.copyfile(mp, diag)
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

def load_for_write_or_exit(mp):
    # Writers must never open (let alone replace) a non-regular path: a
    # FIFO would hang and a directory would fail halfway through a write.
    # Only the container is validated here: unrelated malformed entries are
    # deliberately preserved (rollback reports them), never dropped by a
    # writer that did not set out to change them. A writer targeting a
    # matching malformed entry refuses instead of replacing it.
    data, kind, detail = load_manifest(mp)
    if kind == "ok":
        return data
    if kind == "absent":
        return {"version": "2.0", "records": [], "services": [], "groups": []}
    if kind == "unreadable":
        print(f"Error: unreadable install manifest {mp}: {detail}", file=sys.stderr)
    else:
        print(f"Error: corrupt install manifest {mp}: {detail}" + _diag_suffix(mp), file=sys.stderr)
    sys.exit(1)

def save_or_exit(mp, data):
    # Atomic write with OSError reported instead of an uncaught traceback.
    # Preserve the manifest's mode/ownership on the temp file (mirroring
    # rollback's final write): otherwise every write turns a root-owned
    # 0600 manifest into the umask default (0644).
    tmp = mp + ".tmp"
    try:
        try:
            st = os.stat(mp)
        except OSError:
            st = None
        with open(tmp, "w") as f:
            json.dump(data, f, indent=2)
            f.flush()
            # Mode/ownership before the fsync so the metadata is durable
            # together with the content it describes.
            if st is not None:
                os.chmod(tmp, stat.S_IMODE(st.st_mode))
                try:
                    os.chown(tmp, st.st_uid, st.st_gid)
                except OSError:
                    pass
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
    except OSError as e:
        try:
            os.remove(tmp)
        except OSError:
            pass
        print(f"Error: cannot write install manifest {mp}: {e}", file=sys.stderr)
        sys.exit(1)

def valid_record(rec):
    # Strict record typing: flags must be REAL JSON booleans. A missing
    # was_existing is corrupt/legacy-unknown, never inferred as False.
    if not (isinstance(rec, dict)
            and isinstance(rec.get("target"), str) and bool(rec["target"])
            and isinstance(rec.get("component"), str) and bool(rec["component"])
            and isinstance(rec.get("was_existing"), bool)
            # "backup_path": null is rejected deliberately: no writer emits
            # it, and a present-but-null path must not silently mean "none".
            and ("backup_path" not in rec or isinstance(rec["backup_path"], str))):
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

def valid_service(svc):
    if not (isinstance(svc, dict)
            and isinstance(svc.get("name"), str) and bool(svc["name"])
            # mirror valid_group: a service without an attributable
            # component must never be acted on
            and isinstance(svc.get("component"), str) and bool(svc["component"])
            and isinstance(svc.get("was_enabled"), bool)
            and isinstance(svc.get("was_active"), bool)):
        return False
    # unit_file_state (EC battery service only, when present) must be a
    # string token: a numeric/bool/object value cannot be mapped to a
    # systemd policy, so the record is malformed and fail-closed like
    # every other mistyped field. Absent (legacy) and "" (legacy-equivalent
    # in rollback) remain valid.
    if "unit_file_state" in svc and not isinstance(svc["unit_file_state"], str):
        return False
    # Name/component strings carrying NUL or lone surrogates are unusable
    # (the _path_unusable rule, applied to names): systemctl/log output
    # cannot carry them end-to-end, so the record is malformed.
    return not (_path_unusable(svc["name"]) or _path_unusable(svc["component"]))

def valid_group(grp):
    if not (isinstance(grp, dict)
            and isinstance(grp.get("group"), str) and bool(grp["group"])
            and isinstance(grp.get("user"), str) and bool(grp["user"])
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
    # regardless of component), a service by (component, name), a group by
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
        lambda s: (s["component"], s["name"]) if isinstance(s, dict)
        and isinstance(s.get("component"), str) and s["component"]
        and isinstance(s.get("name"), str) and s["name"] else None)
    if dup_services:
        dup_comp, dup_name = sorted(dup_services)[0]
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
import os, stat, sys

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
        elif not stat.S_ISREG(after.st_mode):
            raise ValueError(f"unsupported backup entry: {path!r}")
        os.fsync(fd)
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
    sudo python3 -c '
import os, sys
directory = os.path.realpath(os.path.dirname(sys.argv[1]))
while True:
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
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
        # A working root probe is authoritative.
        if sudo -n test -e "$path" 2> /dev/null || sudo -n test -L "$path" 2> /dev/null; then
            return 1
        fi
        return 0
    fi
    # Without a working sudo probe, any unsearchable ancestor may still
    # hide the path; never call that absent. Proving absence of a KNOWN
    # child only needs search (execute) permission, not read permission,
    # and it must hold for every ancestor, not just the immediate parent.
    parent="$(dirname "$path")"
    while :; do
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
    print(f"Error: corrupt install manifest {sys.argv[1]}: {detail}", file=sys.stderr)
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

manifest_recorded_backup() {
    # $1=target; prints the recorded backup_path and returns 0 when the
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
# Scan ALL matching records (see manifest_has_target): any malformed match
# or more than one valid match makes the original ambiguous/untrusted.
query_key = _target_key_safe(target)
if query_key is None:
    sys.exit(2)
if _path_unusable(target):
    sys.exit(2)
matching = [rec for rec in data.get("records", []) if _record_matches_key(rec, query_key)]
for rec in matching:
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
print(stripped)
sys.exit(0)
' "$MANIFEST_FILE" "$target" "$BACKUP_BASE_DIR")" || rc=$?
    case "$rc" in
        0)
            printf '%s\n' "$out"
            return 0
            ;;
        1) return 1 ;;
        *) return 2 ;;
    esac
}

backup_file_manifest_aware() {
    # $1=target $2=component [$3=force refresh: 1 backs up even if tracked]
    # On re-install of an already-tracked target, keep the ORIGINAL backup
    # (first backup) instead of overwriting it with our custom version, so
    # rollback can always restore the pre-customization file. If the recorded
    # backup is provably gone, reinstall FAILS CLOSED rather than re-baseline
    # the installed file as the original. Force refresh (explicit opt-in) is
    # used when the target has reverted to a package-provided file (e.g.
    # after an alsa-ucm-conf upgrade) so rollback restores the upgraded file.
    local target="$1" component="$2" force="${3:-0}"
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
        recorded_backup="$(manifest_recorded_backup "$target")" || bp_rc=$?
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
                    return 0
                    ;;
            esac
        elif [ "$bp_rc" -eq 1 ]; then
            # Legacy record without a recorded path: keep the first backup
            # (rollback's legacy glob fallback still applies).
            log_info "Reinstall: keeping original backup for $target"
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
    backup_file "$target" || return 1
    if ! manifest_add_entry "$target" "$component" "$existed" "${BACKUP_LAST_PATH:-}"; then
        log_error "Failed to record backup for $target in install manifest; aborting."
        # The backup just created is referenced by nothing; leaving it
        # behind lets a later legacy-glob rollback mistake it for the
        # pre-install original.
        if [ -n "${BACKUP_LAST_PATH:-}" ]; then
            if ! sudo rm -rf -- "$BACKUP_LAST_PATH"; then
                log_warn "Could not remove orphan backup $BACKUP_LAST_PATH; remove it manually."
            fi
            BACKUP_LAST_PATH=""
        fi
        return 1
    fi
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
    out="$(timeout "$timeout_s" systemctl "$verb" "$unit" 2> /dev/null)" || rc=$?
    out="${out%%$'\n'*}"
    # Match Python _token(): strip whitespace and CR from the first line.
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    if [ "$verb" = "is-enabled" ]; then
        case "$rc:$out" in
            0:enabled | 0:enabled-runtime | 0:alias | 0:generated | 0:transient) state=enabled ;;
            # man systemctl: static/indirect are NOT enabled - pinned here.
            0:static | 0:indirect) state=disabled ;;
            1:disabled | 1:masked | 1:masked-runtime | 1:linked | 1:linked-runtime) state=disabled ;;
            4:not-found) state=absent ;;
            *) state=unknown ;;
        esac
    else
        case "$rc:$out" in
            0:active) state=active ;;
            3:inactive) state=inactive ;;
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
    printf '%s\n' "${out%%$'\t'*}"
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
data = load_or_exit(mp)
state = 1
valid_matches = 0
for s in data.get("services", []):
    if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp:
        if not valid_service(s):
            sys.exit(2)
        valid_matches += 1
        state = 0
if valid_matches > 1:
    # Ambiguous corrupt state (mirrors manifest_has_target): never let a
    # caller treat duplicate valid records as "the first one wins".
    sys.exit(2)
sys.exit(state)
' "$MANIFEST_FILE" "$1" "$2" || rc=$?
    # Normalize like manifest_group_recorded: a python rc3 here means the
    # sudo -n retry could not read the manifest either, which callers must
    # see as the documented untrusted 2, never as a bare 3.
    case "$rc" in
        0 | 1) return "$rc" ;;
        *) return 2 ;;
    esac
}

manifest_add_service() {
    # $1=unit $2=component — record the enable/active state of a systemd
    # unit at install time so rollback can restore it on uninstall.
    # First record wins: a reinstall must not overwrite the state captured
    # at the original install, or rollback would undo installer-created state.
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record service state: $1"
        return 0
    }
    # Check the recorded state BEFORE querying the live system: a valid
    # record means first-wins (a transient bus-down must not break a
    # reinstall), a malformed one is refused, and only a clean slate needs
    # the is-enabled/is-active queries below.
    local rec_rc=0
    manifest_service_record_state "$1" "$2" || rec_rc=$?
    if [ "$rec_rc" -eq 0 ]; then
        log_info "Service state already recorded for $1; keeping the first record."
        return 0
    fi
    if [ "$rec_rc" -ne 1 ]; then
        log_error "Cannot trust the recorded service state for $1; refusing to update it."
        return 1
    fi
    # m9 reconciliation: the pre-#54 capture probed `systemctl cat` and
    # failed rc1 when cat could not read the unit. That probe is NOT
    # carried over: classification below subsumes it honestly. A
    # confirmed-absent unit (rc4/not-found) records false/false, and any
    # state that cannot be proven exactly (bus down, permission, timeout,
    # garbage token: everything `cat` failure used to stand in for) is
    # UNKNOWN and fails rc1 with a log instead of recording a guess.
    # A cat failure alongside known rc+token state is irrelevant.
    local enabled=0 active=0 enabled_state active_state unit_file_state="" enabled_query=""
    enabled_query="$(systemctl_query_state_ex is-enabled "$1")"
    enabled_state="${enabled_query%%$'\t'*}"
    unit_file_state="${enabled_query#*$'\t'}"
    if [ "$unit_file_state" = "$enabled_query" ]; then
        unit_file_state=""
    fi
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
    sudo env DRY_RUN="${DRY_RUN:-0}" python3 -c "$_MANIFEST_PY_HELPERS"'
mp, name, comp, enabled, active, unit_file_state = sys.argv[1:7]
data = load_for_write_or_exit(mp)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])

def is_match(s):
    return isinstance(s, dict) and s.get("name") == name and s.get("component") == comp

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
service = {
    "name": name, "component": comp,
    "was_enabled": enabled == "1", "was_active": active == "1"
}
# EC battery service only: persist the exact UnitFileState token so the
# deferred rollback (EC uninstall) can re-apply the prior policy
# (enable vs enable --runtime) and verify it exactly. Legacy records
# without the key are handled as boolean-only there. Other services
# keep the plain boolean record shape.
if comp == "ec" and name == "c640-battery-limit.service" and unit_file_state:
    service["unit_file_state"] = unit_file_state
data["services"].append(service)
save_or_exit(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" "$unit_file_state" || return 1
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
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record group: $2@$1"
        return 0
    }
    # ${4:-} (not ${4:-0}): an omitted override must still snapshot, or the
    # caller's pre-add membership check is dead.
    local was_member="${4:-}"
    # Probe the recorded state BEFORE querying live membership (mirrors
    # manifest_add_service): a valid matching record means first-wins, so
    # return without an id -nG query that could fail on a reinstall; an
    # untrusted/malformed matching record (or manifest) refuses here,
    # exactly as the writer below refuses it, without querying or writing.
    local rec_rc=0
    manifest_group_recorded "$1" "$2" "$3" || rec_rc=$?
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
    sudo env DRY_RUN="${DRY_RUN:-0}" python3 -c "$_MANIFEST_PY_HELPERS"'
mp, group, user, comp, member = sys.argv[1:6]
data = load_for_write_or_exit(mp)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])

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
data = load_or_exit(mp)
valid_matches = 0
for g in data.get("groups", []):
    if isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp:
        if not valid_group(g):
            sys.exit(2)
        valid_matches += 1
if valid_matches > 1:
    sys.exit(2)
sys.exit(0 if valid_matches else 1)
' "$MANIFEST_FILE" "$1" "$2" "$3" || rc=$?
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
        log_dryrun "Would remove group record: $2@$1 ($3)"
        return 0
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; cannot remove group record for $2@$1."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo env DRY_RUN="${DRY_RUN:-0}" python3 -c "$_MANIFEST_PY_HELPERS"'
mp, group, user, comp = sys.argv[1:5]
data = load_for_write_or_exit(mp)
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
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would evaluate group membership removal: $2@$1"
        return 0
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
' "$MANIFEST_FILE" "${1:-0}" "${2:-0}" "${3:-0}"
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
found = any(isinstance(r, dict) and r.get("component") == "ec" for r in data.get("records", []))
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
    return any(valid_record(r) and r["component"] == "ec"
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

backup_file() {
    local target="$1"
    [ -z "$target" ] && return 0

    # Track the path of the backup we create so manifest_add_entry can record
    # it; without this, rollback falls back to the oldest glob match.
    BACKUP_LAST_PATH=""

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $target (if exists)"
        return 0
    fi

    if [ -e "$target" ] || [ -L "$target" ]; then
        local timestamp
        # Guarded like mkdir/cp/mv below: an empty timestamp would spin
        # the collision loop into a misleading failure (and, in a tested
        # caller context, fall through silently).
        timestamp="$(date '+%Y%m%d_%H%M%S%N')" || return 1
        # Check mkdir/cp/mv explicitly: callers invoke backup_file in an
        # OR-list (backup_file ... || return 1), which suppresses errexit
        # for the whole function body, so an unchecked failure here would
        # be logged as success and the installer would overwrite the
        # original with no backup to roll back to.
        if ! sudo mkdir -p "$BACKUP_BASE_DIR"; then
            log_error "Failed to create backup directory $BACKUP_BASE_DIR; refusing to continue without a backup."
            BACKUP_LAST_PATH=""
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
            return 1
        fi
        staging_path="$staging_root$target"
        if ! sudo mkdir -p "$(dirname "$staging_path")"; then
            sudo rm -rf -- "$staging_root"
            log_error "Failed to create staging directory for $target; refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        if ! sudo cp -a "$target" "$staging_path"; then
            sudo rm -rf -- "$staging_root"
            log_error "Failed to back up $target; refusing to overwrite the original without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        # Fsync the staged copy before publishing it: a backup that
        # only exists in page cache must not authorize overwriting the
        # original it is supposed to protect.
        if ! backup_fsync_file "$staging_path"; then
            sudo rm -rf -- "$staging_root"
            log_error "Failed to sync the staged backup of $target to disk; refusing to overwrite the original without a durable backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        # Publish atomically under a fresh root: the timestamp can collide
        # (two backups of one target in the same second), and mkdir is the
        # atomic claim, so neither backup can overwrite the other.
        local backup_root="$timestamp" n=0 backup_path
        while ! sudo mkdir "$BACKUP_BASE_DIR/$backup_root" 2> /dev/null; do
            # Only an existing root means a collision; anything else
            # (read-only/full backup dir) is a real error, not a reason to
            # spin through 1000 attempts.
            if ! sudo test -d "$BACKUP_BASE_DIR/$backup_root" 2> /dev/null; then
                sudo rm -rf -- "$staging_root"
                log_error "Failed to create backup directory $BACKUP_BASE_DIR/$backup_root for $target; refusing to continue without a backup."
                BACKUP_LAST_PATH=""
                return 1
            fi
            n=$((n + 1))
            if [ "$n" -gt 1000 ]; then
                sudo rm -rf -- "$staging_root"
                log_error "Failed to allocate a unique backup directory for $target; refusing to continue without a backup."
                BACKUP_LAST_PATH=""
                return 1
            fi
            backup_root="$timestamp.$n"
        done
        backup_path="$BACKUP_BASE_DIR/$backup_root$target"
        if ! sudo mkdir -p "$(dirname "$backup_path")"; then
            sudo rm -rf -- "$staging_root" "$BACKUP_BASE_DIR/$backup_root"
            log_error "Failed to create backup directory for $target (expected $backup_path); refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        if ! sudo mv "$staging_path" "$backup_path"; then
            sudo rm -rf -- "$staging_root" "$BACKUP_BASE_DIR/$backup_root"
            log_error "Failed to publish backup for $target at $backup_path; refusing to overwrite the original without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        sudo rm -rf -- "$staging_root"
        if ! backup_fsync_parents "$backup_path"; then
            sudo rm -rf -- "$BACKUP_BASE_DIR/$backup_root"
            log_error "Failed to sync backup directories for $target; refusing to overwrite the original."
            BACKUP_LAST_PATH=""
            return 1
        fi
        log_info "Backed up existing file: $target -> $backup_path"
        BACKUP_LAST_PATH="$backup_path"
    fi
}

manifest_add_entry() {
    local target="$1"
    local component="$2"
    local was_existing="$3" # 1 = yes, 0 = created new
    local backup_path="${4:-}"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing)"
        return 0
    fi

    # Append entry using python with atomic file write. The writer creates
    # the manifest when absent; it must never pre-create it with tee, which
    # would block forever on a FIFO manifest path.
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    sudo env DRY_RUN="${DRY_RUN:-0}" python3 -c "$_MANIFEST_PY_HELPERS"'
manifest_path = sys.argv[1]
target = sys.argv[2]
comp = sys.argv[3]
existing = sys.argv[4] == "1"
ts = sys.argv[5]
bp = sys.argv[6] if len(sys.argv) > 6 else ""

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
# pre-install state, so never overwrite it with a new snapshot.
if any(not valid_record(r) for r in matching):
    print(f"Error: install manifest {manifest_path}: matching record for {target} is malformed; refusing to overwrite it.", file=sys.stderr)
    sys.exit(1)
if len(matching) > 1:
    # More than one valid record for one target is ambiguous corrupt state
    # (writers dedup by target): replacing all of them would silently pick
    # a winner, so refuse before the replace-all below.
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
data["records"] = [r for r in data["records"] if not _record_matches_key(r, query_key)]
data["records"].append({
    "target": target,
    "component": comp,
    "was_existing": existing,
    "installed_at": ts,
    "backup_path": bp,
    # Mint the own canonical baseline of this snapshot (never copy a replaced
    # baseline): a later ancestor flip must drift-refuse
    # against the referent this record was written for. Only reached on
    # the successful save path above, so every refusal stays
    # byte-identical. This minted key is read lexically thereafter
    # (never re-resolved), of which it is a fixed point.
    "_canonical_key": query_key
})
save_or_exit(manifest_path, data)
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "${backup_path:-}" || return 1
}

rollback_component() {
    local target_comp="${1:-all}"
    # $2=deferred unit (EC battery service): the caller has already
    # requested disable --now before rollback, so this unit is skipped
    # in the pre-file teardown and its prior policy is restored only
    # after the files, gated on every component file record resolving.
    # Callers without a deferred unit keep the generic two-phase path.
    local deferred_unit="${2:-}"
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

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Rollback would process records in $MANIFEST_FILE for component: $target_comp"
        # Dry-run policy (mirrors backup_file_manifest_aware): a corrupt
        # or unreadable manifest warns loudly but neither aborts the
        # preview nor mutates anything; a real rollback would fail before
        # touching any file. Validation tries plain python3 first and falls
        # back to sudo -n, so a valid world-readable manifest does not warn
        # just because sudo is unavailable.
        if ! command -v python3 > /dev/null 2>&1; then
            log_warn "Dry-run rollback: python3 unavailable, cannot validate install manifest $MANIFEST_FILE; a real rollback would fail. Preview only, nothing mutated."
        else
            local val_rc=0
            manifest_python "$_MANIFEST_PY_HELPERS"'
data, kind, detail = load_manifest(sys.argv[1])
if kind == "absent":
    sys.exit(1)
if kind == "unreadable":
    sys.exit(3)
if kind == "corrupt":
    print(detail, file=sys.stderr)
    sys.exit(2)
# Structurally valid is not enough: a malformed entry makes a real
# rollback fail, so the preview must warn about it too (rc 0 either way).
try:
    validate_entries(data)
except ValueError as e:
    print(f"Error: corrupt install manifest {sys.argv[1]}: {e}", file=sys.stderr)
    sys.exit(2)
sys.exit(0)
' "$MANIFEST_FILE" || val_rc=$?
            if [ "$val_rc" -eq 2 ] || [ "$val_rc" -eq 3 ]; then
                log_warn "Dry-run rollback: install manifest $MANIFEST_FILE is corrupt or unreadable; a real rollback would fail without modifying any files. Fix or remove it manually."
            fi
        fi
        return 0
    fi

    if command -v python3 > /dev/null 2>&1; then
        local allowed_prefixes
        allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
        local py_rc=0
        sudo env DRY_RUN="${DRY_RUN:-0}" python3 -c "$_MANIFEST_PY_HELPERS"$'\n'"$_BACKUP_SYNC_PY"'
import copy, glob, fnmatch, shutil, tempfile, subprocess

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
backup_base = sys.argv[3]
allowed_prefixes = tuple(sys.argv[4].split())
deferred_unit = sys.argv[5] if len(sys.argv) > 5 else ""

def in_scope(path):
    # Literal prefix (system defaults like /etc/) or glob pattern (tests)
    return any(path.startswith(p) or fnmatch.fnmatch(path, p) for p in allowed_prefixes)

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
        return recorded_backup if os.path.lexists(recorded_backup) else None
    # Escape glob metacharacters: a target like /etc/foo[1] must not match
    # the backup of /etc/foo1.
    legacy_target = target.rstrip("/") or "/"
    pattern = os.path.join(backup_base, "*", glob.escape(legacy_target.lstrip("/")))
    for match in sorted(glob.glob(pattern)):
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

def _copy_regular_file(src, dst):
    # Do not block on a FIFO substituted after the tree preflight.
    fd = os.open(src, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as source:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError(f"not a regular backup file: {src!r}")
        with open(dst, "wb") as output:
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

def restore_backup(original_backup, target):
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
        for root, dirs, files in os.walk(original_backup):
            for entry in dirs + files:
                entry_path = os.path.join(root, entry)
                if not (os.path.islink(entry_path) or os.path.isdir(entry_path) or os.path.isfile(entry_path)):
                    raise RuntimeError(f"backup entry {entry_path} is not a file, directory, or symlink")
    parent = os.path.dirname(target)
    if parent:
        os.makedirs(parent, exist_ok=True)
    parent_dir = parent or "."
    tmp = None
    trash = None
    try:
        # Build the restored content beside the target, then apply owner/
        # mode/times/xattrs to the TEMP before the swap. A chown after the
        # rename would clear setuid/setgid and file capabilities, and for
        # directories would leave every inner entry root-owned.
        if os.path.islink(original_backup):
            # lexists/readlink (not exists) also recreates dangling symlinks.
            fd, tmp = tempfile.mkstemp(dir=parent_dir, prefix=".rollback-")
            os.close(fd)
            os.remove(tmp)
            os.symlink(os.readlink(original_backup), tmp)
            _chown_entry(original_backup, tmp)
            _copystat_entry(original_backup, tmp)
        elif os.path.isdir(original_backup):
            tmp = tempfile.mkdtemp(dir=parent_dir, prefix=".rollback-")
            # symlinks=True: inner links (even broken ones) are recreated
            # as links instead of failing or being dereferenced.
            shutil.copytree(original_backup, tmp, symlinks=True, dirs_exist_ok=True,
                            copy_function=_copy_regular_file)
            _restore_tree_metadata(original_backup, tmp)
            _fsync_tree(tmp)
        else:
            fd, tmp = tempfile.mkstemp(dir=parent_dir, prefix=".rollback-")
            os.close(fd)
            _copy_regular_file(original_backup, tmp)
            _chown_entry(original_backup, tmp)
            _copystat_entry(original_backup, tmp)
            _fsync_tree(tmp)
        # Swap into place. Files/symlinks replace atomically. For a
        # directory target, rename the old dir aside first (rename
        # cannot replace a non-empty dir), swap the new dir in, then
        # delete the old copy; if the swap fails, put the old dir back.
        if os.path.lexists(target) and os.path.isdir(target) and not os.path.islink(target):
            fd, trash = tempfile.mkstemp(dir=parent_dir, prefix=".rollback-old-")
            os.close(fd)
            os.remove(trash)
            os.rename(target, trash)
            try:
                os.rename(tmp, target)
            except Exception:
                os.rename(trash, target)
                trash = None
                raise
            tmp = None
            shutil.rmtree(trash, ignore_errors=True)
            trash = None
        elif os.path.lexists(target):
            os.replace(tmp, target)
            tmp = None
        else:
            os.rename(tmp, target)
            tmp = None
        # Best-effort durability for the rename itself (tmp is None
        # only after a successful swap above).
        _fsync_dir_best_effort(parent_dir)
    finally:
        if tmp is not None and os.path.lexists(tmp):
            if os.path.isdir(tmp) and not os.path.islink(tmp):
                shutil.rmtree(tmp, ignore_errors=True)
            else:
                try:
                    os.remove(tmp)
                except OSError:
                    pass

# Full structural validation; a corrupt/unreadable manifest aborts loudly
# and preserves the file byte-for-byte (no tmp write / os.replace happens
# on this path). A manifest that vanished meanwhile is a no-op.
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
original_services = list(data.get("services", []))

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
    isinstance(rec, dict)
    and isinstance(rec.get("component"), str) and rec["component"]
    and (target_comp == "all" or rec["component"] == target_comp)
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
    lambda s: (s["component"], s["name"]) if isinstance(s, dict)
    and isinstance(s.get("component"), str) and s["component"]
    and isinstance(s.get("name"), str) and s["name"] else None)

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
service_failures = 0
matched_services = 0
# Ids of deferred-unit copies refused as duplicates in the pre-loop:
# already counted as service failures there, and the post-file deferred
# restore must not retry them.
deferred_dup_ids = set()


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


def classify_is_enabled(result):
    key = (result.returncode, _token(result))
    if key in ((0, "enabled"), (0, "enabled-runtime"), (0, "alias"), (0, "generated"), (0, "transient")):
        return "enabled"
    # man systemctl: static/indirect are NOT enabled - pinned here.
    if key in ((0, "static"), (0, "indirect")):
        return "disabled"
    if key in ((1, "disabled"), (1, "masked"), (1, "masked-runtime"), (1, "linked"), (1, "linked-runtime")):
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
        if isinstance(svc_name, str) and svc_name and (svc_comp, svc_name) in dup_services:
            print(f"  [FAILED] duplicate service record for {svc_name} (component: {svc_comp}); keeping all duplicate records and making no service changes.", file=sys.stderr)
            service_failures += 1
            if deferred_unit and svc_name == deferred_unit and svc_comp == target_comp:
                deferred_dup_ids.add(id(svc))
            remaining_services.append(svc)
            continue
        matched_services += 1
        # Deferred unit (EC battery service): the caller already requested
        # disable --now before rollback, so skip BOTH the pre-file
        # teardown and the generic positive deferral here. The record is
        # kept untouched and handled after the files (prior-policy
        # restore gated on unresolved component records); validity is
        # checked there, before any systemctl call for it.
        if deferred_unit and svc_name == deferred_unit and svc_comp == target_comp:
            remaining_services.append(svc)
            continue
        # Real booleans only: null/0/1/"false" would silently pick the
        # wrong systemctl action, so refuse before calling systemctl at all.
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
            service_failures += 1
            remaining_services.append(svc)
            continue
        if svc["was_enabled"] or svc["was_active"]:
            deferred_services.append(svc)
            remaining_services.append(svc)
        # else: fully torn down, drop the record.
    except Exception as e:
        print(f"  [FAILED] restoring service state failed: {e}", file=sys.stderr)
        service_failures += 1
        remaining_services.append(svc)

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
    if target_comp != "all" and comp != target_comp:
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
        if current_key != initial_key or (frozen_key is not None and current_key != frozen_key):
            snapshot_detail = f"; in-run snapshot was {frozen_key}" if frozen_key is not None and frozen_key != initial_key else ""
            print(f"  [FAILED] target {target} changed during rollback (was {initial_key}, now {current_key}{snapshot_detail}); keeping record and leaving the target untouched. record quarantined for manual review; remove _rollback_quarantine and _canonical_key only after repairing the manifest.", file=sys.stderr)
            rec_copy = dict(rec)
            rec_copy["_rollback_quarantine"] = {"reason": "drift", "key": initial_key}
            remaining_records.append(rec_copy)
            failures += 1
            attributable_failures += 1
            continue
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
        real = os.path.realpath(target)
        if real in PROTECTED_DIRS or not in_scope(real):
            # Out-of-scope records are deliberately kept but do not count as
            # matched: a component with only such records still warns. This
            # record IS for the selected component (other components were
            # continued above), so track the skip separately to gate any
            # deferred service actions for this component.
            scope_skips += 1
            print(f"  [SKIPPED OUT-OF-SCOPE TARGET] {target}", file=sys.stderr)
            remaining_records.append(rec)
            continue
        matched += 1
        print(f"Processing rollback for: {target} (component: {comp})")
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
            restore_backup(original_backup, target)
            continue
        if not was_existing:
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
            restore_backup(original_backup, target)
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
restored_ids = set()
if deferred_services:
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

# Deferred-unit restore (EC battery service): the caller already
# disabled it before the files, so only its prior policy comes back
# here — after the files, never in the pre-file teardown above. ANY
# unresolved record for this component (failed, quarantined, or
# out-of-scope-skipped) makes the run partial independently of the
# service state: even a both-false record (dropped below, since the
# caller already disabled/stopped it) or a missing service record
# cannot turn retained component file records into success.
deferred_partial = False
if deferred_unit:
    unresolved_component_records = [
        r for r in remaining_records
        if isinstance(r, dict) and r.get("component") == target_comp]
    if unresolved_component_records:
        deferred_partial = True
        print(f"Unresolved {target_comp} file records remain ({len(unresolved_component_records)}): original file(s) for {len(unresolved_component_records)} {target_comp} record(s) were not restored; record(s) retained in manifest for retry.", file=sys.stderr)
    deferred_copies = [
        s for s in remaining_services
        if id(s) not in deferred_dup_ids
        and isinstance(s, dict)
        and s.get("name") == deferred_unit
        and s.get("component") == target_comp]
    restorables = []
    for svc in deferred_copies:
        if not valid_service(svc):
            service_failures += 1
            print(f"  [FAILED] malformed service record restoring {deferred_unit}: {svc!r}; keeping record.", file=sys.stderr)
            continue
        if not svc["was_enabled"] and not svc["was_active"]:
            # Both-false record: EC uninstall normally already
            # disabled/stopped the unit, so there may be nothing to
            # restore — but only drop the record after VERIFYING the
            # unit really is disabled+inactive (or not-found). An
            # enabled/active unit, a failed show, or an incomplete
            # report keeps the record (and fails the run) instead of
            # silently forgetting a live service.
            verified_gone = False
            try:
                show_result = systemctl("show", "--all", svc["name"], "-p", "LoadState", "-p", "ActiveState", "-p", "UnitFileState")
                if show_result.returncode == 0:
                    shown = {}
                    for line in (show_result.stdout or "").splitlines():
                        if "=" in line:
                            shown_key, shown_value = line.split("=", 1)
                            shown[shown_key] = shown_value
                    if all(k in shown for k in ("LoadState", "ActiveState", "UnitFileState")):
                        if shown["LoadState"] == "not-found" and shown["ActiveState"] == "inactive" \
                                and shown["UnitFileState"] in ("", "not-found"):
                            verified_gone = True
                        elif shown["LoadState"] == "loaded" and shown["ActiveState"] == "inactive" \
                                and shown["UnitFileState"] in ("disabled", "masked", "masked-runtime", "linked", "linked-runtime", "static", "indirect"):
                            verified_gone = True
            except Exception:
                verified_gone = False
            if verified_gone:
                restored_ids.add(id(svc))
                continue
            service_failures += 1
            deferred_partial = True
            print("  [FAILED] could not verify " + svc["name"] + " is disabled+inactive or absent after the both-false record; keeping record for retry.", file=sys.stderr)
            continue
        restorables.append(svc)
    if restorables and unresolved_component_records:
        for svc in restorables:
            service_failures += 1
            print(f"Service state for {deferred_unit} not restored: unresolved {target_comp} file records remain; resolve those file records, then retry uninstall.", file=sys.stderr)
    elif restorables:
        reload_result = systemctl("daemon-reload")
        if reload_result.returncode != 0:
            report_systemctl_failure("daemon-reload", "", reload_result)
            reload_detail = (reload_result.stderr or "").strip() or f"rc={reload_result.returncode}"
            for svc in restorables:
                service_failures += 1
                print(f"Could not restore {deferred_unit}: daemon-reload failed: {reload_detail}. Record retained; run sudo systemctl daemon-reload and restore the recorded service state, then retry uninstall.", file=sys.stderr)
        else:
            for svc in restorables:
                try:
                    # New-invocation backstop (was_active only): capture
                    # the InvocationID and active state BEFORE any
                    # enable/start/restart below. Files have already
                    # been restored, so a unit that is still active here
                    # is running its pre-restore invocation: `start`
                    # would be a no-op for it, so it must be restarted
                    # and the post-restore InvocationID must change
                    # before the record may be consumed. An inactive
                    # unit keeps the plain `start` below (which trivially
                    # creates a new invocation). This deliberately
                    # extends to was_active-only baselines; an
                    # enabled-only baseline takes no start/restart and
                    # is still verified inactive by the final show.
                    # The #54 generic deferred path above is untouched.
                    pre_invocation_id = ""
                    pre_active_at_restore = False
                    if svc["was_active"]:
                        pre_result = systemctl("show", "--all", deferred_unit, "-p", "LoadState", "-p", "ActiveState", "-p", "UnitFileState", "-p", "InvocationID")
                        if pre_result.returncode != 0:
                            report_systemctl_failure("show", deferred_unit, pre_result)
                            raise RuntimeError((pre_result.stderr or "").strip() or f"systemctl show exited {pre_result.returncode}")
                        pre_state = {}
                        for pre_line in (pre_result.stdout or "").splitlines():
                            if "=" in pre_line:
                                pre_key, pre_value = pre_line.split("=", 1)
                                pre_state[pre_key] = pre_value
                        if not all(key in pre_state for key in ("LoadState", "ActiveState", "UnitFileState", "InvocationID")):
                            raise ValueError("incomplete systemctl show report before deferred restore")
                        pre_invocation_id = pre_state["InvocationID"].strip()
                        pre_active_at_restore = pre_state["ActiveState"] in ("active", "activating", "deactivating")
                        if pre_active_at_restore and not _valid_invocation_id(pre_invocation_id):
                            raise ValueError("active unit has no valid InvocationID before deferred restore")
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
                    not_found_ok = (exotic_unit_file_state and not svc["was_enabled"]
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
                    elif exotic_unit_file_state and not svc["was_enabled"]:
                        load_state_ok = state["LoadState"] == "loaded"
                        unit_file_state_ok = state["UnitFileState"] in ("disabled", "masked", "masked-runtime", "linked", "linked-runtime", "static", "indirect")
                    else:
                        load_state_ok = state["LoadState"] == "loaded"
                        unit_file_state_ok = state["UnitFileState"] == policy
                    if not load_state_ok \
                            or not unit_file_state_ok \
                            or state["ActiveState"] != ("active" if svc["was_active"] else "inactive"):
                        raise ValueError("systemd state does not match the recorded state")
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
                    restored_ids.add(id(svc))
                except Exception as e:
                    service_failures += 1
                    deferred_partial = True
                    print(f"Could not restore {deferred_unit}: {e}. Record retained; run sudo systemctl daemon-reload and restore the recorded service state, then retry uninstall.", file=sys.stderr)
remaining_services = [s for s in remaining_services if id(s) not in restored_ids]
data["services"] = remaining_services

# Persist successes even when some records failed: remaining_records holds
# only other-component, out-of-scope, and failed records. Skip the write
# entirely when nothing changed (a zero-match rollback must not rewrite
# the manifest), preserve the original mode/ownership on the temp file,
# and report write errors instead of dying with a traceback.
data["records"] = remaining_records
changed = remaining_records != original_records or remaining_services != original_services
if changed:
    try:
        st = os.stat(manifest_path)
        tmp_manifest = manifest_path + ".tmp"
        with open(tmp_manifest, "w") as f:
            json.dump(data, f, indent=2)
            f.flush()
            # Mode/ownership before the fsync so the metadata is
            # durable together with the content (mirrors save_or_exit).
            os.chmod(tmp_manifest, stat.S_IMODE(st.st_mode))
            try:
                os.chown(tmp_manifest, st.st_uid, st.st_gid)
            except OSError:
                pass
            os.fsync(f.fileno())
        os.replace(tmp_manifest, manifest_path)
        try:
            dir_fd = os.open(os.path.dirname(manifest_path) or ".", os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
    except OSError as e:
        try:
            os.remove(manifest_path + ".tmp")
        except OSError:
            pass
        print(f"Error: cannot write install manifest {manifest_path}: {e}", file=sys.stderr)
        sys.exit(1)

total_failures = failures + service_failures
if total_failures or deferred_partial:
    # The manifest write above always precedes this exit, so retained
    # records (incl. unresolved deferred component records with no
    # service failure counted) are persisted for retry.
    if total_failures:
        print(f"Error: rollback failed for {total_failures} record(s) ({failures} file, {service_failures} service); their manifest records were kept in the manifest.", file=sys.stderr)
    else:
        print(f"Error: rollback failed: unresolved {target_comp} file records remain; their manifest records were kept in the manifest.", file=sys.stderr)
    sys.exit(1)
' "$MANIFEST_FILE" "$target_comp" "$BACKUP_BASE_DIR" "$allowed_prefixes" "$deferred_unit" || py_rc=$?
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
