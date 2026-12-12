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

# User-scoped manifest records (#48, shared contract with #47): a record
# may carry "user": "<username>" (absent = system/root record, as before).
# rollback_component scopes such a record to its owner's home only —
# a single canonical home (pw_dir when it really is that user's home,
# else /home/<user>/; /root/ only for root, never /home/root/) — never
# a blanket /home.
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
sys.exit(0 if cand != base and cand.startswith(prefix) else 1)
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
    python3 -c '
import os, sys
base = os.path.realpath(sys.argv[1])
cand_path = sys.argv[2]
cand_path = cand_path.rstrip("/") or "/"
if os.path.islink(cand_path) and os.path.basename(cand_path) not in (".", "..", ""):
    cand = os.path.join(os.path.realpath(os.path.dirname(cand_path) or "."), os.path.basename(cand_path))
else:
    cand = os.path.realpath(cand_path)
prefix = "/" if base == "/" else base.rstrip("/") + "/"
sys.exit(0 if cand != base and cand.startswith(prefix) else 1)
' "$BACKUP_BASE_DIR" "$1" 2> /dev/null
}

manifest_has_target() {
    # $1=target; returns 0 if already tracked in the manifest, 1 if absent
    # or untracked, and 2 if the manifest exists but is corrupt/unreadable.
    # Callers that only distinguish tracked-vs-untracked (if
    # manifest_has_target) treat both 1 and 2 as "not tracked";
    # backup_file_manifest_aware checks for 2 explicitly and aborts before
    # backing up or recording anything.
    [ -f "$MANIFEST_FILE" ] || return 1
    local rc=0
    python3 -c '
import json, re, sys, os
mp, t = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    sys.exit(1)
try:
    with open(mp) as f:
        d = json.load(f)
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("\"records\" is not a list")
    for r in records:
        if isinstance(r, dict) and "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                raise ValueError("\"components\" is not a list of non-empty strings")
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            # "user": "" reads as absent/system (writers must omit the
            # key; see the header contract). Any other non-string or
            # non-matching value is corrupt.
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
except Exception as e:
    print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
    sys.exit(2)
sys.exit(0 if any(isinstance(r, dict) and r.get("target") == t for r in records) else 1)
' "$MANIFEST_FILE" "$1" || rc=$?
    if [ "$rc" -eq 1 ]; then
        return 1
    fi
    if [ "$rc" -ne 0 ]; then
        # rc=2 from python (corrupt), or an unexpected python failure:
        # either way the manifest cannot be trusted, so abort loudly
        # instead of reporting the target as untracked. Dry-run policy is
        # applied by callers (warn + preview, never abort a preview), so
        # here dry-run only downgrades the log level.
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_warn "Corrupt install manifest at $MANIFEST_FILE; dry-run preview only, a real install/uninstall would abort here. Fix or remove it manually."
        else
            log_error "Refusing to trust corrupt install manifest at $MANIFEST_FILE; fix or remove it manually before installing/uninstalling."
        fi
        return 2
    fi
    return 0
}

manifest_recorded_backup_path() {
    # $1=target; print the backup_path recorded for the first matching
    # manifest record. Exit status mirrors manifest_has_target: 0 =
    # found (or absent/untracked, printing nothing), 2 = corrupt
    # manifest or malformed user/components record (warning on
    # stderr, nothing on stdout). Emptiness with rc=0 is "untracked";
    # rc=2 must never be read as untracked — callers making safety
    # decisions must also go through the aware writer, which aborts
    # loudly on a corrupt manifest before mutating. Deliberately NOT
    # run via sudo: this advisory pre-read happens inside $(...) in
    # deploy_wireplumber, where a sudo prompt/failure would corrupt
    # the command substitution; it stays readable as the invoking
    # user and the sudo'd aware writer remains the authoritative
    # corrupt-manifest check before anything is removed.
    [ -f "$MANIFEST_FILE" ] || return 0
    local rc=0 out quoted_manifest="" quoted_target=""
    printf -v quoted_manifest '%q' "$MANIFEST_FILE"
    printf -v quoted_target '%q' "$1"
    out="$(python3 -c '
import json, re, sys, os
mp, t = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    sys.exit(1)
try:
    with open(mp) as f:
        d = json.load(f)
    if not isinstance(d, dict):
        raise ValueError("top level is not a JSON object")
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("\"records\" is not a list")
    for r in records:
        if isinstance(r, dict) and "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                raise ValueError("\"components\" is not a list of non-empty strings")
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
except Exception as e:
    print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
    sys.exit(2)
for r in records:
    if isinstance(r, dict) and r.get("target") == t:
        bp = r.get("backup_path")
        if isinstance(bp, str):
            print(bp)
        break
' "$MANIFEST_FILE" "$1")" || rc=$?
    if [ "$rc" -eq 2 ]; then
        log_warn "Install manifest at $quoted_manifest is corrupt/unreadable; recorded backup path for $quoted_target unavailable."
        return 2
    fi
    if [ "$rc" -ne 0 ]; then
        log_warn "Could not read install manifest at $quoted_manifest (rc=$rc); recorded backup path for $quoted_target unavailable."
        return 2
    fi
    printf '%s' "$out"
}

backup_file_manifest_aware() {
    # $1=target $2=component [$3=force refresh: 1 backs up even if tracked]
    # [$4=user: owning username for user-scoped records; empty = system]
    # On re-install of an already-tracked target, keep the ORIGINAL backup
    # (first backup) instead of overwriting it with our custom version, so
    # rollback can always restore the pre-customization file. Force refresh is
    # used when the target has reverted to a package-provided file (e.g. after
    # an alsa-ucm-conf upgrade) so rollback restores the upgraded file.
    # Shared targets (e.g. a WirePlumber drop-in deployed by both audio and
    # power) are reference-counted: a second component installing an already
    # tracked target does not re-back up, but is appended to the record's
    # "components" owners, and the file is only restored/removed when the
    # LAST owner rolls back. The legacy "component" field stays populated
    # with the first owner for downgrade/mixed-version readers.
    local target="$1" component="$2" force="${3:-0}" user="${4:-}"
    local quoted_user="" quoted_target=""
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
        log_info "Reinstall: keeping original backup for $target"
        # Co-owner registration only: manifest_add_entry merge semantics
        # append $component (idempotently) without touching the baseline
        # backup, was_existing, or installed_at. No re-backup happens here,
        # so the first-install baseline survives. In dry-run
        # manifest_add_entry is a no-op preview and nothing is persisted.
        if ! manifest_add_entry "$target" "$component" "$existed" "" "" "$user"; then
            log_error "Failed to record component '$component' as co-owner of $target in install manifest; aborting."
            return 1
        fi
        return 0
    fi

    BACKUP_LAST_PATH=""
    backup_file "$target" || return 1
    # $force is forwarded so a refresh updates the baseline backup while
    # preserving any existing co-owners (see manifest_add_entry).
    if ! manifest_add_entry "$target" "$component" "$existed" "${BACKUP_LAST_PATH:-}" "$force" "$user"; then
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
        if [ -n "${BACKUP_LAST_PATH:-}" ] && { [ -e "$stripped_orphan_path" ] || [ -L "$stripped_orphan_path" ]; }; then
            local quoted_backup_path="" quoted_target=""
            printf -v quoted_backup_path '%q' "$BACKUP_LAST_PATH"
            printf -v quoted_target '%q' "$target"
            if ! _backup_path_is_deletable "$stripped_orphan_path"; then
                log_warn "Refusing to remove orphaned backup $quoted_backup_path for $quoted_target after manifest recording failed: path is outside the backup base; remove it manually."
            else
                local orphan_rm_failed=0
                if [ -d "$stripped_orphan_path" ] && [ ! -L "$stripped_orphan_path" ]; then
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
        log_error "Failed to record backup for $target in install manifest; aborting."
        return 1
    fi
}

backup_meson_install_plan() {
    # $1 = build dir, $2 = component [$3 = user: owning username for
    # user-scoped records; empty/absent = system]
    # meson writes the full install plan (absolute destinations incl. soname
    # symlinks, .pc, .gir, .typelib, headers) into build/meson-info/
    # intro-installed.json. Back up / record every destination that ninja
    # install will write, so uninstall can restore or remove all of them.
    local builddir="$1" component="$2" user="${3:-}"
    local plan="$builddir/meson-info/intro-installed.json"
    if [ ! -f "$plan" ]; then
        if ! command -v meson > /dev/null 2>&1; then
            log_error "No install plan and meson unavailable; cannot record rollback coverage for $component."
            return 1
        fi
        if ! mkdir -p "$(dirname "$plan")"; then
            log_error "Cannot create install plan directory for $builddir; cannot record rollback coverage for $component."
            return 1
        fi
        # NOTE: the redirection creates/truncates $plan even when meson
        # fails, so a failed introspect must be checked explicitly here
        # and validated below; falling through with a 0-byte plan would
        # silently record nothing and report success.
        if ! meson introspect --installed "$builddir" > "$plan" 2> /dev/null; then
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
for dest in plan.values():
    if isinstance(dest, str) and not dest.startswith(skip):
        print(dest)
' "$plan" "$skip_prefixes")" || parse_rc=$?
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
        backup_file_manifest_aware "$dest" "$component" 0 "$user" || backup_rc=1
    done <<< "$dests"
    return "$backup_rc"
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
    systemctl cat "$1" > /dev/null 2>&1 || return 0
    local enabled active
    systemctl is-enabled "$1" > /dev/null 2>&1 && enabled=1 || enabled=0
    systemctl is-active "$1" > /dev/null 2>&1 && active=1 || active=0
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c '
import json, re, sys, os
mp, name, comp, enabled, active = sys.argv[1:6]
data = {"version":"2.0","records":[],"services":[],"groups":[]}
if os.path.exists(mp):
    try:
        with open(mp) as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("top level is not a JSON object")
    except Exception as e:
        # Corrupt manifest: abort without touching the file (preserved
        # byte-for-byte) instead of silently replacing it with an empty
        # one and wiping every previously recorded file/service/group.
        print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
        sys.exit(1)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
for key in ("records", "services", "groups"):
    if not isinstance(data[key], list):
        print(f"Error: corrupt install manifest {mp}: \"{key}\" is not a list", file=sys.stderr)
        sys.exit(1)
for r in data["records"]:
    if isinstance(r, dict) and "user" in r:
        u = r["user"]
        if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
            print(f"Error: corrupt install manifest {mp}: \"user\" is not a valid username", file=sys.stderr)
            sys.exit(1)
for g in data["groups"]:
    if isinstance(g, dict) and "user" in g:
        u = g["user"]
        if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
            print(f"Error: corrupt install manifest {mp}: \"groups[].user\" is not a valid username", file=sys.stderr)
            sys.exit(1)
if not any(isinstance(s, dict) and s.get("name") == name and s.get("component") == comp for s in data["services"]):
    data["services"].append({
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1"
    })
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp, mp)
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" || return 1
}

manifest_add_group() {
    # $1=group $2=user $3=component [$4=was_member override: 0/1] — record
    # whether the user was already a member of the group BEFORE we added
    # them (snapshot it before usermod), so uninstall only removes
    # memberships we created. First record wins: a reinstall must not
    # overwrite the membership state captured at the original install.
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    # Validate the user field (format only; groups have no file target,
    # so no target-scope check) before any mutation, mirroring
    # manifest_add_entry: =~ ^...$ matches before a trailing newline,
    # so reject control chars explicitly first; %q keeps the
    # offending value from forging log lines.
    local quoted_group_user="" quoted_group="" quoted_component=""
    case "$2" in
        *$'\n'* | *$'\r'* | *[[:cntrl:]]*)
            printf -v quoted_group_user '%q' "$2"
            printf -v quoted_group '%q' "$1"
            printf -v quoted_component '%q' "$3"
            log_error "Invalid user $quoted_group_user for group record $quoted_group (component $quoted_component); refusing to record it."
            return 1
            ;;
    esac
    if ! [[ "$2" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        printf -v quoted_group_user '%q' "$2"
        printf -v quoted_group '%q' "$1"
        printf -v quoted_component '%q' "$3"
        log_error "Invalid user $quoted_group_user for group record $quoted_group (component $quoted_component); refusing to record it."
        return 1
    fi
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record group: $2@$1"
        return 0
    }
    local was_member="${4:-0}"
    if [ "$was_member" != "0" ] && [ "$was_member" != "1" ]; then
        id -nG "$2" 2> /dev/null | tr ' ' '\n' | grep -qx "$1" && was_member=1 || was_member=0
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c '
import json, re, sys, os
mp, group, user, comp, member = sys.argv[1:6]
if user and not re.fullmatch(r"[a-z_][a-z0-9_-]*", user):
    print(f"Error: invalid user {user!r} for group record {group}", file=sys.stderr)
    sys.exit(1)
data = {"version":"2.0","records":[],"services":[],"groups":[]}
if os.path.exists(mp):
    try:
        with open(mp) as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("top level is not a JSON object")
    except Exception as e:
        # Corrupt manifest: abort without touching the file (preserved
        # byte-for-byte) instead of silently replacing it with an empty
        # one and wiping every previously recorded file/service/group.
        print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
        sys.exit(1)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
for key in ("records", "services", "groups"):
    if not isinstance(data[key], list):
        print(f"Error: corrupt install manifest {mp}: \"{key}\" is not a list", file=sys.stderr)
        sys.exit(1)
for r in data["records"]:
    if isinstance(r, dict) and "user" in r:
        u = r["user"]
        if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
            print(f"Error: corrupt install manifest {mp}: \"user\" is not a valid username", file=sys.stderr)
            sys.exit(1)
for g in data["groups"]:
    if isinstance(g, dict) and "user" in g:
        u = g["user"]
        if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
            print(f"Error: corrupt install manifest {mp}: \"groups[].user\" is not a valid username", file=sys.stderr)
            sys.exit(1)
if not any(isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp for g in data["groups"]):
    data["groups"].append({
        "group": group, "user": user, "component": comp,
        "was_member": member == "1"
    })
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp, mp)
' "$MANIFEST_FILE" "$1" "$2" "$3" "$was_member" || return 1
}

remove_group_membership() {
    # $1=group $2=user $3=component — call AFTER rollback_component (so udev
    # rules are gone and the reference check is accurate).
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would evaluate group membership removal: $2@$1"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    # Only remove membership if WE recorded adding it (user was not already
    # a member before our install).
    # Reader exit codes: 0 = we added the membership, 1 = not ours/absent,
    # 2 = corrupt manifest (abort loudly instead of treating a corrupt
    # manifest as "was already a member" and silently keeping state).
    local ours_rc=0
    python3 -c '
import json, re, sys, os
mp, group, user, comp = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(1)
try:
    with open(mp) as f:
        d = json.load(f)
    groups = d.get("groups", [])
    if not isinstance(groups, list):
        raise ValueError("\"groups\" is not a list")
    records = d.get("records", [])
    if not isinstance(records, list):
        raise ValueError("\"records\" is not a list")
    # Pre-mutation validation (mirrors the cleanup writer below): a
    # malformed records[].user/groups[].user makes the manifest
    # corrupt, so abort with rc=2 BEFORE any gpasswd -d runs and keep
    # every record for a later retry after the manifest is fixed.
    for r in records:
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
    for g in groups:
        if isinstance(g, dict) and "user" in g:
            u = g["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"groups[].user\" is not a valid username")
except Exception as e:
    print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
    sys.exit(2)
for g in groups:
    if isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp:
        sys.exit(0 if not g.get("was_member") else 1)
sys.exit(1)
' "$MANIFEST_FILE" "$1" "$2" "$3" || ours_rc=$?
    if [ "$ours_rc" -eq 1 ]; then
        log_info "User '$2' was already in group '$1' before install; keeping membership."
        return 0
    fi
    if [ "$ours_rc" -ne 0 ]; then
        log_error "Refusing to change group membership based on corrupt install manifest at $MANIFEST_FILE; fix or remove it manually."
        return 1
    fi
    # Keep membership if another udev rule (e.g. from another component
    # still installed) references the group.
    if grep -rl "GROUP=\"$1\"" /etc/udev/rules.d/ 2> /dev/null | grep -q .; then
        log_info "udev rules still reference group '$1'; keeping '$2' in it."
        return 0
    fi
    if sudo gpasswd -d "$2" "$1" 2> /dev/null; then
        log_info "Removed '$2' from group '$1'."
    else
        # Return 0 deliberately (best-effort cleanup): the manifest record
        # is left untouched, so rerunning uninstall can retry the removal.
        log_warn "Could not remove '$2' from group '$1'; manifest record kept so a later uninstall rerun can retry."
        return 0
    fi
    sudo python3 -c '
import json, re, sys, os
mp, group, user, comp = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(0)
try:
    with open(mp) as f:
        d = json.load(f)
    if not isinstance(d, dict):
        raise ValueError("top level is not a JSON object")
    if not isinstance(d.get("groups", []), list):
        raise ValueError("\"groups\" is not a list")
    if not isinstance(d.get("records", []), list):
        raise ValueError("\"records\" is not a list")
    for r in d.get("records", []):
        if isinstance(r, dict) and "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"user\" is not a valid username")
    for g in d.get("groups", []):
        if isinstance(g, dict) and "user" in g:
            u = g["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                raise ValueError("\"groups[].user\" is not a valid username")
except Exception as e:
    # Corrupt manifest: abort without touching the file (preserved
    # byte-for-byte); the group record is kept for a later retry.
    print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
    sys.exit(1)
d.setdefault("groups", [])
d["groups"] = [g for g in d["groups"] if not (isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp)]
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(d, f, indent=2)
os.replace(tmp, mp)
' "$MANIFEST_FILE" "$1" "$2" "$3"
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
        timestamp="$(date '+%Y%m%d_%H%M%S%N')"
        local backup_path="$BACKUP_BASE_DIR/$timestamp$target"
        if ! _backup_path_is_confined "$backup_path"; then
            local quoted_backup_path="" quoted_target=""
            printf -v quoted_backup_path '%q' "$backup_path"
            printf -v quoted_target '%q' "$target"
            log_error "Refusing to back up $quoted_target to $quoted_backup_path: backup path is outside the backup base (or python3 is unavailable to verify confinement); refusing to continue without a confined backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        # Check mkdir/cp explicitly: callers invoke backup_file in an
        # OR-list (backup_file ... || return 1), which suppresses errexit
        # for the whole function body, so an unchecked failure here would
        # be logged as success and the installer would overwrite the
        # original with no backup to roll back to.
        if ! sudo mkdir -p "$(dirname "$backup_path")"; then
            log_error "Failed to create backup directory for $target (expected $backup_path); refusing to continue without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        if ! sudo cp -a "$target" "$backup_path"; then
            # A failed cp may have left a partial destination behind;
            # remove just-created backup_path (deletion-confined to
            # the backup base: a partial final-component symlink copy
            # is confined by its parent-resolved location and
            # unlinked with rm -f, never followed; only a real dir —
            # after stripping trailing slashes, so [ -L ] sees a
            # "link/" partial copy as a link — gets rm -rf so a
            # partial directory copy goes too)
            # before clearing BACKUP_LAST_PATH, so it cannot be
            # mistaken for a complete pre-install backup later.
            local stripped_partial_path="$backup_path"
            while [ "$stripped_partial_path" != "/" ] && [ "${stripped_partial_path%/}" != "$stripped_partial_path" ]; do
                stripped_partial_path="${stripped_partial_path%/}"
            done
            if [ -e "$stripped_partial_path" ] || [ -L "$stripped_partial_path" ]; then
                local quoted_partial_backup="" quoted_target=""
                printf -v quoted_partial_backup '%q' "$backup_path"
                printf -v quoted_target '%q' "$target"
                if _backup_path_is_deletable "$stripped_partial_path"; then
                    local partial_rm_failed=0
                    if [ -d "$stripped_partial_path" ] && [ ! -L "$stripped_partial_path" ]; then
                        sudo rm -rf -- "$stripped_partial_path" || partial_rm_failed=1
                    else
                        sudo rm -f -- "$stripped_partial_path" || partial_rm_failed=1
                    fi
                    if [ "$partial_rm_failed" = "1" ]; then
                        log_warn "Could not remove partial backup $quoted_partial_backup for $quoted_target after cp failed; remove it manually."
                    fi
                else
                    log_warn "Refusing to remove partial backup $quoted_partial_backup for $quoted_target after cp failed: path is outside the backup base; remove it manually."
                fi
            fi
            log_error "Failed to back up $target to $backup_path; refusing to overwrite the original without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        log_info "Backed up existing file: $target -> $backup_path"
        BACKUP_LAST_PATH="$backup_path"
    fi
}

manifest_add_entry() {
    # $1=target $2=component $3=was_existing $4=backup_path [$5=force refresh]
    # [$6=user: owning username for user-scoped records; empty = system]
    # Records are keyed by target and reference-counted by component: if the
    # target is already recorded, this MERGES instead of replacing — the
    # calling component is appended to "components" if new (legacy records
    # without "components" read as [component], and "component" is kept as
    # the first owner), while was_existing/backup_path/installed_at (the
    # first-install baseline) are preserved. Idempotent for a repeat install
    # by the same component. With $5=1 (force refresh from
    # backup_file_manifest_aware) the baseline fields are updated to the
    # freshly taken backup, but the owners list is still preserved (plus
    # the calling component if it is new). Force refresh is a trusted
    # rebaseline: callers must only pass $5=1 when the current file is
    # the intended new baseline (e.g. reverted by a package upgrade),
    # because rollback will restore it instead of the first-install
    # original.
    local target="$1"
    local component="$2"
    local was_existing="$3" # 1 = yes, 0 = created new
    local backup_path="${4:-}"
    local refresh="${5:-0}"
    local user="${6:-}"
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

    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/ /var/lib/alsa/}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Dry-run scope validation: run the same effective-user check
        # as the real writer (check-only, nothing mutated) so the
        # preview is honest. If it would fail, warn that a real run
        # would abort and return non-zero, matching the real run.
        # The check prints SCOPE_OK / SCOPE_FAIL / INDETERMINATE: an
        # absent manifest is determinable (incoming user only), while
        # a corrupt/unreadable one is INDETERMINATE — first retried
        # via sudo -n like the real writer/readers (a root-owned 0600
        # manifest must not skip the check for an unprivileged
        # preview), and if still indeterminate the check is skipped
        # here (the dry corrupt policy elsewhere warns only).
        if { [ -n "$user" ] || [ -f "$MANIFEST_FILE" ]; } && command -v python3 > /dev/null 2>&1; then
            local dry_snippet='
import fnmatch, json, pwd, re, sys, os
mp, target, refresh, rec_user = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4]
allowed_prefixes = tuple(sys.argv[5].split()) if len(sys.argv) > 5 else ()

def _is_glob_pattern(p):
    # Glob-ness is decided ONCE, at construction, for entries sourced
    # from the allowed-prefixes string (env/defaults): an entry
    # containing * ? [ there is an intended pattern. Prefixes
    # constructed from a pw_dir/fallback/root home are literals and
    # are stored with is_glob=False below, so a bracket in a real
    # home path (e.g. /tmp/al[ice]/home/alice/) is never fnmatched.
    return any(c in p for c in "*?[")

def _canonical_home_prefixes(user):
    # Single canonical home (mirrors the rollback scope check): the
    # pw_dir, realpathd, only when it really is this user home
    # (basename == user; for root only /root/ itself, never
    # /home/root/). Otherwise /home/<user>/ (/root/ for root).
    # Returns (prefix, is_glob) pairs: homes constructed here are
    # literals (is_glob=False, matched with plain startswith only,
    # never fnmatch, even if the path contains brackets).
    try:
        pw_dir = pwd.getpwnam(user).pw_dir
    except KeyError:
        pw_dir = None
    # realpath("") is the CWD, not "no home": an empty pw_dir must take
    # the fallback path, never widen scope to the CWD.
    pw_real = os.path.realpath(pw_dir) if pw_dir else None
    if pw_real and user == "root":
        # Root home is /root/ only (never /home/root/).
        return [("/root/", False)]
    if pw_real and os.path.basename(pw_real) == user:
        return [(pw_real.rstrip("/") + "/", False)]
    if user == "root":
        return [("/root/", False)]
    return [(os.path.realpath("/home/" + user).rstrip("/") + "/", False)]

def _in_named_user_home(path_real, user):
    for p, is_glob in _canonical_home_prefixes(user):
        if is_glob:
            if fnmatch.fnmatch(path_real, p) or fnmatch.fnmatch(path_real, p.rstrip("/") + "/*"):
                return True
        elif path_real.startswith(p):
            return True
    for p in allowed_prefixes:
        if p.endswith("/home/" + user + "/") or (user == "root" and p.endswith("/root/")):
            # Hatch entries keep the glob-ness of their allowed-prefixes
            # SOURCE entry (is_glob from p, never from the realpathd
            # prefix): a symlinked hatch whose real target contains
            # brackets is a literal prefix, and a glob hatch stays a
            # glob even if realpath resolves its brackets away.
            rp = os.path.realpath(p).rstrip("/") + "/"
            if _is_glob_pattern(p):
                if fnmatch.fnmatch(path_real, rp) or fnmatch.fnmatch(path_real, rp.rstrip("/") + "/*"):
                    return True
            elif path_real.startswith(rp):
                return True
    return False

def _scope_path(target):
    # Scope-validation path, parent-resolved for ALL targets: parent
    # components are fully resolved, the final component never is
    # (validated at its LINK location, not its target — a dangling
    # link to outside the home is a home-local entry rollback can
    # remove/restore as a link) — EXCEPT a final "." or "..", which
    # denotes a directory itself, not a link: it is fully resolved
    # by realpath so e.g. "/home/alice/.." scopes as "/home", never
    # as a fake child "/home/alice/.." passing the alice home
    # prefix. For
    # regular files this equals the full realpath (a bare filename
    # has dirname "" -> ".", so realpath(".") is the cwd);
    # target="/" scopes to "/" itself.
    s = target.rstrip("/") or "/"
    if s == "/":
        return "/"
    base = os.path.basename(s)
    if base in (".", ".."):
        return os.path.realpath(s)
    parent = os.path.dirname(s) or "."
    return os.path.join(os.path.realpath(parent), base)

existing_user = None
if os.path.exists(mp):
    try:
        with open(mp) as f:
            data = json.load(f)
        if not isinstance(data, dict) or not isinstance(data.get("records", []), list) or not isinstance(data.get("services", []), list) or not isinstance(data.get("groups", []), list):
            print("INDETERMINATE")
            sys.exit(0)
        # Corrupt-other validation mirroring the real writer: any
        # malformed records[].components/user or groups[].user
        # anywhere in the manifest is INDETERMINATE here (the real
        # run would abort corrupt), never SCOPE_FAIL — SCOPE_FAIL is
        # reserved for the target effective-user scope.
        for r in data.get("records", []):
            if isinstance(r, dict):
                if "components" in r:
                    comps = r["components"]
                    if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                        print("INDETERMINATE")
                        sys.exit(0)
                if "user" in r:
                    u = r["user"]
                    if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                        print("INDETERMINATE")
                        sys.exit(0)
        for g in data.get("groups", []):
            if isinstance(g, dict) and "user" in g:
                u = g["user"]
                if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                    print("INDETERMINATE")
                    sys.exit(0)
    except Exception:
        print("INDETERMINATE")
        sys.exit(0)
    for r in data.get("records", []):
        if isinstance(r, dict) and r.get("target") == target:
            existing_user = r.get("user") or None
            break
if existing_user is not None and (not isinstance(existing_user, str) or not re.fullmatch(r"[a-z_][a-z0-9_-]*", existing_user)):
    print("INDETERMINATE")
    sys.exit(0)
if refresh and rec_user:
    eff_user = rec_user
elif existing_user:
    eff_user = existing_user
else:
    eff_user = rec_user or None
if eff_user and not _in_named_user_home(_scope_path(target), eff_user):
    print("SCOPE_FAIL")
else:
    print("SCOPE_OK")
'
            local dry_out="" dry_retry=""
            dry_out="$(python3 -c "$dry_snippet" "$MANIFEST_FILE" "$target" "$refresh" "$user" "$allowed_prefixes" 2> /dev/null)" || true
            case "$dry_out" in
                SCOPE_OK | SCOPE_FAIL | INDETERMINATE) ;;
                *) dry_out="INDETERMINATE" ;;
            esac
            if [ "$dry_out" = "INDETERMINATE" ] && command -v sudo > /dev/null 2>&1; then
                dry_retry="$(sudo -n python3 -c "$dry_snippet" "$MANIFEST_FILE" "$target" "$refresh" "$user" "$allowed_prefixes" 2> /dev/null)" || true
                case "$dry_retry" in
                    SCOPE_OK | SCOPE_FAIL | INDETERMINATE) dry_out="$dry_retry" ;;
                    *) dry_out="INDETERMINATE" ;;
                esac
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
        fi
        log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing)"
        return 0
    fi

    sudo mkdir -p "$MANIFEST_DIR" || return 1
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # No skeleton manifest is tee-created here: the python writer
    # below defaults an absent manifest to an empty one in memory and
    # only dumps (atomically) after validation passes, so a scope or
    # corrupt-manifest failure on an absent manifest leaves no file
    # behind instead of an empty skeleton. The dry-run path above
    # likewise never creates the file.

    # Append entry using python with atomic file write
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    sudo python3 -c '
import fnmatch, json, pwd, re, sys, os
manifest_path = sys.argv[1]
target = sys.argv[2]
comp = sys.argv[3]
existing = sys.argv[4] == "1"
ts = sys.argv[5]
bp = sys.argv[6] if len(sys.argv) > 6 else ""
refresh = len(sys.argv) > 7 and sys.argv[7] == "1"
rec_user = sys.argv[8] if len(sys.argv) > 8 else ""
allowed_prefixes = tuple(sys.argv[9].split()) if len(sys.argv) > 9 else ()
if rec_user and not re.fullmatch(r"[a-z_][a-z0-9_-]*", rec_user):
    print(f"Error: invalid user {rec_user!r} for manifest record of {target}", file=sys.stderr)
    sys.exit(1)

def _is_glob_pattern(p):
    # Glob-ness is decided ONCE, at construction, for entries sourced
    # from the allowed-prefixes string (env/defaults): an entry
    # containing * ? [ there is an intended pattern. Prefixes
    # constructed from a pw_dir/fallback/root home are literals and
    # are stored with is_glob=False below, so a bracket in a real
    # home path (e.g. /tmp/al[ice]/home/alice/) is never fnmatched.
    return any(c in p for c in "*?[")

def _canonical_home_prefixes(user):
    # Single canonical home (mirrors the rollback scope check): the
    # pw_dir, realpathd, only when it really is this user home
    # (basename == user; for root only /root/ itself, never
    # /home/root/). Otherwise /home/<user>/ (/root/ for root).
    # Returns (prefix, is_glob) pairs: homes constructed here are
    # literals (is_glob=False, matched with plain startswith only,
    # never fnmatch, even if the path contains brackets).
    try:
        pw_dir = pwd.getpwnam(user).pw_dir
    except KeyError:
        pw_dir = None
    # realpath("") is the CWD, not "no home": an empty pw_dir must take
    # the fallback path, never widen scope to the CWD.
    pw_real = os.path.realpath(pw_dir) if pw_dir else None
    if pw_real and user == "root":
        # Root home is /root/ only (never /home/root/).
        return [("/root/", False)]
    if pw_real and os.path.basename(pw_real) == user:
        return [(pw_real.rstrip("/") + "/", False)]
    if user == "root":
        return [("/root/", False)]
    return [(os.path.realpath("/home/" + user).rstrip("/") + "/", False)]

def _in_named_user_home(path_real, user):
    for p, is_glob in _canonical_home_prefixes(user):
        if is_glob:
            if fnmatch.fnmatch(path_real, p) or fnmatch.fnmatch(path_real, p.rstrip("/") + "/*"):
                return True
        elif path_real.startswith(p):
            return True
    for p in allowed_prefixes:
        if p.endswith("/home/" + user + "/") or (user == "root" and p.endswith("/root/")):
            # Hatch entries keep the glob-ness of their allowed-prefixes
            # SOURCE entry (is_glob from p, never from the realpathd
            # prefix): a symlinked hatch whose real target contains
            # brackets is a literal prefix, and a glob hatch stays a
            # glob even if realpath resolves its brackets away.
            rp = os.path.realpath(p).rstrip("/") + "/"
            if _is_glob_pattern(p):
                if fnmatch.fnmatch(path_real, rp) or fnmatch.fnmatch(path_real, rp.rstrip("/") + "/*"):
                    return True
            elif path_real.startswith(rp):
                return True
    return False

def _scope_path(target):
    # Scope-validation path, parent-resolved for ALL targets: parent
    # components are fully resolved, the final component never is
    # (validated at its LINK location, not its target — a dangling
    # link to outside the home is a home-local entry rollback can
    # remove/restore as a link) — EXCEPT a final "." or "..", which
    # denotes a directory itself, not a link: it is fully resolved
    # by realpath so e.g. "/home/alice/.." scopes as "/home", never
    # as a fake child "/home/alice/.." passing the alice home
    # prefix. For
    # regular files this equals the full realpath (a bare filename
    # has dirname "" -> ".", so realpath(".") is the cwd);
    # target="/" scopes to "/" itself.
    s = target.rstrip("/") or "/"
    if s == "/":
        return "/"
    base = os.path.basename(s)
    if base in (".", ".."):
        return os.path.realpath(s)
    parent = os.path.dirname(s) or "."
    return os.path.join(os.path.realpath(parent), base)

data = {"version":"2.0","records":[],"services":[],"groups":[]}
if os.path.exists(manifest_path):
    try:
        with open(manifest_path, "r") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("top level is not a JSON object")
    except Exception as e:
        # Corrupt manifest: abort without touching the file (preserved
        # byte-for-byte) instead of silently replacing it with an empty
        # one, which would wipe every previously recorded backup and
        # re-record the current (already customized) file as "original".
        print(f"Error: corrupt install manifest {manifest_path}: {e}", file=sys.stderr)
        sys.exit(1)

data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
for key in ("records", "services", "groups"):
    if not isinstance(data[key], list):
        print(f"Error: corrupt install manifest {manifest_path}: \"{key}\" is not a list", file=sys.stderr)
        sys.exit(1)
for r in data["records"]:
    if isinstance(r, dict) and "components" in r:
        comps = r["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            print(f"Error: corrupt install manifest {manifest_path}: \"components\" is not a list of non-empty strings", file=sys.stderr)
            sys.exit(1)
    if isinstance(r, dict) and "user" in r:
        u = r["user"]
        if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
            print(f"Error: corrupt install manifest {manifest_path}: \"user\" is not a valid username", file=sys.stderr)
            sys.exit(1)
for g in data["groups"]:
    if isinstance(g, dict) and "user" in g:
        u = g["user"]
        if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
            print(f"Error: corrupt install manifest {manifest_path}: \"groups[].user\" is not a valid username", file=sys.stderr)
            sys.exit(1)
owners = []
existing_rec = None
for r in data["records"]:
    if not (isinstance(r, dict) and r.get("target") == target):
        continue
    if existing_rec is None:
        existing_rec = r
    comps = r.get("components")
    if comps:
        rec_owners = comps
    elif isinstance(r.get("component"), str) and r.get("component"):
        rec_owners = [r["component"]]
    else:
        rec_owners = []
    for owner in rec_owners:
        if owner not in owners:
            owners.append(owner)
# Effective-user scope validation (manifest loaded first, no write yet):
# force-refresh with a non-empty incoming user re-scopes to the
# incoming user; otherwise an existing record non-empty user wins
# (first-wins, so a differing incoming user is ignored with a warning
# below); otherwise the incoming user applies. A user-scoped record
# whose target is outside the EFFECTIVE user home could never roll
# back (permanently kept, rc=0), so refuse to record it at all instead
# of bricking the entry. Nothing has been written yet; the single
# dump below happens only after this passes.
existing_user = (existing_rec.get("user") or None) if existing_rec is not None else None
if refresh and rec_user:
    eff_user = rec_user
elif existing_user:
    eff_user = existing_user
else:
    eff_user = rec_user or None
if eff_user and not _in_named_user_home(_scope_path(target), eff_user):
    print(f"Error: target {target} is outside the home of user {eff_user!r}; refusing to record a user-scoped entry that rollback could never restore", file=sys.stderr)
    sys.exit(1)
if existing_rec is not None:
    if comp and comp not in owners:
        owners.append(comp)
    # Drop any duplicate records for the same target (legacy manifests
    # could carry them), keeping the first record and its position.
    deduped = []
    seen_target = False
    for r in data["records"]:
        if isinstance(r, dict) and r.get("target") == target:
            if seen_target:
                continue
            seen_target = True
        deduped.append(r)
    data["records"] = deduped
    existing_rec["components"] = owners
    existing_rec["component"] = owners[0] if owners else comp
    # Existing scope: "" reads as absent/system (see header).
    if refresh:
        existing_rec["was_existing"] = existing
        existing_rec["installed_at"] = ts
        existing_rec["backup_path"] = bp
        # A refresh without a user preserves an existing user scope;
        # only a non-empty user re-scopes the refreshed baseline.
        if rec_user:
            if existing_user and existing_user != rec_user:
                print(f"Warning: force refresh of {target} overwrites existing user scope {existing_user!r} with {rec_user!r}", file=sys.stderr)
            elif not existing_user:
                print(f"Warning: system record for {target} is being upgraded to user-scoped record for {rec_user!r}", file=sys.stderr)
            existing_rec["user"] = rec_user
    elif rec_user and not existing_user:
        # Upgrade a legacy system record to user-scoped.
        print(f"Warning: system record for {target} is being upgraded to user-scoped record for {rec_user!r}", file=sys.stderr)
        existing_rec["user"] = rec_user
    elif rec_user and existing_user and existing_user != rec_user:
        # An existing user field is first-wins like the baseline
        # backup fields; the incoming user is ignored.
        print(f"Warning: ignoring user {rec_user!r} for {target} because the existing record is already scoped to {existing_user!r} (first-wins)", file=sys.stderr)
else:
    new_rec = {
        "target": target,
        "component": comp,
        "components": [comp] if comp else [],
        "was_existing": existing,
        "installed_at": ts,
        "backup_path": bp
    }
    if rec_user:
        new_rec["user"] = rec_user
    data["records"].append(new_rec)

tmp_manifest = manifest_path + ".tmp"
with open(tmp_manifest, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp_manifest, manifest_path)
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "${backup_path:-}" "$refresh" "$user" "$allowed_prefixes" || return 1
}

rollback_component() {
    local target_comp="${1:-all}"
    log_section "Rolling Back / Uninstalling [$target_comp]"

    if [ ! -f "$MANIFEST_FILE" ]; then
        log_warn "No install manifest found at $MANIFEST_FILE. Nothing to rollback automatically."
        return 0
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Rollback would process records in $MANIFEST_FILE for component: $target_comp"
        # Dry-run policy (mirrors backup_file_manifest_aware): a corrupt
        # manifest warns loudly but neither aborts the preview nor mutates
        # anything; a real rollback would fail before touching any file.
        # Validation is scoped to this component, mirroring the real
        # rollback's attribution (not a wholesale mirror): structural
        # checks stay global (dict top level; records/services/groups
        # must be lists when present, missing keys default to empty),
        # while per-record "components"/"user" checks apply only to
        # records attributable to $target_comp — legacy "component"
        # match OR "components" contains $target_comp (shared records
        # included), and every record when $target_comp is "all" — so
        # another component's malformed record does not warn here.
        # groups[].user is not checked: the real file rollback never
        # consults groups. Reads via sudo -n like the real rollback,
        # so a root-owned 0600 manifest does not warn spuriously for
        # an unprivileged caller.
        if ! command -v python3 > /dev/null 2>&1; then
            log_warn "Dry-run rollback: python3 unavailable, cannot validate install manifest $MANIFEST_FILE; a real rollback would fail. Preview only, nothing mutated."
        elif ! sudo -n python3 -c '
import json, re, sys
target_comp = sys.argv[2] if len(sys.argv) > 2 else "all"
def attributable(r):
    if target_comp == "all":
        return True
    if not isinstance(r, dict):
        return False
    if r.get("component") == target_comp:
        return True
    comps = r.get("components")
    return isinstance(comps, list) and target_comp in comps
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    if not isinstance(d, dict):
        sys.exit(1)
    for key in ("records", "services", "groups"):
        if not isinstance(d.get(key, []), list):
            sys.exit(1)
    for r in d.get("records", []):
        if not attributable(r):
            continue
        if not isinstance(r, dict):
            sys.exit(1)
        if "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                sys.exit(1)
        if "user" in r:
            u = r["user"]
            if not isinstance(u, str) or (u and not re.fullmatch(r"[a-z_][a-z0-9_-]*", u)):
                sys.exit(1)
except Exception:
    sys.exit(1)
' "$MANIFEST_FILE" "$target_comp" 2> /dev/null; then
            log_warn "Dry-run rollback: install manifest $MANIFEST_FILE is corrupt or unreadable; a real rollback would fail without modifying any files. Fix or remove it manually."
        fi
        return 0
    fi

    if command -v python3 > /dev/null 2>&1; then
        local allowed_prefixes
        # /var/lib/alsa/ is alsactl persistent state (asound.state), a
        # component-managed file the audio installer snapshots (#48).
        allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/ /var/lib/alsa/}"
        local py_rc=0
        sudo python3 -c '
import json, os, pwd, re, sys, shutil, glob, fnmatch, tempfile

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
backup_base = sys.argv[3]
allowed_prefixes = tuple(sys.argv[4].split())

USER_RE = re.compile(r"[a-z_][a-z0-9_-]*")

def _is_glob_pattern(p):
    # Glob-ness is decided ONCE, at construction, for entries sourced
    # from the allowed-prefixes string (env/defaults): an entry
    # containing * ? [ there is an intended pattern. Prefixes
    # constructed from a pw_dir/fallback/root home are literals and
    # are stored with is_glob=False below, so a bracket in a real
    # home path (e.g. /tmp/al[ice]/home/alice/) is never fnmatched.
    return any(c in p for c in "*?[")

# (prefix, is_glob) pairs for system records; threaded through
# expected_prefixes so _prefix_contains never re-derives glob-ness
# from the string (which would misread literal brackets).
allowed_prefix_pairs = tuple((p, _is_glob_pattern(p)) for p in allowed_prefixes)

def in_scope(path):
    # Same (prefix, is_glob) matching as _matches_user_prefixes (and
    # the TOCTOU _prefix_contains recheck): literals are
    # startswith+boundary (the prefix root itself or beneath it;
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
            if not base or path == base or path.startswith(base + "/"):
                return True
    return False

def user_scope_prefixes(user):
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

def _target_scope_path(target):
    # Parent-resolved scope path: parent components fully resolved,
    # final component NEVER resolved (the link location if target
    # is a symlink) — EXCEPT a final "." or "..", which denotes a
    # directory itself, not a link: it is fully resolved by
    # realpath so e.g. "/home/alice/.." scopes as "/home", never as
    # a fake child "/home/alice/.." passing the alice home prefix
    # (and bypassing
    # PROTECTED_DIRS). A dangling/outside-pointing final symlink
    # inside the scope is therefore in scope and rollback can
    # restore/remove it as a link, while a parent component
    # resolving outside the scope still fails. For regular files
    # this equals the full realpath (a bare filename has dirname
    # "" -> ".", so realpath(".") is the cwd). target="/" -> "/".
    s = target.rstrip("/") or "/"
    if s == "/":
        return "/"
    base = os.path.basename(s)
    if base in (".", ".."):
        return os.path.realpath(s)
    parent = os.path.dirname(s) or "."
    return os.path.join(os.path.realpath(parent), base)

def _verify_parent_still_in_scope(target, expected_prefixes):
    # TOCTOU recheck: the realpathd parent of the target must still be
    # inside the scope established at record-validation time. A parent
    # component swapped for a symlink to outside the scope after that
    # check (the newly exploitable race in user-writable homes) makes
    # this raise instead of mutating the wrong place.
    # Rechecked immediately before each mutation class: the build
    # (temp creation in the parent), the swap (rename/replace into
    # place), removal of created files, disposal of the old directory
    # (trash rmtree), and the ownership chown — plus the gated
    # finally-cleanup (see restore_backup), which leaks its temp on a
    # failed recheck instead of deleting through a swapped parent.
    # Residual race, not overclaimed: each step is a multi-syscall
    # window, not one syscall — the build (mkstemp/copytree/copy2
    # writes followed by copystat), the directory chown walk (one
    # lchown per entry), the swap and the trash disposal each span
    # several syscalls after their recheck, so a swap landing between
    # a recheck and any later syscall in that window (including
    # copystat and each lchown-after-verify) can still redirect that
    # one syscall; lchown/copystat with follow_symlinks=False do not
    # follow a final symlink but do follow parent components.
    # The recorded backup_path has the same residual class: its
    # confinement is checked in the caller, then restore_backup
    # reads/copies from it — a type swap of backup_path itself in
    # that window (requiring write access to the backup base) can
    # still redirect the copy; see the confinement check below.
    # Closing that fully needs dirfd/openat-style traversal anchored
    # at a verified parent directory fd.
    if expected_prefixes is None:
        return
    # Parent-resolved (NOT dirname(realpath(target))): the final
    # component is never resolved, so a target that IS an
    # outside-pointing symlink does not fail here — only a parent
    # component swapped/resolving outside the scope does. Derived
    # from the scope path itself: dirname(_target_scope_path(t)) is
    # realpath(dirname(t)) for normal targets, while a final
    # "."/".." target yields the parent OF its realpath (e.g.
    # "/home/alice/.." -> parent "/"), which is correctly outside
    # the user scope instead of the fake child of the home.
    parent_now = os.path.dirname(_target_scope_path(target))
    if not _prefix_contains(parent_now, expected_prefixes):
        raise RuntimeError(f"target {target} parent {parent_now} is no longer within its expected scope (possible symlink swap); refusing to mutate")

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
    # Confinement is NOT by construction: the target suffix is
    # glob-escaped (metachars in a crafted target cannot widen the
    # pattern), but ".." segments in the target CAN make the pattern
    # match files outside the backup base — the pattern itself does
    # not confine anything. What confines the fallback is the
    # realpath filter below: every match is realpath-checked against
    # the realpathd backup base and a match escaping via ".." (or via
    # a symlink planted inside the base pointing out) is rejected
    # and skipped.
    if "backup_path" in rec and rec.get("backup_path"):
        recorded_backup = rec["backup_path"]
        return recorded_backup if os.path.lexists(recorded_backup) else None
    base_real = os.path.realpath(backup_base)
    pattern = os.path.join(backup_base, "*", glob.escape(target.lstrip("/")))
    # Strictly-under only (no match_real == base_real arm), matching
    # _backup_path_is_confined: a final-component symlink backup
    # pointing outside the base is intentionally rejected at THIS
    # glob-fallback site (strict realpath), even though restore
    # copies links as links -- posture consistency trade-off.
    # Relative dangling links and absolute links into the base CAN
    # pass this strict check (their realpath stays under the base),
    # as can relative internal symlinks; the fallback nevertheless
    # stays strict for ALL matches because a glob match carries no
    # recorded provenance tying it to the aware-writer cp -a link
    # copy. (The recorded-path confinement check in the caller
    # below instead confines a symlink backup by its
    # parent-resolved location, since the aware writer records
    # cp -a link copies there.)
    for match in sorted(glob.glob(pattern)):
        match_real = os.path.realpath(match)
        if match_real != base_real and match_real.startswith(base_real.rstrip("/") + "/"):
            return match
    return None

def restore_backup(original_backup, target, rec_user=None, expected_prefixes=None):
    # Atomic restore: build the restored content at a unique temp sibling
    # in the target parent directory, then rename it into place. Any
    # validation/copy failure removes only the temp and leaves the
    # current target untouched; the caller keeps the record for retry.
    # Validate the backup type (and, for dirs, every entry) BEFORE
    # building/swapping anything, so a bogus backup (e.g. a socket, or a
    # fifo/socket inside a directory backup that copytree would choke
    # or block on) fails this record without destroying the target.
    if not (os.path.islink(original_backup) or os.path.isdir(original_backup) or os.path.isfile(original_backup)):
        raise RuntimeError(f"backup {original_backup} is not a file, directory, or symlink")
    if os.path.isdir(original_backup) and not os.path.islink(original_backup):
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
    if parent:
        os.makedirs(parent, exist_ok=True)
    parent_dir = parent or "."
    backup_stat = os.lstat(original_backup)
    tmp = None
    trash = None
    try:
        # TOCTOU recheck immediately before the build (temp creation /
        # copytree in the parent): makedirs above took time, during
        # which a parent symlink could have been swapped.
        _verify_parent_still_in_scope(target, expected_prefixes)
        # Build the restored content beside the target.
        if os.path.islink(original_backup):
            # lexists/readlink (not exists) also recreates dangling symlinks.
            fd, tmp = tempfile.mkstemp(dir=parent_dir, prefix=".rollback-")
            os.close(fd)
            os.remove(tmp)
            os.symlink(os.readlink(original_backup), tmp)
        elif os.path.isdir(original_backup):
            tmp = tempfile.mkdtemp(dir=parent_dir, prefix=".rollback-")
            # symlinks=True: inner links (even broken ones) are recreated
            # as links instead of failing or being dereferenced.
            shutil.copytree(original_backup, tmp, symlinks=True, dirs_exist_ok=True)
        else:
            fd, tmp = tempfile.mkstemp(dir=parent_dir, prefix=".rollback-")
            os.close(fd)
            shutil.copy2(original_backup, tmp)
        # TOCTOU recheck immediately before copystat: the build above
        # (temp creation + copy writes) is a multi-syscall window
        # during which a parent symlink could have been swapped, and
        # copystat would then apply mode/times through the swapped
        # parent. The recheck narrows but does not close that window
        # (see _verify_parent_still_in_scope).
        _verify_parent_still_in_scope(target, expected_prefixes)
        # Preserve mode/times of the backup itself; best-effort for
        # symlinks on filesystems without lchmod.
        try:
            shutil.copystat(original_backup, tmp, follow_symlinks=False)
        except (NotImplementedError, OSError):
            pass
        # TOCTOU recheck immediately before the swap mutations
        # (rename/replace below): building the temp sibling took
        # time, during which a parent symlink could have been swapped.
        _verify_parent_still_in_scope(target, expected_prefixes)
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
            # TOCTOU recheck immediately before disposing of the old
            # dir: the new dir is already in place, but deleting the
            # trash through a parent swapped since the swap recheck
            # would delete outside the scope. A failure here raises
            # (per-record failure, record kept; the trash leaks rather
            # than being deleted through the swapped parent).
            _verify_parent_still_in_scope(target, expected_prefixes)
            shutil.rmtree(trash, ignore_errors=True)
            trash = None
        elif os.path.lexists(target):
            os.replace(tmp, target)
            tmp = None
        else:
            os.rename(tmp, target)
            tmp = None
    finally:
        if tmp is not None and os.path.lexists(tmp):
            # Gate the cleanup deletion on a passing parent recheck:
            # deleting the temp through a parent swapped out of scope
            # could remove an outside path that replaced the temp
            # location. On failure, warn and leak the temp instead;
            # raising makes this a per-record failure (record kept).
            # Capture the in-flight exception BEFORE the nested try:
            # inside the except block sys.exc_info() would report the
            # cleanup error and mask the original failure that brought
            # us into finally.
            _orig_type, _orig_value, _ = sys.exc_info()
            _orig_desc = f"{_orig_type.__name__}: {_orig_value}" if _orig_type is not None else "no active exception"
            try:
                _verify_parent_still_in_scope(target, expected_prefixes)
            except Exception as cleanup_err:
                print(f"Warning: leaking rollback temp {tmp} for {target}: parent scope recheck failed during cleanup ({cleanup_err}); original error: {_orig_desc}; refusing to delete through a possibly swapped parent", file=sys.stderr)
                raise RuntimeError(f"rollback temp cleanup for {target} failed: parent scope recheck failed during cleanup ({cleanup_err!r}); original error: {_orig_desc}; leaking temp {tmp}") from cleanup_err
            if os.path.isdir(tmp) and not os.path.islink(tmp):
                shutil.rmtree(tmp, ignore_errors=True)
            else:
                try:
                    os.remove(tmp)
                except OSError:
                    pass
    # Best-effort ownership: when running as root, restored paths are
    # newly created root-owned files; chown them back. Failures never
    # fail the restore, but they are never silent either. For a
    # user-scoped record the record owner is authoritative: a
    # non-root owner is resolved via pwd UNCONDITIONALLY (not only
    # when the backup happens to be root-owned, so a non-root
    # other-uid backup still lands with the right owner) and root
    # records chown to 0:0. System records (and unresolvable-user
    # records) keep the BACKUP owner per entry: the top level uses
    # the lstat owner of the backup itself, and every directory
    # entry is lchowned to the lstat owner of its counterpart in
    # the backup tree — never one homogenised uid/gid per tree.
    # Residual race (see _verify_parent_still_in_scope): rechecked
    # before build/swap/remove/trash/chown and gating finally-cleanup
    # (which may leak temps on a swap), but the build and the chown
    # walk are each multi-syscall windows (copy writes + copystat;
    # one lchown per walked entry), so a swap between a recheck and
    # any later syscall in the window can still redirect that one
    # syscall. The backup_path confinement->copy window is the same
    # residual class (a backup_path type swap there needs backup-base
    # write access). Full closure needs dirfd/openat-style traversal
    # anchored at a verified parent directory fd.
    if os.geteuid() == 0:
        # TOCTOU recheck immediately before the ownership chown (top
        # level and the directory walk below): a parent swapped after
        # the swap recheck must not let the chown hit outside paths.
        # A failure raises (per-record failure, record kept).
        _verify_parent_still_in_scope(target, expected_prefixes)
        uid, gid = backup_stat.st_uid, backup_stat.st_gid
        # Uniform-owner mode (root record -> 0:0; resolved non-root
        # record user -> the record uid/gid for every entry) versus
        # per-entry backup-owner mode for system records (the
        # default above): in per-entry mode each restored entry is
        # lchowned to the lstat owner of its backup counterpart, so a
        # mixed-owner backup tree is not homogenised.
        per_entry_backup_owner = True
        if rec_user == "root":
            uid, gid = 0, 0
            per_entry_backup_owner = False
        elif rec_user:
            try:
                pw = pwd.getpwnam(rec_user)
                uid, gid = pw.pw_uid, pw.pw_gid
                per_entry_backup_owner = False
            except KeyError:
                print(f"Warning: cannot resolve user {rec_user!r} for ownership of restored {target}; keeping backup owner {uid}:{gid}", file=sys.stderr)
        def _lchown_warn(path, owner=None):
            ouid, ogid = owner if owner is not None else (uid, gid)
            try:
                os.lchown(path, ouid, ogid)
            except OSError as e:
                print(f"Warning: could not chown restored {path} to {ouid}:{ogid}: {e}", file=sys.stderr)
        _lchown_warn(target)
        if os.path.isdir(target) and not os.path.islink(target):
            # Directory restore: chown the whole restored tree, not
            # just the top level. Never follow symlinks: lchown the
            # link itself (lstat on the backup counterpart, so a
            # dangling backup symlink still yields its link owner)
            # and skip its target contents (os.walk with
            # followlinks=False does not descend into linked dirs).
            def _on_walk_error(err):
                print(f"Warning: could not walk restored directory {err.filename or target}: {err}; skipping that subtree for ownership chown", file=sys.stderr)
            for root, dirs, files in os.walk(target, onerror=_on_walk_error):
                for entry in dirs + files:
                    entry_path = os.path.join(root, entry)
                    if per_entry_backup_owner:
                        rel = os.path.relpath(entry_path, target)
                        backup_entry = os.path.join(original_backup, rel)
                        try:
                            backup_entry_stat = os.lstat(backup_entry)
                        except FileNotFoundError:
                            print(f"Warning: backup counterpart missing for restored entry {entry_path} (backup entry {backup_entry} not found); skipping its chown", file=sys.stderr)
                            continue
                        except OSError as e:
                            print(f"Warning: could not lstat backup entry {backup_entry} for restored {entry_path}: {e}; skipping its chown", file=sys.stderr)
                            continue
                        _lchown_warn(entry_path, (backup_entry_stat.st_uid, backup_entry_stat.st_gid))
                    else:
                        _lchown_warn(entry_path)

if not os.path.exists(manifest_path):
    sys.exit(0)

# Corrupt manifest: abort loudly and preserve the file byte-for-byte
# (no tmp write / os.replace happens on this path).
try:
    with open(manifest_path, "r") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("top level is not a JSON object")
    if not isinstance(data.get("records", []), list):
        raise ValueError("\"records\" is not a list")
    if not isinstance(data.get("services", []), list):
        raise ValueError("\"services\" is not a list")
    if not isinstance(data.get("groups", []), list):
        raise ValueError("\"groups\" is not a list")
except Exception as e:
    print(f"Error reading manifest: {e}", file=sys.stderr)
    sys.exit(1)

# Restore systemd service states BEFORE touching files, so units are still
# present when systemctl disable/start is called. Per-entry isolation: a
# malformed record or a failed systemctl call for a unit that still exists
# keeps that service record and counts a failure (overall rc=1 below),
# while file records are still processed. A unit that no longer exists
# (systemctl cat fails) is dropped as before, failures logged.
data.setdefault("services", [])
services = data["services"]
restored_services = []
service_failures = 0
import subprocess
for svc in services:
    try:
        if not isinstance(svc, dict):
            raise ValueError(f"malformed service record (not an object): {svc!r}")
        if target_comp != "all" and svc.get("component") != target_comp:
            continue
        name = svc.get("name")
        if not isinstance(name, str) or not name:
            raise ValueError(f"malformed service record (name is not a non-empty string): {svc!r}")
        print(f"Restoring service state: {name}")
        unit_exists = subprocess.run(["systemctl", "cat", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        actions = [["enable" if svc.get("was_enabled") else "disable", name],
                   ["start" if svc.get("was_active") else "stop", name]]
        failed = False
        for action in actions:
            result = subprocess.run(["systemctl"] + action, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if result.returncode != 0:
                failed = True
                detail = (result.stderr or "").strip()
                print(f"  [FAILED] systemctl {action[0]} {name} failed (rc={result.returncode})" + (f": {detail}" if detail else ""), file=sys.stderr)
        if failed and unit_exists:
            service_failures += 1
            continue
        restored_services.append(svc)
    except Exception as e:
        print(f"  [FAILED] restoring service state failed: {e}", file=sys.stderr)
        service_failures += 1
data["services"] = [s for s in services if s not in restored_services]

records = data.get("records", [])
remaining_records = []
failures = 0
matched = 0
PROTECTED_DIRS = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root"}

def rec_owners(rec):
    # Owners are reference-counted in "components"; legacy records without
    # it (or with an empty list) read as [component]. Returns (owners,
    # malformed): malformed is True when "components" is present but is not
    # a list of non-empty strings, so ownership cannot be trusted.
    if "components" in rec:
        comps = rec["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            return None, True
        if comps:
            owners = []
            for c in comps:
                if c not in owners:
                    owners.append(c)
            return owners, False
    comp = rec.get("component")
    return ([comp] if isinstance(comp, str) and comp else []), False

for rec in records:
    if not isinstance(rec, dict):
        print(f"  [FAILED] malformed record (not an object): {rec!r}", file=sys.stderr)
        remaining_records.append(rec)
        failures += 1
        continue
    comp = rec.get("component", "")
    target = rec.get("target", "")
    was_existing = rec.get("was_existing", False)
    owners_list, owners_malformed = rec_owners(rec)

    if owners_malformed:
        # Ownership cannot be trusted from "components"; fall back to the
        # legacy component field only to decide whether this record belongs
        # to the requested rollback. A record we cannot attribute to this
        # component is preserved untouched (it surfaces on an "all"
        # rollback or when its legacy component rolls back); an attributed
        # one is an isolated failure -- kept for retry, siblings proceed.
        if target_comp == "all" or comp == target_comp:
            print(f"  [FAILED] malformed record (components is not a list of non-empty strings): {rec!r}", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
            matched += 1
        else:
            remaining_records.append(rec)
        continue

    if target_comp == "all":
        remaining_owners = []
    elif target_comp in owners_list:
        remaining_owners = [o for o in owners_list if o != target_comp]
    else:
        remaining_records.append(rec)
        continue
    matched += 1

    # Per-record isolation: type/scope validation and the restore itself
    # all run inside this try, so one malformed or failing record cannot
    # abort rollback of its siblings. Successes are persisted (dropped
    # from the manifest below, or — when other owners remain — kept with
    # the rolled-back component removed); failures keep their original
    # record (owners intact, so the same component can retry) and fail
    # the run overall.
    try:
        if not isinstance(target, str) or not target:
            raise ValueError(f"malformed record (target is not a non-empty string): {rec!r}")
        recorded_backup = rec.get("backup_path")
        if recorded_backup is not None and not isinstance(recorded_backup, str):
            raise ValueError(f"malformed record (backup_path is not a string): {rec!r}")
        rec_user = rec.get("user")
        if "user" in rec and rec_user != "" and (not isinstance(rec_user, str) or not USER_RE.fullmatch(rec_user)):
            raise ValueError(f"malformed record (user is not a valid username): {rec!r}")
        # "user": "" reads as absent/system (see the header contract).
        if rec_user == "":
            rec_user = None
        # Parent-resolved scope path (final component never
        # resolved): a target present as an outside-pointing
        # symlink is a link inside the scope, restorable as a link
        # or replaced as a link — never followed. Parent-symlink
        # escapes still resolve outside and are refused below.
        real = _target_scope_path(target)
        # Per-record scope: a user record is judged against its OWN
        # canonical user home; system records keep the allowed-prefix
        # logic. expected_prefixes threads that exact scope into
        # restore_backup for the TOCTOU parent recheck (and into the
        # remove/rmtree paths below).
        if rec_user:
            _lits, _hatches = user_scope_prefixes(rec_user)
            expected_prefixes = tuple(_lits) + tuple(_hatches)
            scoped = _matches_user_prefixes(real, _lits, _hatches)
        else:
            expected_prefixes = allowed_prefix_pairs
            scoped = in_scope(real)
        if real in PROTECTED_DIRS or not scoped:
            # Out-of-scope records stay wholly untouched (owners intact),
            # exactly like sole-owner records: no file mutation and no
            # manifest bookkeeping mutation, so a retry after fixing the
            # scope/manifest sees the record as it was.
            print(f"  [SKIPPED OUT-OF-SCOPE TARGET] {target}", file=sys.stderr)
            if rec_user:
                # Visibility for the shared-ownership design: a
                # user-scoped record skipped here is kept (rc stays
                # 0), but say so loudly naming target and user
                # instead of silently leaving the file in place.
                print(f"Warning: user-scoped record for target {target!r} (user {rec_user!r}) is out of scope; skipping rollback for it, record kept", file=sys.stderr)
            remaining_records.append(rec)
            continue
        print(f"Processing rollback for: {target} (component: {comp})")
        if remaining_owners:
            # Shared file with other owners remaining: release only this
            # component. The file (and its first-install baseline backup)
            # must stay in place for the remaining owners, so no filesystem
            # action happens here. Persist the record with the remaining
            # owners ("component" tracks the first remaining owner for
            # legacy readers).
            released = dict(rec)
            released["components"] = remaining_owners
            released["component"] = remaining_owners[0]
            remaining_records.append(released)
            remaining_str = ", ".join(remaining_owners)
            print(f"  [KEPT SHARED FILE] {target}: still owned by {remaining_str} after releasing {target_comp}; leaving file in place.")
            continue
        if was_existing and recorded_backup:
            # Backup-path confinement: a recorded backup_path must
            # stay under the configured backup base (backup_base is
            # $BACKUP_BASE_DIR from the bash caller, set from
            # CROS_ENABLEMENT_BACKUP_DIR in both production and the
            # test sandboxes, so it is reliably available here). An
            # escape is a per-record failure: warn, keep the
            # record, siblings proceed. Exception: a FINAL-component
            # symlink backup inside the base pointing outside is
            # confined by its parent-resolved location (restore
            # recreates the link, never reads through it); a
            # parent-symlink escape (a parent component of the
            # recorded path resolving outside) still fails. Records
            # with no recorded path use the glob fallback in
            # find_backup, which escapes the target suffix and
            # realpath-checks every match against backup_base
            # (skipping escapes). Residual: this check and the
            # later copy from backup_path are separate syscalls —
            # a backup_path type swap in between (requiring write
            # access to the backup base) is the same TOCTOU
            # residual class as the parent rechecks.
            _base_real = os.path.realpath(backup_base)
            # A recorded backup that IS a symlink (cp -a preserved
            # the original link) is confined by its LOCATION
            # (parent-resolved), not its target: restore copies
            # links as links and never reads the target content.
            # A dangling/absolute link to the original location
            # typically realpaths outside the base, while relative
            # dangling and absolute-into-base links can pass a
            # strict realpath check (their realpath stays under
            # the base) — either way the parent-resolved location
            # is what is confined here. Regular backup files keep
            # the strict full-realpath check.
            if os.path.islink(recorded_backup) and os.path.basename(recorded_backup.rstrip("/")) not in (".", "..", ""):
                _bp_real = os.path.join(os.path.realpath(os.path.dirname(recorded_backup)), os.path.basename(recorded_backup))
            else:
                _bp_real = os.path.realpath(recorded_backup)
            if _bp_real == _base_real or not _bp_real.startswith(_base_real.rstrip("/") + "/"):
                print(f"  [FAILED] {target}: recorded backup_path {recorded_backup} is outside backup base {backup_base}; keeping record.", file=sys.stderr)
                remaining_records.append(rec)
                failures += 1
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
            restore_backup(original_backup, target, rec_user if isinstance(rec_user, str) else None, expected_prefixes)
            continue
        if not was_existing:
            # TOCTOU recheck immediately before the removal mutation.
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
            restore_backup(original_backup, target, rec_user if isinstance(rec_user, str) else None, expected_prefixes)
        else:
            print(f"  [FAILED] {target} existed prior to install but no backup was found; leaving intact and keeping record.", file=sys.stderr)
            remaining_records.append(rec)
            failures += 1
    except Exception as e:
        print(f"  [FAILED] rollback of {target} failed: {e}", file=sys.stderr)
        remaining_records.append(rec)
        failures += 1

if matched == 0:
    print(f"Warning: no manifest records matched component {target_comp}; nothing to rollback.", file=sys.stderr)

# Persist successes even when some records failed: remaining_records holds
# only other-component, out-of-scope, and failed records, plus shared
# records whose remaining owners still need the file (with the rolled-back
# component removed from their owners list).
tmp_manifest = manifest_path + ".tmp"
data["records"] = remaining_records
with open(tmp_manifest, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp_manifest, manifest_path)

total_failures = failures + service_failures
if total_failures:
    print(f"Error: rollback failed for {total_failures} record(s) ({failures} file, {service_failures} service); their manifest records were kept for retry.", file=sys.stderr)
    sys.exit(1)
' "$MANIFEST_FILE" "$target_comp" "$BACKUP_BASE_DIR" "$allowed_prefixes" || py_rc=$?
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
