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

manifest_has_target() {
    # $1=target; returns 0 if already tracked in the manifest, 1 if not
    # tracked (or no manifest exists yet), 2 if the manifest exists but
    # is corrupt/unreadable. Corrupt manifests are fail-closed (M1): the
    # original bytes are preserved, a diagnostic copy is written next to
    # the manifest when writable, and the failure is reported on stderr.
    [ -f "$MANIFEST_FILE" ] || return 1
    local rc=0
    python3 -c '
import datetime, json, os, shutil, sys
mp, t = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    sys.exit(1)
def fail(err):
    diag = ""
    try:
        diag = mp + ".corrupt." + datetime.datetime.now().strftime("%Y%m%d%H%M%S%f")
        shutil.copyfile(mp, diag)
    except Exception:
        diag = ""
    suffix = "; diagnostic copy written to " + diag if diag else "; no diagnostic copy could be written"
    print("ERROR: install manifest " + mp + " is corrupt/unreadable (" + str(err) + "); refusing to rely on it and preserving its original bytes" + suffix + ".", file=sys.stderr)
    sys.exit(2)
try:
    with open(mp, encoding="utf-8") as f:
        d = json.load(f)
except Exception as e:
    fail(e)
if not isinstance(d, dict) or not isinstance(d.get("records", []), list):
    fail("manifest is not a JSON object with a records list")
records = d.get("records", [])
sys.exit(0 if any(isinstance(r, dict) and r.get("target") == t for r in records) else 1)
' "$MANIFEST_FILE" "$1" || rc=$?
    return "$rc"
}

backup_file_manifest_aware() {
    # $1=target $2=component [$3=force refresh: 1 backs up even if tracked]
    # On re-install of an already-tracked target, keep the ORIGINAL backup
    # (first backup) instead of overwriting it with our custom version, so
    # rollback can always restore the pre-customization file. Force refresh is
    # used when the target has reverted to a package-provided file (e.g. after
    # an alsa-ucm-conf upgrade) so rollback restores the upgraded file.
    local target="$1" component="$2" force="${3:-0}"
    local existed=0
    if [ -e "$target" ] || [ -L "$target" ]; then
        existed=1
    fi

    if [ "$force" != "1" ]; then
        local has_rc=0
        manifest_has_target "$target" || has_rc=$?
        if [ "$has_rc" -eq 0 ]; then
            log_info "Reinstall: keeping original backup for $target"
            return 0
        fi
        if [ "$has_rc" -ne 1 ]; then
            # Corrupt manifest (rc 2): fail closed instead of recording
            # over it (M1). manifest_has_target already reported the
            # preserved original bytes and any diagnostic copy.
            log_error "Install manifest $MANIFEST_FILE is corrupt/unreadable; refusing to back up or record $target. Repair the manifest, then retry."
            return 1
        fi
    fi

    BACKUP_LAST_PATH=""
    backup_file "$target" || return 1
    manifest_add_entry "$target" "$component" "$existed" "${BACKUP_LAST_PATH:-}" || return 1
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
        if command -v meson > /dev/null 2>&1; then
            meson introspect --installed "$builddir" > "$plan" 2> /dev/null \
                || log_warn "meson introspect failed; install plan unavailable"
        else
            log_warn "No install plan and meson unavailable; rollback coverage for $component will be partial."
            return 0
        fi
    fi
    if [ ! -f "$plan" ]; then
        log_warn "No install plan for $builddir; rollback coverage for $component will be partial."
        return 0
    fi
    local dest
    local skip_prefixes
    skip_prefixes="${CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES:-/usr/libexec/installed-tests/ /usr/share/installed-tests/}"
    while IFS= read -r dest; do
        [ -z "$dest" ] && continue
        backup_file_manifest_aware "$dest" "$component" || return 1
    done < <(python3 -c '
import json, sys
plan = json.load(open(sys.argv[1]))
skip = tuple(sys.argv[2].split())
for dest in plan.values():
    if isinstance(dest, str) and not dest.startswith(skip):
        print(dest)
' "$plan" "$skip_prefixes")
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
    # m9: a unit that systemctl cannot cat has no recordable pre-install
    # state; failing loudly (here and at callers) beats silently skipping
    # the record rollback would need.
    if ! systemctl cat "$1" > /dev/null 2>&1; then
        log_warn "Could not read unit '$1' with systemctl cat; not recording its pre-install service state in $MANIFEST_FILE (rollback will not restore it)."
        return 1
    fi
    local enabled active unit_file_state=""
    if unit_file_state="$(systemctl is-enabled "$1" 2> /dev/null)"; then
        enabled=1
    else
        enabled=0
    fi
    systemctl is-active "$1" > /dev/null 2>&1 && active=1 || active=0
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c '
import datetime, json, os, shutil, sys
mp, name, comp, enabled, active, unit_file_state = sys.argv[1:7]
def fail(err):
    diag = ""
    try:
        diag = mp + ".corrupt." + datetime.datetime.now().strftime("%Y%m%d%H%M%S%f")
        shutil.copyfile(mp, diag)
    except Exception:
        diag = ""
    suffix = "; diagnostic copy written to " + diag if diag else "; no diagnostic copy could be written"
    print("ERROR: install manifest " + mp + " is corrupt/unreadable (" + str(err) + "); refusing to modify it and preserving its original bytes" + suffix + ".", file=sys.stderr)
    sys.exit(1)
data = {"version":"2.0","records":[],"services":[],"groups":[]}
if os.path.exists(mp):
    try:
        with open(mp, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        fail(e)
    if not isinstance(data, dict):
        fail("manifest is not a JSON object")
    for key in ("records", "services", "groups"):
        if not isinstance(data.get(key, []), list):
            fail("manifest " + key + " is not a list")
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
if not any(isinstance(s, dict) and s.get("name") == name and s.get("component") == comp for s in data["services"]):
    service = {
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1"
    }
    if comp == "ec" and name == "c640-battery-limit.service" and unit_file_state:
        service["unit_file_state"] = unit_file_state
    data["services"].append(service)
tmp = mp + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, mp)
try:
    dir_fd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)
except OSError:
    pass
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" "$unit_file_state"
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
import datetime, json, os, shutil, sys
mp, group, user, comp, member = sys.argv[1:6]
def fail(err):
    diag = ""
    try:
        diag = mp + ".corrupt." + datetime.datetime.now().strftime("%Y%m%d%H%M%S%f")
        shutil.copyfile(mp, diag)
    except Exception:
        diag = ""
    suffix = "; diagnostic copy written to " + diag if diag else "; no diagnostic copy could be written"
    print("ERROR: install manifest " + mp + " is corrupt/unreadable (" + str(err) + "); refusing to modify it and preserving its original bytes" + suffix + ".", file=sys.stderr)
    sys.exit(1)
data = {"version":"2.0","records":[],"services":[],"groups":[]}
if os.path.exists(mp):
    try:
        with open(mp, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        fail(e)
    if not isinstance(data, dict):
        fail("manifest is not a JSON object")
    for key in ("records", "services", "groups"):
        if not isinstance(data.get(key, []), list):
            fail("manifest " + key + " is not a list")
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
if not any(isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp for g in data["groups"]):
    data["groups"].append({
        "group": group, "user": user, "component": comp,
        "was_member": member == "1"
    })
tmp = mp + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, mp)
try:
    dir_fd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)
except OSError:
    pass
' "$MANIFEST_FILE" "$1" "$2" "$3" "$was_member"
}

remove_group_membership() {
    # $1=group $2=user $3=component [$4=strict: 1 propagates a gpasswd -d
    # failure as rc 1; default 0 keeps the historical rc 0 for other
    # callers] — call AFTER rollback_component (so udev rules are gone
    # and the reference check is accurate).
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would evaluate group membership removal: $2@$1"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    # Only remove membership if WE recorded adding it (user was not already
    # a member before our install).
    local ours
    ours=$(python3 -c '
import json, sys, os
mp, group, user, comp = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(1)
d = json.load(open(mp))
for g in d.get("groups", []):
    if g.get("group") == group and g.get("user") == user and g.get("component") == comp:
        sys.exit(0 if not g.get("was_member") else 1)
sys.exit(1)
' "$MANIFEST_FILE" "$1" "$2" "$3" 2> /dev/null) && ours="1" || ours="0"
    if [ "$ours" != "1" ]; then
        log_info "User '$2' was already in group '$1' before install; keeping membership."
        return 0
    fi
    # Keep membership if another udev rule (e.g. from another component
    # still installed) references the group.
    local udev_rules_dir="${CROS_ENABLEMENT_UDEV_RULES_DIR:-/etc/udev/rules.d}"
    if grep -rl "GROUP=\"$1\"" "$udev_rules_dir/" 2> /dev/null | grep -q .; then
        log_info "udev rules still reference group '$1'; keeping '$2' in it."
        return 0
    fi
    if sudo gpasswd -d "$2" "$1" 2> /dev/null; then
        log_info "Removed '$2' from group '$1'."
    else
        log_warn "Could not remove '$2' from group '$1'; keeping manifest record for retry."
        if [ "${4:-0}" = "1" ]; then
            return 1
        fi
        return 0
    fi
    sudo python3 -c '
import json, sys, os
mp, group, user, comp = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(0)
with open(mp, encoding="utf-8") as f:
    d = json.load(f)
d.setdefault("groups", [])
d["groups"] = [g for g in d["groups"] if not (isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp)]
tmp = mp + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, mp)
try:
    dir_fd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)
except OSError:
    pass
' "$MANIFEST_FILE" "$1" "$2" "$3"
}

manifest_pending_list() {
    # Print pending EC restoration modes ("battery fan daemon_reload"
    # subset, space-separated). Missing manifest/marker prints nothing
    # and succeeds; an unreadable/corrupt manifest or marker fails.
    [ -f "$MANIFEST_FILE" ] || return 0
    python3 -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
pending = data.get("pending_ec_restoration")
if pending is None:
    sys.exit(0)
if not isinstance(pending, dict):
    sys.exit(1)
print(" ".join(m for m in ("battery", "fan", "daemon_reload") if pending.get(m)))
' "$MANIFEST_FILE"
}

manifest_pending_set() {
    # $1=battery $2=fan $3=daemon_reload (0/1) — replace the pending-state
    # marker with exactly the true modes, removing the key when none
    # remain. Loaded manifest data is rewritten with all other top-level
    # keys preserved; a corrupt manifest fails without modification.
    sudo mkdir -p "$MANIFEST_DIR" || return 1
    sudo python3 -c '
import json, os, sys
mp = sys.argv[1]
data = {"version": "2.0", "records": [], "services": [], "groups": []}
if os.path.exists(mp):
    try:
        with open(mp, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        print("ERROR: install manifest " + mp + " is corrupt/unreadable (" + str(e) + "); refusing to modify it and preserving its original bytes.", file=sys.stderr)
        sys.exit(1)
if not isinstance(data, dict):
    print("ERROR: install manifest " + mp + " is not a JSON object; refusing to modify it and preserving its original bytes.", file=sys.stderr)
    sys.exit(1)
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
tmp = mp + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, mp)
try:
    dir_fd = os.open(os.path.dirname(mp) or ".", os.O_RDONLY)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)
except OSError:
    pass
' "$MANIFEST_FILE" "${1:-0}" "${2:-0}" "${3:-0}"
}

manifest_has_ec_records_or_services() {
    # Return 0 if any ec file/service record remains, 1 if none (or no
    # manifest), 2 if the manifest cannot be read.
    [ -f "$MANIFEST_FILE" ] || return 1
    python3 -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
records = data.get("records", [])
services = data.get("services", [])
if not isinstance(records, list) or not isinstance(services, list):
    sys.exit(2)
found = any(isinstance(r, dict) and r.get("component") == "ec" for r in records)
found = found or any(isinstance(s, dict) and s.get("component") == "ec" for s in services)
sys.exit(0 if found else 1)
' "$MANIFEST_FILE"
}

manifest_ec_ownership() {
    # Print "<svc_owned> <util_owned>" (each 0/1) for the EC battery
    # service and the installed c640-ec-control utility, determined
    # from the manifest BEFORE any mutation:
    #   svc_owned: an ec service record for c640-battery-limit.service,
    #     an ec file record whose target ends with
    #     /c640-battery-limit.service (suffix match so
    #     sandbox-substituted targets count), or any pending
    #     EC restoration mode.
    #   util_owned: an ec file record whose target ends with
    #     /c640-ec-control, or a pending battery/fan mode.
    # Return codes: 0 = manifest readable (ownership flags may still
    # be 0 0 for a readable not-owned manifest), 1 = manifest missing,
    # 2 = manifest malformed/unreadable. On rc 1/2 both flags print 0:
    # ownership is unproven and callers must not mutate on it.
    if [ ! -f "$MANIFEST_FILE" ]; then
        printf '0 0\n'
        return 1
    fi
    python3 -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    print("0 0")
    sys.exit(2)
if not isinstance(data, dict):
    print("0 0")
    sys.exit(2)
records = data.get("records", [])
services = data.get("services", [])
if not isinstance(records, list) or not isinstance(services, list):
    print("0 0")
    sys.exit(2)
pending = data.get("pending_ec_restoration")
pending_any = False
pending_battery_fan = False
if pending is not None:
    if not isinstance(pending, dict):
        print("0 0")
        sys.exit(2)
    pending_any = any(pending.get(m) for m in ("battery", "fan", "daemon_reload"))
    pending_battery_fan = any(pending.get(m) for m in ("battery", "fan"))
def ec_target_endswith(suffix):
    return any(isinstance(r, dict) and r.get("component") == "ec"
               and isinstance(r.get("target"), str)
               and r["target"].endswith(suffix) for r in records)
svc_owned = pending_any or ec_target_endswith("/c640-battery-limit.service") or any(
    isinstance(s, dict) and s.get("component") == "ec"
    and s.get("name") == "c640-battery-limit.service" for s in services)
util_owned = pending_battery_fan or ec_target_endswith("/c640-ec-control")
print("%d %d" % (1 if svc_owned else 0, 1 if util_owned else 0))
sys.exit(0)
' "$MANIFEST_FILE"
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
        timestamp="$(date '+%Y%m%d_%H%M%S%N')" || return 1
        local backup_path="$BACKUP_BASE_DIR/$timestamp$target"
        # Every command here is guarded: backup_file is called in tested
        # contexts (`backup_file "$target" || return 1` in
        # backup_file_manifest_aware), which suppresses set -e inside
        # this body, so an unchecked mkdir/cp failure would otherwise
        # fall through to the success log and record a nonexistent
        # backup_path while callers overwrite the target.
        if ! sudo mkdir -p "$(dirname "$backup_path")"; then
            log_error "Failed to create backup directory for $target (at $backup_path); refusing to continue without a backup."
            return 1
        fi
        if ! sudo cp -a "$target" "$backup_path"; then
            sudo rm -f "$backup_path" 2> /dev/null || true
            log_error "Failed to back up $target to $backup_path; refusing to continue without a backup (the partial copy was removed)."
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

    sudo mkdir -p "$MANIFEST_DIR" || return 1
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Create empty json if not exists
    if [ ! -f "$MANIFEST_FILE" ]; then
        echo '{"version":"2.0","records":[],"services":[],"groups":[]}' | sudo tee "$MANIFEST_FILE" > /dev/null
    fi

    # Append entry using python with atomic file write
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    sudo python3 -c '
import datetime, json, os, shutil, sys
manifest_path = sys.argv[1]
target = sys.argv[2]
comp = sys.argv[3]
existing = sys.argv[4] == "1"
ts = sys.argv[5]
bp = sys.argv[6] if len(sys.argv) > 6 else ""

def fail(err):
    diag = ""
    try:
        diag = manifest_path + ".corrupt." + datetime.datetime.now().strftime("%Y%m%d%H%M%S%f")
        shutil.copyfile(manifest_path, diag)
    except Exception:
        diag = ""
    suffix = "; diagnostic copy written to " + diag if diag else "; no diagnostic copy could be written"
    print("ERROR: install manifest " + manifest_path + " is corrupt/unreadable (" + str(err) + "); refusing to modify it and preserving its original bytes" + suffix + ".", file=sys.stderr)
    sys.exit(1)

data = {"version":"2.0","records":[],"services":[],"groups":[]}
if os.path.exists(manifest_path):
    try:
        with open(manifest_path, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        fail(e)
    if not isinstance(data, dict):
        fail("manifest is not a JSON object")
    for key in ("records", "services", "groups"):
        if not isinstance(data.get(key, []), list):
            fail("manifest " + key + " is not a list")

data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
data["records"] = [r for r in data["records"] if not (isinstance(r, dict) and r.get("target") == target)]
data["records"].append({
    "target": target,
    "component": comp,
    "was_existing": existing,
    "installed_at": ts,
    "backup_path": bp
})

tmp_manifest = manifest_path + ".tmp"
with open(tmp_manifest, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.flush()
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
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "${backup_path:-}"
}

rollback_component() {
    local target_comp="${1:-all}"
    # The deferred-unit caller has already requested disable --now before rollback.
    local deferred_unit="${2:-}"
    log_section "Rolling Back / Uninstalling [$target_comp]"

    if [ ! -f "$MANIFEST_FILE" ]; then
        log_warn "No install manifest found at $MANIFEST_FILE. Nothing to rollback automatically."
        return 0
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Rollback would process records in $MANIFEST_FILE for component: $target_comp"
        return 0
    fi

    if command -v python3 > /dev/null 2>&1; then
        local allowed_prefixes
        allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
        local py_rc=0
        sudo python3 -c '
import json, os, sys, shutil, glob, fnmatch

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
backup_base = sys.argv[3]
allowed_prefixes = tuple(sys.argv[4].split())
deferred_unit = sys.argv[5]

def in_scope(path):
    # Literal prefix (system defaults like /etc/) or glob pattern (tests)
    return any(path.startswith(p) or fnmatch.fnmatch(path, p) for p in allowed_prefixes)

if not os.path.exists(manifest_path):
    sys.exit(0)

try:
    with open(manifest_path, "r") as f:
        data = json.load(f)
except Exception as e:
    print(f"Error reading manifest: {e}", file=sys.stderr)
    sys.exit(1)

# Restore systemd service states BEFORE touching files, so units are still
# present when systemctl disable/start is called.
data.setdefault("services", [])
services = data["services"]
restored_services = []
for svc in services:
    if target_comp != "all" and svc.get("component") != target_comp:
        continue
    name = svc.get("name")
    if not name:
        continue
    if deferred_unit and name == deferred_unit and svc.get("component") == target_comp:
        continue
    print(f"Restoring service state: {name}")
    import subprocess
    if svc.get("was_enabled"):
        subprocess.run(["systemctl", "enable", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        subprocess.run(["systemctl", "disable", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if svc.get("was_active"):
        subprocess.run(["systemctl", "start", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        subprocess.run(["systemctl", "stop", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    restored_services.append(svc)
data["services"] = [s for s in services if s not in restored_services]

records = data.get("records", [])
remaining_records = []
PROTECTED_DIRS = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root"}

for rec in records:
    comp = rec.get("component", "")
    target = rec.get("target", "")
    was_existing = rec.get("was_existing", False)
    
    if target_comp != "all" and comp != target_comp:
        remaining_records.append(rec)
        continue
    
    real = os.path.realpath(target) if target else ""
    if not target or real in PROTECTED_DIRS or not in_scope(real):
        print(f"  [SKIPPED OUT-OF-SCOPE TARGET] {target}", file=sys.stderr)
        remaining_records.append(rec)
        continue

    print(f"Processing rollback for: {target} (component: {comp})")
    if os.path.lexists(target) or (deferred_unit and was_existing):
        if not was_existing:
            if os.path.isdir(target) and not os.path.islink(target):
                shutil.rmtree(target, ignore_errors=True)
                print(f"  [REMOVED DIR] {target}")
            else:
                os.remove(target)
                print(f"  [REMOVED FILE] {target}")
        else:
            # Prefer the backup recorded at install time. This is the
            # package-upgrade-safe path: after an alsa-ucm-conf upgrade the
            # installer refreshes the record, and rollback restores the
            # upgraded file instead of the first-install original. Fall back to
            # the oldest glob match for legacy manifests without backup_path.
            original_backup = None
            recorded_backup = rec.get("backup_path")
            if recorded_backup and os.path.lexists(recorded_backup):
                original_backup = recorded_backup
            else:
                pattern = os.path.join(backup_base, "*", target.lstrip("/"))
                matches = sorted(glob.glob(pattern))
                if matches:
                    original_backup = matches[0]
            if original_backup:
                print(f"  [RESTORING PREVIOUS BACKUP] {original_backup} -> {target}")
                if os.path.lexists(target):
                    if os.path.islink(target) or os.path.isfile(target):
                        os.remove(target)
                    else:
                        shutil.rmtree(target, ignore_errors=True)
                if os.path.islink(original_backup):
                    os.symlink(os.readlink(original_backup), target)
                elif os.path.isdir(original_backup):
                    shutil.copytree(original_backup, target, dirs_exist_ok=True)
                else:
                    shutil.copy2(original_backup, target)
            else:
                print(f"  [NOTE] {target} existed prior to install. Left intact.")
                # Keep the record so a later rollback run can still restore
                # the original once the backup becomes available.
                remaining_records.append(rec)

tmp_manifest = manifest_path + ".tmp"
data["records"] = remaining_records
if deferred_unit:
    unresolved_component_records = [r for r in remaining_records if r.get("component") == target_comp]
    rollback_partial = bool(unresolved_component_records)
    if unresolved_component_records:
        print(f"Unresolved {target_comp} file records remain ({len(unresolved_component_records)}): original file(s) for {len(unresolved_component_records)} {target_comp} record(s) were not restored; record(s) retained in manifest for retry.", file=sys.stderr)
    kept_services = []
    for svc in data["services"]:
        if svc.get("name") != deferred_unit or svc.get("component") != target_comp:
            kept_services.append(svc)
            continue
        was_enabled = bool(svc.get("was_enabled"))
        was_active = bool(svc.get("was_active"))
        if not was_enabled and not was_active:
            # EC uninstall already disabled/stopped it; it may no longer exist.
            continue
        if unresolved_component_records:
            kept_services.append(svc)
            print(f"Service state for {deferred_unit} not restored: unresolved {target_comp} file records remain; resolve those file records, then retry uninstall.", file=sys.stderr)
            rollback_partial = True
            continue
        import subprocess
        try:
            subprocess.run(["systemctl", "daemon-reload"], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            unit_file_state = svc.get("unit_file_state")
            # Falsy (None/"") is a legacy boolean-only record: it cannot
            # distinguish persistent from runtime enablement, so for an
            # enabled record accept any rc-0 UnitFileState below instead
            # of requiring the synthesised exact state.
            legacy_unit_file_state = not unit_file_state
            if legacy_unit_file_state:
                unit_file_state = "enabled" if was_enabled else "disabled"
            if unit_file_state == "enabled-runtime":
                subprocess.run(["systemctl", "enable", "--runtime", deferred_unit], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            elif unit_file_state == "enabled":
                subprocess.run(["systemctl", "enable", deferred_unit], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if was_active:
                subprocess.run(["systemctl", "start", deferred_unit], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            result = subprocess.run(
                ["systemctl", "show", "--all", deferred_unit, "-p", "LoadState", "-p", "ActiveState", "-p", "UnitFileState"],
                check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
            )
            state = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
            if not all(key in state for key in ("LoadState", "ActiveState", "UnitFileState")):
                raise ValueError("incomplete systemctl show report")
            if legacy_unit_file_state and was_enabled:
                unit_file_state_ok = state["UnitFileState"] in ("enabled", "enabled-runtime", "static", "linked", "indirect")
            else:
                unit_file_state_ok = state["UnitFileState"] == unit_file_state
            if state["LoadState"] != "loaded" \
                    or not unit_file_state_ok \
                    or state["ActiveState"] != ("active" if was_active else "inactive"):
                raise ValueError("systemd state does not match the recorded state")
        except (OSError, subprocess.CalledProcessError, ValueError) as error:
            kept_services.append(svc)
            detail = str(error).strip()
            captured_stderr = getattr(error, "stderr", "")
            if isinstance(captured_stderr, str) and captured_stderr.strip():
                detail = f"{detail}: {captured_stderr.strip()}"
            print(f"Could not restore {deferred_unit}: {detail}. Record retained; run sudo systemctl daemon-reload and restore the recorded service state, then retry uninstall.", file=sys.stderr)
            rollback_partial = True
    data["services"] = kept_services
with open(tmp_manifest, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.flush()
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
if deferred_unit and rollback_partial:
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
