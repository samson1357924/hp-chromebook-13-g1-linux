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

# Single source for the shared-file target paths (reference-counted across
# installer components, see backup_file_manifest_aware), exported for the
# installer scripts that consume them (installer adoption lands in
# Phase 2). Precedence: a non-empty preset canonical var wins, then the
# CROS_ENABLEMENT_* env test seam (following BACKUP_BASE_DIR/MANIFEST_DIR
# above, so tests can point installers at sandbox paths without editing
# production paths), then the production default. Canonical-first also
# means a child process inheriting the export keeps the parent's value
# on re-source instead of re-deriving it from a differing CROS_* var.
export CHELL_SHARED_WP_SUSPEND_TARGET="${CHELL_SHARED_WP_SUSPEND_TARGET:-${CROS_ENABLEMENT_WP_SUSPEND_TARGET:-/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf}}"
export CHELL_SHARED_MODPROBE_TARGET="${CHELL_SHARED_MODPROBE_TARGET:-${CROS_ENABLEMENT_MODPROBE_TARGET:-/etc/modprobe.d/99-hp-chell-power.conf}}"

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
import json, sys, os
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
        # A non-object record anywhere makes the manifest structure
        # untrustworthy, so it is corrupt for every query. "components"
        # shape is validated only for the queried target: malformed
        # owners of an unrelated record must not abort work on this target.
        if not isinstance(r, dict):
            raise ValueError("\"records\" entry is not a JSON object")
        if r.get("target") == t and "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                raise ValueError("\"components\" is not a list of non-empty strings")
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

backup_file_manifest_aware() {
    # $1=target $2=component [$3=force refresh: 1 backs up even if tracked]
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
    # with the first owner for downgrade/mixed-version readers. That field
    # only prevents misparsing by older readers; it does NOT make a
    # first-owner rollback by old code safe (old code reads only the first
    # owner and would remove/restore a shared file other owners still
    # need). Run a full uninstall with new code before downgrading; see
    # the downgrade section in docs/UNINSTALL.md.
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
        log_info "Reinstall: keeping original backup for $target"
        # Co-owner registration only: manifest_add_entry merge semantics
        # append $component (idempotently) without touching the baseline
        # backup, was_existing, or installed_at. No re-backup happens here,
        # so the first-install baseline survives. In dry-run
        # manifest_add_entry is a no-op preview and nothing is persisted.
        if ! manifest_add_entry "$target" "$component" "$existed" ""; then
            log_error "Failed to record component '$component' as co-owner of $target in install manifest; aborting."
            return 1
        fi
        return 0
    fi

    BACKUP_LAST_PATH=""
    backup_file "$target" || return 1
    # $force is forwarded so a refresh updates the baseline backup while
    # preserving any existing co-owners (see manifest_add_entry).
    if ! manifest_add_entry "$target" "$component" "$existed" "${BACKUP_LAST_PATH:-}" "$force"; then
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
    # Callers under set -e MUST capture the outcome (rc=0; register_dependency_if_tracked ... || rc=$?) and branch on $rc — a bare call aborts on the intentional rc=1 no-op, and `if !` loses the rc=1/rc=2 distinction.
    # Dry-run contract: traced through the primitives, manifest_has_target
    # still returns 2 for a corrupt manifest under DRY_RUN (it only
    # downgrades the log to a warning), while manifest_add_entry is a
    # no-op preview returning 0 before any python runs. So in DRY_RUN
    # this helper previews without mutating: tracked -> 0, untracked -> 1,
    # corrupt-for-target -> 2.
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
    # merge call with force/refresh=0 (the merge ignores the existed arg
    # when a record exists and refresh is 0, so "" is safe), but aware
    # re-checks tracked-ness — a TOCTOU fall-through to backup+new-record
    # if the record vanishes in between, and corruption appearing in the
    # window misreported as rc=3 — and logs a misleading "Reinstall:
    # keeping original backup" INFO that does not apply to this path.
    # Residual race: concurrent writers can still overwrite between read and os.replace (pre-existing; flock is a follow-up).
    local add_rc=0
    manifest_add_entry "$target" "$component" "" "" "0" "1" || add_rc=$?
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
        backup_file_manifest_aware "$dest" "$component" || backup_rc=1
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
import json, sys, os, tempfile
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
# Global records validation: unlike the Phase 1 scoped file writers
# (manifest_add_entry / manifest_has_target, which only validate
# "components" for their single file target), this writer has no
# single file target to scope to. Recording service state requires
# trustworthy ownership overall, so a non-object record or malformed
# "components" anywhere aborts byte-preserving (rc=1, before any
# write); retryable after the manifest is repaired manually.
for r in data["records"]:
    if not isinstance(r, dict):
        print(f"Error: corrupt install manifest {mp}: \"records\" entry is not a JSON object", file=sys.stderr)
        sys.exit(1)
    if "components" in r:
        comps = r["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            print(f"Error: corrupt install manifest {mp}: \"components\" is not a list of non-empty strings", file=sys.stderr)
            sys.exit(1)
if not any(isinstance(s, dict) and s.get("name") == name and s.get("component") == comp for s in data["services"]):
    data["services"].append({
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1"
    })
# Unique temp in the same directory: prevents concurrent writers
# clobbering each other fixed ".tmp" file. Stale-snapshot overwrite
# between read and os.replace remains (flock follow-up, see
# register_dependency_if_tracked). mkstemp creates mode 0600, so
# fchmod the temp to the existing manifest mode (0644 if absent)
# before replace: plain unprivileged readers must keep working.
tmp_dir = os.path.dirname(mp) or "."
fd, tmp = tempfile.mkstemp(dir=tmp_dir, prefix=".install-manifest-")
try:
    _mode = os.stat(mp).st_mode & 0o777
except OSError:
    _mode = 0o644
os.fchmod(fd, _mode)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, mp)
finally:
    if os.path.lexists(tmp):
        try:
            os.remove(tmp)
        except OSError:
            pass
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" || return 1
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
    local was_member="${4:-0}"
    if [ "$was_member" != "0" ] && [ "$was_member" != "1" ]; then
        id -nG "$2" 2> /dev/null | tr ' ' '\n' | grep -qx "$1" && was_member=1 || was_member=0
    fi
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c '
import json, sys, os, tempfile
mp, group, user, comp, member = sys.argv[1:6]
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
# Global records validation: unlike the Phase 1 scoped file writers
# (manifest_add_entry / manifest_has_target, which only validate
# "components" for their single file target), this writer has no
# single file target to scope to. Recording group state requires
# trustworthy ownership overall, so a non-object record or malformed
# "components" anywhere aborts byte-preserving (rc=1, before any
# write); retryable after the manifest is repaired manually.
for r in data["records"]:
    if not isinstance(r, dict):
        print(f"Error: corrupt install manifest {mp}: \"records\" entry is not a JSON object", file=sys.stderr)
        sys.exit(1)
    if "components" in r:
        comps = r["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            print(f"Error: corrupt install manifest {mp}: \"components\" is not a list of non-empty strings", file=sys.stderr)
            sys.exit(1)
if not any(isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp for g in data["groups"]):
    data["groups"].append({
        "group": group, "user": user, "component": comp,
        "was_member": member == "1"
    })
# Unique temp in the same directory: prevents concurrent writers
# clobbering each other fixed ".tmp" file. Stale-snapshot overwrite
# between read and os.replace remains (flock follow-up, see
# register_dependency_if_tracked). mkstemp creates mode 0600, so
# fchmod the temp to the existing manifest mode (0644 if absent)
# before replace: plain unprivileged readers must keep working.
tmp_dir = os.path.dirname(mp) or "."
fd, tmp = tempfile.mkstemp(dir=tmp_dir, prefix=".install-manifest-")
try:
    _mode = os.stat(mp).st_mode & 0o777
except OSError:
    _mode = 0o644
os.fchmod(fd, _mode)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, mp)
finally:
    if os.path.lexists(tmp):
        try:
            os.remove(tmp)
        except OSError:
            pass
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
import json, sys, os
mp, group, user, comp = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(1)
try:
    with open(mp) as f:
        d = json.load(f)
    groups = d.get("groups", [])
    if not isinstance(groups, list):
        raise ValueError("\"groups\" is not a list")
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
import json, sys, os, tempfile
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
except Exception as e:
    # Corrupt manifest: abort without touching the file (preserved
    # byte-for-byte); the group record is kept for a later retry.
    print(f"Error: corrupt install manifest {mp}: {e}", file=sys.stderr)
    sys.exit(1)
d.setdefault("groups", [])
d["groups"] = [g for g in d["groups"] if not (isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp)]
# Unique temp in the same directory: prevents concurrent writers
# clobbering each other fixed ".tmp" file. Stale-snapshot overwrite
# between read and os.replace remains (flock follow-up, see
# register_dependency_if_tracked). mkstemp creates mode 0600, so
# fchmod the temp to the existing manifest mode (0644 if absent)
# before replace: plain unprivileged readers must keep working.
tmp_dir = os.path.dirname(mp) or "."
fd, tmp = tempfile.mkstemp(dir=tmp_dir, prefix=".install-manifest-")
try:
    _mode = os.stat(mp).st_mode & 0o777
except OSError:
    _mode = 0o644
os.fchmod(fd, _mode)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(d, f, indent=2)
    os.replace(tmp, mp)
finally:
    if os.path.lexists(tmp):
        try:
            os.remove(tmp)
        except OSError:
            pass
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
            log_error "Failed to back up $target to $backup_path; refusing to overwrite the original without a backup."
            BACKUP_LAST_PATH=""
            return 1
        fi
        log_info "Backed up existing file: $target -> $backup_path"
        BACKUP_LAST_PATH="$backup_path"
    fi
}

manifest_add_entry() {
    # $1=target $2=component $3=was_existing $4=backup_path [$5=force refresh] [$6=require-existing]
    # With $6=1 the write only merges into an already-tracked record:
    # if no record for $1 exists when the python writer re-reads the
    # manifest it exits rc=3 before any manifest write (and this wrapper returns
    # 3), instead of creating a new record. Default $6=0 creates a
    # record as before. Other writer failures return 1 as before.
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
    local require_existing="${6:-0}"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing)"
        return 0
    fi

    sudo mkdir -p "$MANIFEST_DIR" || return 1
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Create empty json if not exists. With require-existing ($6=1) an
    # absent manifest must stay absent: the python writer builds the
    # empty default in memory and exits rc=3 before any write, so the
    # skeleton tee is skipped in that case.
    if [ "$require_existing" != "1" ] && [ ! -f "$MANIFEST_FILE" ]; then
        echo '{"version":"2.0","records":[],"services":[],"groups":[]}' | sudo tee "$MANIFEST_FILE" > /dev/null || return 1
    fi

    # Append entry using python with atomic file write
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    local py_rc=0
    sudo python3 -c '
import json, sys, os, tempfile
manifest_path = sys.argv[1]
target = sys.argv[2]
comp = sys.argv[3]
existing = sys.argv[4] == "1"
ts = sys.argv[5]
bp = sys.argv[6] if len(sys.argv) > 6 else ""
refresh = len(sys.argv) > 7 and sys.argv[7] == "1"
require_existing = len(sys.argv) > 8 and sys.argv[8] == "1"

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
    # A non-object record anywhere makes the manifest structure
    # untrustworthy, so abort byte-preserving. "components" shape is
    # validated only for the target being added: malformed owners of
    # an unrelated record must not block this write, and that record is
    # carried through (value-preserved) by the json.dump below.
    if not isinstance(r, dict):
        print(f"Error: corrupt install manifest {manifest_path}: \"records\" entry is not a JSON object", file=sys.stderr)
        sys.exit(1)
    if r.get("target") == target and "components" in r:
        comps = r["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            print(f"Error: corrupt install manifest {manifest_path}: \"components\" is not a list of non-empty strings", file=sys.stderr)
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
if require_existing and existing_rec is None:
    # Require-existing: the record vanished since the caller check.
    # Nothing has been written yet (the tmp write below is the only
    # write, and the validation loops above have already run), so exit
    # rc=3 byte-preserving instead of creating a new record.
    print(f"Error: cannot register co-owner for {target}: target is not tracked in install manifest {manifest_path} (require-existing); refusing to create a new record", file=sys.stderr)
    sys.exit(3)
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
    if refresh:
        existing_rec["was_existing"] = existing
        existing_rec["installed_at"] = ts
        existing_rec["backup_path"] = bp
else:
    data["records"].append({
        "target": target,
        "component": comp,
        "components": [comp] if comp else [],
        "was_existing": existing,
        "installed_at": ts,
        "backup_path": bp
    })

# Unique temp in the same directory: prevents concurrent writers
# clobbering each other fixed ".tmp" file. Stale-snapshot overwrite
# between read and os.replace remains (flock follow-up, see
# register_dependency_if_tracked). mkstemp creates mode 0600, so
# fchmod the temp to the existing manifest mode (0644 if absent)
# before replace: plain unprivileged readers must keep working.
tmp_dir = os.path.dirname(manifest_path) or "."
fd, tmp_manifest = tempfile.mkstemp(dir=tmp_dir, prefix=".install-manifest-")
try:
    _mode = os.stat(manifest_path).st_mode & 0o777
except OSError:
    _mode = 0o644
os.fchmod(fd, _mode)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp_manifest, manifest_path)
finally:
    if os.path.lexists(tmp_manifest):
        try:
            os.remove(tmp_manifest)
        except OSError:
            pass
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "${backup_path:-}" "$refresh" "$require_existing" || py_rc=$?
    # Propagate the writer's rc=3 (require-existing: record vanished)
    # distinctly; every other failure keeps the historical rc=1.
    if [ "$py_rc" -eq 3 ]; then
        return 3
    fi
    if [ "$py_rc" -ne 0 ]; then
        return 1
    fi
}

rollback_component() {
    local target_comp="${1:-all}"
    log_section "Rolling Back / Uninstalling [$target_comp]"

    if [ ! -f "$MANIFEST_FILE" ]; then
        log_warn "No install manifest found at $MANIFEST_FILE. Nothing to rollback automatically."
        return 0
    fi

    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Rollback would process records in $MANIFEST_FILE for component: $target_comp"
        # Dry-run policy (mirrors backup_file_manifest_aware): a corrupt
        # manifest warns loudly but neither aborts the preview nor mutates
        # anything. Structural validation mirrors the real rollback load
        # (dict top level; records/services/groups must be lists when
        # present, missing keys default to empty) and reads via sudo -n
        # so a root-owned 0600 manifest does not warn spuriously for an
        # unprivileged caller. The preview uses sudo -n (non-interactive)
        # unlike the real rollback's plain sudo: password-required sudo
        # therefore makes the preview warn (generic preview error) while
        # a real run could prompt and succeed -- an accepted preview
        # limitation, since a dry run must not block on a credential prompt.
        # Per-record outcomes
        # are classified below as in the real records loop, which runs
        # services first and isolates each record: structural corruption
        # fails before modifying anything, while malformed records are
        # previewed as attributed failures (partial rollback) or
        # unattributed kept-untouched notes, and shared records as kept
        # for other owners (including legacy materialized co-owners).
        # The preview itself never mutates anything.
        if ! command -v python3 > /dev/null 2>&1; then
            log_warn "Dry-run rollback: python3 unavailable, cannot validate install manifest $MANIFEST_FILE; a real rollback would fail. Preview only, nothing mutated."
        else
            local preview_rc=0
            sudo -n python3 -c '
import fnmatch, json, os, sys

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
shared_wp_target = sys.argv[3] if len(sys.argv) > 3 else ""
shared_modprobe_target = sys.argv[4] if len(sys.argv) > 4 else ""
allowed_prefixes = tuple(sys.argv[5].split()) if len(sys.argv) > 5 else ()

# Structural load validation only: exit 2 is reported by the caller as
# fatal (a real rollback fails before modifying any files). Any other
# preview failure exits nonzero but not 2, so the caller can warn
# generically instead of claiming structural corruption.
try:
    with open(manifest_path) as f:
        d = json.load(f)
except Exception:
    sys.exit(2)
if not isinstance(d, dict):
    sys.exit(2)
for key in ("records", "services", "groups"):
    if not isinstance(d.get(key, []), list):
        sys.exit(2)

def in_scope(path):
    return any(path.startswith(p) or fnmatch.fnmatch(path, p) for p in allowed_prefixes)

# Keep in sync with the real rollback copies of entry_owners/counterpart_evidence/rec_owners below.
def entry_owners(entry):
    if not isinstance(entry, dict):
        return []
    comps = entry.get("components")
    if isinstance(comps, list) and comps and all(isinstance(c, str) and c for c in comps):
        owners = []
        for c in comps:
            if c not in owners:
                owners.append(c)
        return owners
    comp = entry.get("component")
    return [comp] if isinstance(comp, str) and comp else []

evidence_records = list(d.get("records", []))
evidence_services = list(d.get("services", []))
evidence_groups = list(d.get("groups", []))

def counterpart_evidence(counterpart, exclude_rec, requesting_component):
    for entry in evidence_records:
        if entry is exclude_rec:
            continue
        if counterpart in entry_owners(entry):
            entry_target = entry.get("target")
            return f"record {entry_target!r} owned by {counterpart}"
    for entry in evidence_services:
        if entry is exclude_rec:
            continue
        if isinstance(entry, dict) and entry.get("component") == requesting_component:
            continue
        if counterpart in entry_owners(entry):
            service_name = entry.get("name")
            return f"service {service_name!r} owned by {counterpart}"
    for entry in evidence_groups:
        if entry is exclude_rec:
            continue
        if counterpart in entry_owners(entry):
            group_name = entry.get("group")
            group_user = entry.get("user")
            return f"group {group_name!r} user {group_user!r} owned by {counterpart}"
    return None

SHARED_TARGET_PAIRS = {}
if shared_wp_target:
    SHARED_TARGET_PAIRS[shared_wp_target] = ("audio", "power")
if shared_modprobe_target:
    SHARED_TARGET_PAIRS[shared_modprobe_target] = ("power", "graphics")

def rec_owners(rec):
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

def type_problem(rec, target):
    if not isinstance(target, str) or not target:
        return "target is not a non-empty string"
    recorded_backup = rec.get("backup_path")
    if recorded_backup is not None and not isinstance(recorded_backup, str):
        return "backup_path is not a string"
    return None

# Duplicate-target grouping: keep in sync with the real rollback
# grouping below. Well-formed means dict with a non-empty string
# target, valid "components" when present, and backup_path absent,
# None, or a string. The evidence snapshot above holds the originals
# (merged copies never `is` a snapshot entry), so duplicate-evidence
# semantics mirror the real side exactly. Shared-target residual,
# mirroring the real grouping comment: a rollback by a non-first
# legacy owner is unattributed (the merged record reads as the first
# owner only, no materialization), so it keeps the record untouched.
def _grouping_owners(entry):
    comps = entry.get("components")
    if isinstance(comps, list) and comps:
        owners = []
        for c in comps:
            if c not in owners:
                owners.append(c)
        return owners
    comp = entry.get("component")
    return [comp] if isinstance(comp, str) and comp else []

def _well_formed_for_grouping(entry):
    if not isinstance(entry, dict):
        return False
    if not isinstance(entry.get("target"), str) or not entry.get("target"):
        return False
    if "components" in entry:
        comps = entry["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            return False
    _bp = entry.get("backup_path")
    if _bp is not None and not isinstance(_bp, str):
        return False
    return True

records = d.get("records", [])
_grouped_by_target = {}
for _entry in records:
    if isinstance(_entry, dict) and isinstance(_entry.get("target"), str) and _entry.get("target"):
        _grouped_by_target.setdefault(_entry["target"], []).append(_entry)
_merged_by_target = {}
for _tgt, _dupes in _grouped_by_target.items():
    if len(_dupes) < 2 or not all(_well_formed_for_grouping(_d) for _d in _dupes):
        continue
    _owners = []
    _all_legacy = True
    for _d in _dupes:
        if isinstance(_d.get("components"), list) and _d["components"]:
            _all_legacy = False
        for _o in _grouping_owners(_d):
            if _o not in _owners:
                _owners.append(_o)
    _merged = dict(_dupes[0])
    if _all_legacy and _tgt in SHARED_TARGET_PAIRS:
        _merged.pop("components", None)
        if not (isinstance(_merged.get("component"), str) and _merged.get("component")) and _owners:
            _merged["component"] = _owners[0]
    else:
        _merged["components"] = list(_owners)
        if _owners:
            _merged["component"] = _owners[0]
    _merged_by_target[_tgt] = _merged
if _merged_by_target:
    _grouped_records = []
    _seen_targets = set()
    for _entry in records:
        _tgt = _entry.get("target") if isinstance(_entry, dict) else None
        if isinstance(_tgt, str) and _tgt in _merged_by_target:
            if _tgt in _seen_targets:
                continue
            _seen_targets.add(_tgt)
            _grouped_records.append(_merged_by_target[_tgt])
        else:
            _grouped_records.append(_entry)
    records = _grouped_records

PROTECTED_DIRS = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root"}

if any(not isinstance(svc, dict) for svc in d.get("services", [])):
    print("Dry-run rollback preview: malformed service entry (not an object) would fail a real rollback (service failure counted, malformed service record kept); valid services and sibling records may still be processed and persisted (partial rollback).")

for rec in records:
    owners_list = []
    owners_malformed = False
    comp = ""
    try:
        if not isinstance(rec, dict):
            print(f"Dry-run rollback preview: malformed record (not an object) {rec!r} would fail a real rollback for every component and be kept; services may already have been restored before the failure and valid sibling records may still be processed and persisted (partial rollback).")
            continue
        comp = rec.get("component", "")
        target = rec.get("target", "")
        owners_list, owners_malformed = rec_owners(rec)
        if owners_malformed:
            if target_comp == "all" or comp == target_comp:
                print(f"Dry-run rollback preview: malformed record {rec!r} (components is not a list of non-empty strings) attributed to {target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
            else:
                print(f"Dry-run rollback preview: malformed record {rec!r} (components is not a list of non-empty strings) is not attributed to {target_comp}: a real rollback would keep it untouched and it would not fail the {target_comp} rollback.")
            continue
        materialized_counterpart = None
        materialized_evidence = None
        if target_comp != "all" and isinstance(target, str) and target in SHARED_TARGET_PAIRS and ("components" not in rec or rec.get("components") == []):
            pair = SHARED_TARGET_PAIRS[target]
            legacy_owner = comp if isinstance(comp, str) and comp else None
            if legacy_owner in pair and target_comp == legacy_owner:
                counterpart = pair[1] if legacy_owner == pair[0] else pair[0]
                evidence = counterpart_evidence(counterpart, rec, target_comp)
                if evidence is not None:
                    materialized_counterpart = counterpart
                    materialized_evidence = evidence
                    owners_list = [legacy_owner, counterpart]
        problem = type_problem(rec, target)
        if target_comp == "all":
            remaining_owners = []
        elif target_comp in owners_list:
            remaining_owners = [o for o in owners_list if o != target_comp]
        else:
            if problem is not None:
                print(f"Dry-run rollback preview: malformed record {rec!r} ({problem}) is not attributed to {target_comp}: a real rollback would keep it untouched and it would not fail the {target_comp} rollback.")
            continue
        if problem is not None:
            print(f"Dry-run rollback preview: malformed record {rec!r} ({problem}) attributed to {target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
            continue
        real = os.path.realpath(target)
        if real in PROTECTED_DIRS or not in_scope(real):
            print(f"Dry-run rollback preview: record {target} would be skipped as out-of-scope and kept untouched.")
            continue
        if materialized_counterpart is not None:
            print(f"Dry-run rollback preview: legacy shared record {target} would be KEPT via materialized co-owner {materialized_counterpart} (evidence: {materialized_evidence}); a real rollback would release {target_comp} without touching the file.")
            continue
        if remaining_owners:
            remaining_str = ", ".join(remaining_owners)
            print(f"Dry-run rollback preview: shared record {target} would be KEPT for other owners ({remaining_str}) after releasing {target_comp}; the file would be left in place.")
    except Exception as e:
        # Per-record isolation: the handler prints only {rec!r} (repr
        # escapes NUL/lone surrogates) and the exception type name --
        # never str(e) or a raw target, both of which may themselves be
        # unencodable (e.g. a lone-surrogate target). No stdout
        # reconfigure: strict encoding mirrors the real rollback, whose
        # per-record try catches the same print/realpath failures.
        problem = f"unpreviewable record ({type(e).__name__})"
        safe_target_comp = target_comp.encode("ascii", "backslashreplace").decode("ascii") if isinstance(target_comp, str) else repr(target_comp)
        attributed = (
            target_comp == "all"
            or not isinstance(rec, dict)
            or (owners_malformed and comp == target_comp)
            or (not owners_malformed and target_comp in owners_list)
        )
        if attributed:
            print(f"Dry-run rollback preview: malformed record {rec!r} ({problem}) attributed to {safe_target_comp}: a real rollback would fail this record and keep it; services may already have been restored before the failure and valid sibling records may still be restored/released and persisted (partial rollback).")
        else:
            print(f"Dry-run rollback preview: malformed record {rec!r} ({problem}) is not attributed to {safe_target_comp}: a real rollback would keep it untouched and it would not fail the {safe_target_comp} rollback.")
        continue
' "$MANIFEST_FILE" "$target_comp" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET" "$allowed_prefixes" 2> /dev/null || preview_rc=$?
            if [ "$preview_rc" -eq 2 ]; then
                log_warn "Dry-run rollback: install manifest $MANIFEST_FILE is corrupt or unreadable; a real rollback would fail before modifying any files. Fix or remove it manually."
            elif [ "$preview_rc" -ne 0 ]; then
                log_warn "Dry-run rollback preview could not complete (unexpected preview error); treat per-record outcomes as unknown and fix the manifest/preview issue."
            fi
        fi
        return 0
    fi

    if command -v python3 > /dev/null 2>&1; then
        local py_rc=0
        sudo python3 -c '
import json, os, sys, shutil, glob, fnmatch, tempfile

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
backup_base = sys.argv[3]
allowed_prefixes = tuple(sys.argv[4].split())
shared_wp_target = sys.argv[5] if len(sys.argv) > 5 else ""
shared_modprobe_target = sys.argv[6] if len(sys.argv) > 6 else ""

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
    if "backup_path" in rec and rec.get("backup_path"):
        recorded_backup = rec["backup_path"]
        return recorded_backup if os.path.lexists(recorded_backup) else None
    pattern = os.path.join(backup_base, "*", target.lstrip("/"))
    matches = sorted(glob.glob(pattern))
    return matches[0] if matches else None

def restore_backup(original_backup, target):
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
    if parent:
        os.makedirs(parent, exist_ok=True)
    parent_dir = parent or "."
    backup_stat = os.lstat(original_backup)
    tmp = None
    trash = None
    try:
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
        # Preserve mode/times of the backup itself; best-effort for
        # symlinks on filesystems without lchmod.
        try:
            shutil.copystat(original_backup, tmp, follow_symlinks=False)
        except (NotImplementedError, OSError):
            pass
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
    finally:
        if tmp is not None and os.path.lexists(tmp):
            if os.path.isdir(tmp) and not os.path.islink(tmp):
                shutil.rmtree(tmp, ignore_errors=True)
            else:
                try:
                    os.remove(tmp)
                except OSError:
                    pass
    # Best-effort ownership: when running as root, restored paths are
    # newly created root-owned files; chown them back to the backup
    # owner. Failures (e.g. PermissionError) never fail the restore.
    if os.geteuid() == 0:
        try:
            os.lchown(target, backup_stat.st_uid, backup_stat.st_gid)
        except OSError:
            pass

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

# Known shared targets and their owner pairs (values threaded in from the
# exported CHELL_SHARED_* constants): the WirePlumber suspend drop-in is
# deployed by audio and power, the modprobe tuning file by power and
# graphics. Legacy (pre-shared-ownership) records for these targets carry
# a single "component" and no "components", even when both components
# deployed the file, so a passive upgrade plus a single-component rollback
# of the recorded owner would destructively remove a file the other
# component still needs. The lazy reconciliation below materializes the
# counterpart as co-owner only when the counterpart has other manifest
# evidence of being installed (see counterpart_evidence).
SHARED_TARGET_PAIRS = {}
if shared_wp_target:
    SHARED_TARGET_PAIRS[shared_wp_target] = ("audio", "power")
if shared_modprobe_target:
    SHARED_TARGET_PAIRS[shared_modprobe_target] = ("power", "graphics")

# Keep in sync with the dry-run preview copies of entry_owners/counterpart_evidence/rec_owners above.
def entry_owners(entry):
    # Owners of any manifest entry (record, service, or group): a
    # non-empty valid "components" list wins; otherwise (absent, empty,
    # or malformed "components") fall back to the legacy "component"
    # field when it is a non-empty string. Never raises on malformed
    # entries, so evidence attribution cannot crash rollback.
    if not isinstance(entry, dict):
        return []
    comps = entry.get("components")
    if isinstance(comps, list) and comps and all(isinstance(c, str) and c for c in comps):
        owners = []
        for c in comps:
            if c not in owners:
                owners.append(c)
        return owners
    comp = entry.get("component")
    return [comp] if isinstance(comp, str) and comp else []

# Snapshot the entry lists before the services-first pass below mutates
# data["services"], so evidence reflects the manifest as rollback found
# it. Counterpart services are not restored by this run (the requesting
# component is the legacy owner, not the counterpart), so their records
# remain in the snapshot either way.
evidence_records = list(data.get("records", []))
evidence_services = list(data.get("services", []))
evidence_groups = list(data.get("groups", []))

def counterpart_evidence(counterpart, exclude_rec, requesting_component):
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
        if counterpart in entry_owners(entry):
            entry_target = entry.get("target")
            return f"record {entry_target!r} owned by {counterpart}"
    for entry in evidence_services:
        if entry is exclude_rec:
            continue
        if isinstance(entry, dict) and entry.get("component") == requesting_component:
            continue
        if counterpart in entry_owners(entry):
            service_name = entry.get("name")
            return f"service {service_name!r} owned by {counterpart}"
    for entry in evidence_groups:
        if entry is exclude_rec:
            continue
        if counterpart in entry_owners(entry):
            group_name = entry.get("group")
            group_user = entry.get("user")
            return f"group {group_name!r} user {group_user!r} owned by {counterpart}"
    return None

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

# Duplicate-target grouping (well-formed sets only): collapse records
# sharing the same string target into a copy of the FIRST duplicate
# (its position and baseline was_existing/backup_path/installed_at),
# with owners unioned in encounter order. Keep in sync with the
# dry-run preview copy above. The evidence snapshot above
# stays as-found (merged records are copies), so counterpart evidence
# still sees the original duplicates. Sets involving any malformed
# record (non-dict, bad target, malformed "components", or backup_path
# present and neither None nor a string) are left ungrouped with the
# existing per-record semantics below -- residual: such duplicates can
# still be processed independently until repaired. The persist below
# writes this grouped list, so any rollback run that reaches persist
# collapses well-formed duplicates on disk (the writer-consistent
# canonical form, mirroring manifest_add_entry), even when rolling
# back an unrelated component. Legacy representation (no "components"
# key) is retained ONLY for all-legacy sets on a known shared target
# (SHARED_TARGET_PAIRS), where it is the Phase 3 materialization
# trigger below; residual for that shared case: a rollback by the
# non-first legacy owner is unattributed (the merged record reads as
# the first owner only, no materialization), so it keeps the record
# untouched -- file-safe. All-legacy non-shared sets use the union
# representation below instead, so no owner is lost.
def _grouping_owners(entry):
    comps = entry.get("components")
    if isinstance(comps, list) and comps:
        owners = []
        for c in comps:
            if c not in owners:
                owners.append(c)
        return owners
    comp = entry.get("component")
    return [comp] if isinstance(comp, str) and comp else []

def _well_formed_for_grouping(entry):
    if not isinstance(entry, dict):
        return False
    if not isinstance(entry.get("target"), str) or not entry.get("target"):
        return False
    if "components" in entry:
        comps = entry["components"]
        if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
            return False
    _bp = entry.get("backup_path")
    if _bp is not None and not isinstance(_bp, str):
        return False
    return True

_grouped_by_target = {}
for _entry in records:
    if isinstance(_entry, dict) and isinstance(_entry.get("target"), str) and _entry.get("target"):
        _grouped_by_target.setdefault(_entry["target"], []).append(_entry)
_merged_by_target = {}
for _tgt, _dupes in _grouped_by_target.items():
    if len(_dupes) < 2 or not all(_well_formed_for_grouping(_d) for _d in _dupes):
        continue
    _owners = []
    _all_legacy = True
    for _d in _dupes:
        if isinstance(_d.get("components"), list) and _d["components"]:
            _all_legacy = False
        for _o in _grouping_owners(_d):
            if _o not in _owners:
                _owners.append(_o)
    _merged = dict(_dupes[0])
    if _all_legacy and _tgt in SHARED_TARGET_PAIRS:
        # Legacy representation: no "components" key, so the Phase 3
        # materialization below can still apply on shared targets
        # (counterpart evidence includes the original duplicates).
        _merged.pop("components", None)
        if not (isinstance(_merged.get("component"), str) and _merged.get("component")) and _owners:
            _merged["component"] = _owners[0]
    else:
        _merged["components"] = list(_owners)
        if _owners:
            _merged["component"] = _owners[0]
    _merged_by_target[_tgt] = _merged
if _merged_by_target:
    _grouped_records = []
    _seen_targets = set()
    for _entry in records:
        _tgt = _entry.get("target") if isinstance(_entry, dict) else None
        if isinstance(_tgt, str) and _tgt in _merged_by_target:
            if _tgt in _seen_targets:
                continue
            _seen_targets.add(_tgt)
            _grouped_records.append(_merged_by_target[_tgt])
        else:
            _grouped_records.append(_entry)
    records = _grouped_records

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

    # Lazy reconciliation for legacy shared records: a known shared
    # target whose record is legacy ("components" absent or an empty
    # list -- per rec_owners the only shapes that read as the sole
    # legacy owner [component] without being malformed), rolled back
    # by that sole owner, would be destructively removed below.
    # Present non-list/falsy values (null, "", 0, false, {}) and any
    # other malformed "components" are NOT legacy: they keep the
    # isolated-failure behaviour below (owners_malformed) and never
    # materialize. If the counterpart component has other manifest
    # evidence of being installed, materialize it as co-owner first
    # so the existing release-self path below keeps the file and
    # persists the record with components=[counterpart]. New-format
    # records (non-empty "components", valid or malformed) never
    # materialize, and neither do "all" rollbacks, non-owner
    # rollbacks, or legacy records with no counterpart evidence.
    # This only adjusts the local owners list: rec itself (and its
    # baseline fields) is untouched until the release copy below, and
    # out-of-scope records still append the original rec further down.
    materialized_counterpart = None
    materialized_evidence = None
    if target_comp != "all" and isinstance(target, str) and target in SHARED_TARGET_PAIRS and ("components" not in rec or rec.get("components") == []):
        pair = SHARED_TARGET_PAIRS[target]
        legacy_owner = comp if isinstance(comp, str) and comp else None
        if legacy_owner in pair and target_comp == legacy_owner:
            counterpart = pair[1] if legacy_owner == pair[0] else pair[0]
            evidence = counterpart_evidence(counterpart, rec, target_comp)
            if evidence is not None:
                materialized_counterpart = counterpart
                materialized_evidence = evidence
                owners_list = [legacy_owner, counterpart]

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
        real = os.path.realpath(target)
        if real in PROTECTED_DIRS or not in_scope(real):
            # Out-of-scope records stay wholly untouched (owners intact),
            # exactly like sole-owner records: no file mutation and no
            # manifest bookkeeping mutation, so a retry after fixing the
            # scope/manifest sees the record as it was.
            print(f"  [SKIPPED OUT-OF-SCOPE TARGET] {target}", file=sys.stderr)
            remaining_records.append(rec)
            continue
        # Name the requesting component, not the legacy first owner in
        # "component": for a shared record rolled back by a non-first
        # owner the latter misattributes the rollback. For "all" there
        # is no single requester, so keep the per-record component.
        display_comp = comp if target_comp == "all" else target_comp
        print(f"Processing rollback for: {target} (component: {display_comp})")
        if remaining_owners:
            # Shared file with other owners remaining: release only this
            # component. The file (and its first-install baseline backup)
            # must stay in place for the remaining owners, so no filesystem
            # action happens here. Persist the record with the remaining
            # owners ("component" tracks the first remaining owner for
            # legacy readers). That legacy field only prevents
            # misparsing by older readers; it does NOT make an old-code
            # first-owner rollback safe. See the downgrade section in
            # docs/UNINSTALL.md.
            if materialized_counterpart is not None:
                print(f"  [MATERIALIZED CO-OWNER] {target}: legacy record listed only {target_comp}; counterpart {materialized_counterpart} has other manifest evidence ({materialized_evidence}); treating {materialized_counterpart} as co-owner and releasing {target_comp} without touching the file. Re-run the {materialized_counterpart} installer to confirm ownership; a full uninstall needs no reconciliation.")
            released = dict(rec)
            released["components"] = remaining_owners
            released["component"] = remaining_owners[0]
            remaining_records.append(released)
            remaining_str = ", ".join(remaining_owners)
            print(f"  [KEPT SHARED FILE] {target}: still owned by {remaining_str} after releasing {target_comp}; leaving file in place.")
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

if matched == 0:
    print(f"Warning: no manifest records matched component {target_comp}; nothing to rollback.", file=sys.stderr)

# Persist successes even when some records failed: remaining_records holds
# only other-component, out-of-scope, and failed records, plus shared
# records whose remaining owners still need the file (with the rolled-back
# component removed from their owners list).
# Unique temp in the same directory: prevents concurrent writers
# clobbering each other fixed ".tmp" file. Stale-snapshot overwrite
# between read and os.replace remains (flock follow-up, see
# register_dependency_if_tracked). mkstemp creates mode 0600, so
# fchmod the temp to the existing manifest mode (0644 if absent)
# before replace: plain unprivileged readers must keep working.
data["records"] = remaining_records
tmp_dir = os.path.dirname(manifest_path) or "."
fd, tmp_manifest = tempfile.mkstemp(dir=tmp_dir, prefix=".install-manifest-")
try:
    _mode = os.stat(manifest_path).st_mode & 0o777
except OSError:
    _mode = 0o644
os.fchmod(fd, _mode)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp_manifest, manifest_path)
finally:
    if os.path.lexists(tmp_manifest):
        try:
            os.remove(tmp_manifest)
        except OSError:
            pass

total_failures = failures + service_failures
if total_failures:
    print(f"Error: rollback failed for {total_failures} record(s) ({failures} file, {service_failures} service); their manifest records were kept for retry.", file=sys.stderr)
    sys.exit(1)
' "$MANIFEST_FILE" "$target_comp" "$BACKUP_BASE_DIR" "$allowed_prefixes" "$CHELL_SHARED_WP_SUSPEND_TARGET" "$CHELL_SHARED_MODPROBE_TARGET" || py_rc=$?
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
