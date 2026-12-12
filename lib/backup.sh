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

# User-scoped manifest records (#48, shared contract with #47): a file
# record or a service record may carry "user": "<username>" (absent =
# system/root record, as before); service records captured from an
# unreachable user bus additionally carry "state_unknown": true.
# rollback_component scopes such a record to its owner's home only —
# /home/<user>/ (or /root/ when user=root) — never a blanket /home, and
# writers validate the value against ^[a-z_][a-z0-9_-]*$ (root matches);
# a malformed user field is treated like a malformed "components" field:
# corrupt-abort for manifest writers/readers, per-record isolation on
# rollback, and a warning from the dry-run validator. The "user" and
# "state_unknown" fields are additive to the "2.0" schema; rollback with
# pre-#47 code would misread a user record as a system record, so
# downgrade rollback across this boundary is unsupported.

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
            if not isinstance(u, str) or not re.fullmatch(r"[a-z_][a-z0-9_-]*", u or ""):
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
    # manifest record, or nothing when absent/corrupt/unreadable.
    # Mirrors manifest_has_target's reader; emptiness is NOT proof of
    # "untracked" (a corrupt manifest also yields empty) — callers
    # making safety decisions must still go through the aware writer,
    # which aborts loudly on a corrupt manifest before mutating.
    [ -f "$MANIFEST_FILE" ] || return 0
    python3 -c '
import json, sys, os
mp, t = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    raise SystemExit
try:
    with open(mp) as f:
        d = json.load(f)
except Exception:
    raise SystemExit
if not isinstance(d, dict):
    raise SystemExit
for r in d.get("records", []):
    if isinstance(r, dict) and r.get("target") == t:
        bp = r.get("backup_path")
        if isinstance(bp, str):
            print(bp)
        break
' "$MANIFEST_FILE" "$1" 2> /dev/null || true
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
    if [ -n "$user" ] && ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_error "Invalid user '$user' for user-scoped backup of $target; refusing to record it."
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
        log_error "Failed to record backup for $target in install manifest; aborting."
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
import json, sys, os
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
if not any(isinstance(s, dict) and s.get("name") == name and s.get("component") == comp and not s.get("user") for s in data["services"]):
    data["services"].append({
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1"
    })
tmp = mp + f".tmp{os.getpid()}"
try:
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, mp)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" || return 1
}

manifest_add_service_user() {
    # $1=unit $2=component $3=user — record the enable/active state of a
    # per-user systemd unit (systemctl --user on the target user's bus)
    # at install time so rollback can restore it on uninstall. The record
    # carries the optional "user" field of the shared #48 schema (absent
    # on system records). First record for (name, component, user) wins:
    # a reinstall must not overwrite the state captured at the original
    # install. Capture goes through the owner's bus with an explicit
    # runtime dir (sudo strips XDG_RUNTIME_DIR, so relying on the
    # caller's environment would talk to the wrong/no user manager):
    #   sudo -u <user> env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/<uid> systemctl --user ...
    # Bus reachability is probed directly (systemctl --user
    # show-environment rc) BEFORE probing the unit — never inferred
    # from error text, whose wording varies by systemd version/locale.
    # If the probe fails (user manager down / not logged in), the
    # record is written with was_enabled/was_active=false plus
    # "state_unknown": true — file tracking still protects the unit
    # content, but rollback will not touch the service state for it
    # (guessing would corrupt pre-existing state). First-record-wins
    # means a rerun while logged in fixes the install/enable but does
    # NOT heal this record: the pre-install service state remains
    # unknown permanently. That tradeoff is accepted over guessing.
    # A cat failure on a reachable bus is NOT trusted as "absent unit"
    # on its own: the bus/unit may have raced between probe and cat
    # (see the re-probe + cross-check below). Unit and component are
    # validated before any systemctl call (and re-validated in the
    # python writer) so a leading-dash unit or component, slash- or
    # whitespace/control-containing value cannot be smuggled into
    # systemctl/sudo argv parsing. Capture subprocesses are bounded
    # with timeout(1) when available (timeout --kill-after=2s 5s:
    # SIGTERM at 5s, SIGKILL 2s later for a process that ignores
    # TERM, yielding rc 137 rather than hanging): a timeout on
    # id/probe classifies as bus-unavailable (unknown), on cat it
    # feeds the re-probe logic, and on a state query it records
    # unknown rather than a guessed false. On the cat-ok path an
    # either-nonzero (small rc) state result is only trusted as
    # observed when a post-query show-environment re-probe still
    # succeeds (see below).
    local unit="$1" component="$2" user="$3"
    if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_error "Invalid user '$user' for user service record of $unit; refusing to record it."
        return 1
    fi
    if ! [[ "$unit" =~ ^[A-Za-z0-9_.@:-]+$ ]] || [[ "$unit" == -* ]]; then
        log_error "Invalid unit '$unit' for user service record (component $component, user $user); refusing to record it."
        return 1
    fi
    if ! [[ "$component" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]]; then
        log_error "Invalid component '$component' for user service record of $unit (user $user); refusing to record it."
        return 1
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
    local enabled=0 active=0 unknown=0
    if ! [[ "$uid" =~ ^[0-9]+$ ]]; then
        unknown=1
        log_warn "Cannot determine UID for user '$user'; service state for $unit will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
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
            log_warn "User bus for '$user' unavailable while capturing $unit state (show-environment failed${probe_err:+: $probe_err}); it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit). A rerun while logged in will not recapture this state."
        else
            local cat_rc=0 en_rc=0 ac_rc=0
            local postprobe_err="" postprobe_rc=0
            "${user_systemctl[@]}" cat "$unit" > /dev/null 2>&1 || cat_rc=$?
            if [ "$cat_rc" -eq 0 ]; then
                "${user_systemctl[@]}" is-enabled "$unit" > /dev/null 2>&1 || en_rc=$?
                # A timeout (124/137) on the first state query already
                # classifies the capture as unknown below, so skip the
                # second query instead of spending another timeout on it.
                if [ "$en_rc" -ne 124 ] && [ "$en_rc" -ne 137 ]; then
                    "${user_systemctl[@]}" is-active "$unit" > /dev/null 2>&1 || ac_rc=$?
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
                    log_warn "Timed out capturing enabled/active state of $unit for user '$user'; it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                elif [ "$en_rc" -ge 128 ] || [ "$ac_rc" -ge 128 ]; then
                    # rc >= 128 not from a timeout above is death by
                    # signal (128+signum): legitimate is-enabled/
                    # is-active rcs are small, so the state was not
                    # observed — unknown directly, with no post-query
                    # re-probe.
                    unknown=1
                    enabled=0
                    active=0
                    log_warn "Capturing enabled/active state of $unit for user '$user' died by signal (is-enabled rc=$en_rc, is-active rc=$ac_rc); it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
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
                        log_warn "User bus for '$user' became unavailable while capturing $unit state (post-query show-environment re-probe failed${postprobe_err:+: $postprobe_err} after is-enabled/is-active returned nonzero (is-enabled rc=$en_rc, is-active rc=$ac_rc)); it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                    fi
                fi
            else
                # Probe ok but cat failed (including a cat timeout):
                # an absent unit OR a transient bus/unit race between
                # probe and cat. Re-probe the bus, then cross-check
                # with is-enabled/is-active (rc only, never stderr
                # text): rc 0 from either definitively reports the
                # unit enabled/active, i.e. it exists and the cat
                # failure was a race — record unknown. Only when both
                # return small nonzero rcs (is-enabled 1=disabled /
                # >1 not-found, is-active nonzero = inactive/not-found;
                # not timeout 124/137 and not signal death >= 128) AND
                # a post-query show-environment re-probe still succeeds
                # is the unit treated as known-absent (the common
                # fresh-install case — the installer is about to create
                # and enable the unit): the bus was reachable before
                # and after the cross-check, so the nonzero rcs are
                # attributed to disabled/inactive/absent rather than a
                # dead bus. That narrows the race window but cannot
                # eliminate a bus drop-and-recovery between probes; a
                # failed post-query re-probe records unknown instead.
                # (The cat-ok path above post-probes on either-nonzero
                # for the same reason; here either rc0 already routes
                # to unknown, so only the both-nonzero known-absent
                # conclusion needs the re-probe.)
                local reprobe_err="" reprobe_rc=0
                reprobe_err="$("${user_systemctl[@]}" show-environment 2>&1 > /dev/null)" || reprobe_rc=$?
                if [ "$reprobe_rc" -ne 0 ]; then
                    unknown=1
                    log_warn "User bus for '$user' became unavailable while capturing $unit state (show-environment re-probe failed${reprobe_err:+: $reprobe_err} after cat failed); it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                else
                    "${user_systemctl[@]}" is-enabled "$unit" > /dev/null 2>&1 || en_rc=$?
                    # A timeout (124/137) on the first cross-check
                    # query already classifies the capture as unknown
                    # below, so skip the second query instead of
                    # spending another timeout on it (mirrors the
                    # cat-ok path above).
                    if [ "$en_rc" -ne 124 ] && [ "$en_rc" -ne 137 ]; then
                        "${user_systemctl[@]}" is-active "$unit" > /dev/null 2>&1 || ac_rc=$?
                    fi
                    if [ "$en_rc" -eq 124 ] || [ "$en_rc" -eq 137 ] || [ "$ac_rc" -eq 124 ] || [ "$ac_rc" -eq 137 ]; then
                        unknown=1
                        log_warn "Timed out cross-checking $unit state for user '$user' after cat failed; it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                    elif [ "$en_rc" -ge 128 ] || [ "$ac_rc" -ge 128 ]; then
                        # Signal death (128+signum, not a timeout): the
                        # state was not observed — unknown directly.
                        unknown=1
                        log_warn "Cross-checking $unit state for user '$user' after cat failed died by signal (is-enabled rc=$en_rc, is-active rc=$ac_rc); it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                    elif [ "$en_rc" -eq 0 ] || [ "$ac_rc" -eq 0 ]; then
                        unknown=1
                        log_warn "systemctl cat failed for $unit (user '$user') but is-enabled/is-active report it enabled/active, so the capture raced a transient bus/unit change; it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                    else
                        # Both nonzero small rcs: trust known-absent only
                        # if the bus is still reachable on a post-query
                        # re-probe; a failed re-probe (incl. timeout)
                        # means the state was not observed — unknown.
                        postprobe_err="$("${user_systemctl[@]}" show-environment 2>&1 > /dev/null)" || postprobe_rc=$?
                        if [ "$postprobe_rc" -ne 0 ]; then
                            unknown=1
                            log_warn "User bus for '$user' became unavailable while capturing $unit state (post-query show-environment re-probe failed${postprobe_err:+: $postprobe_err} after cat failed and is-enabled/is-active reported disabled/inactive); it will be recorded as unknown unless a record already exists (first record wins; rollback will not touch its service state; file tracking still protects the unit)."
                        else
                            enabled=0
                            active=0
                        fi
                    fi
                fi
            fi
        fi
    fi
    # Bound the writer subprocesses (pre-mutation/atomic write is safe
    # to time out) with timeout(1) when available; the whole rollback
    # invocation is never wrapped this way.
    local -a mkdir_cmd=(sudo mkdir -p "$MANIFEST_DIR")
    if command -v timeout > /dev/null 2>&1; then
        mkdir_cmd=(timeout --kill-after=2s 10s "${mkdir_cmd[@]}")
    fi
    "${mkdir_cmd[@]}" || return 1
    # The python writer's stderr is captured (stdout discarded) so a
    # dedup-hit note can be surfaced via log_warn below instead of
    # leaking raw, and so the bash warnings above never assert
    # "recorded as unknown" before the first-record-wins outcome is
    # known. Corrupt-manifest errors are re-emitted via log_error.
    local py_err="" py_rc=0
    local -a py_cmd=(sudo python3 -c '
import json, re, sys, os
mp, name, comp, enabled, active, user, unknown = sys.argv[1:8]
if not re.fullmatch(r"[a-z_][a-z0-9_-]*", user or ""):
    print(f"Error: invalid user {user!r} for service record of {name}", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9_.@:-]+", name or "") or name.startswith("-"):
    print(f"Error: invalid unit {name!r} for service record (component {comp!r}, user {user})", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9._][A-Za-z0-9._-]*", comp or ""):
    print(f"Error: invalid component {comp!r} for service record of {name} (user {user})", file=sys.stderr)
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
if any(isinstance(s, dict) and s.get("name") == name and s.get("component") == comp and s.get("user") == user for s in data["services"]):
    # Dedup hit: first record wins. Note it on stderr so bash can
    # surface it via log_warn; a bus-down reinstall must not silently
    # appear to have recorded its (unknown) state over a known first
    # record (or vice versa).
    print(f"Note: service record for {name} (component {comp}, user {user}) already exists; keeping the first record (first record wins) and ignoring the newly captured state.", file=sys.stderr)
else:
    rec = {
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1",
        "user": user
    }
    if unknown == "1":
        rec["state_unknown"] = True
    data["services"].append(rec)
tmp = mp + f".tmp{os.getpid()}"
try:
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, mp)
except BaseException:
    # Do not orphan the writer tmp on a failed write/replace;
    # the manifest itself is untouched until os.replace succeeds.
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
' "$MANIFEST_FILE" "$unit" "$component" "$enabled" "$active" "$user" "$unknown")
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
import json, sys, os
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
if not any(isinstance(g, dict) and g.get("group") == group and g.get("user") == user and g.get("component") == comp for g in data["groups"]):
    data["groups"].append({
        "group": group, "user": user, "component": comp,
        "was_member": member == "1"
    })
tmp = mp + f".tmp{os.getpid()}"
try:
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, mp)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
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
import json, sys, os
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
tmp = mp + f".tmp{os.getpid()}"
try:
    with open(tmp, "w") as f:
        json.dump(d, f, indent=2)
    os.replace(tmp, mp)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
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
    if [ -n "$user" ] && ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_error "Invalid user '$user' for manifest record of $target; refusing to record it."
        return 1
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing)"
        return 0
    fi

    sudo mkdir -p "$MANIFEST_DIR" || return 1
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Create empty json if not exists
    if [ ! -f "$MANIFEST_FILE" ]; then
        echo '{"version":"2.0","records":[],"services":[],"groups":[]}' | sudo tee "$MANIFEST_FILE" > /dev/null || return 1
    fi

    # Append entry using python with atomic file write
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    sudo python3 -c '
import json, re, sys, os
manifest_path = sys.argv[1]
target = sys.argv[2]
comp = sys.argv[3]
existing = sys.argv[4] == "1"
ts = sys.argv[5]
bp = sys.argv[6] if len(sys.argv) > 6 else ""
refresh = len(sys.argv) > 7 and sys.argv[7] == "1"
rec_user = sys.argv[8] if len(sys.argv) > 8 else ""
if rec_user and not re.fullmatch(r"[a-z_][a-z0-9_-]*", rec_user):
    print(f"Error: invalid user {rec_user!r} for manifest record of {target}", file=sys.stderr)
    sys.exit(1)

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
        if not isinstance(u, str) or not re.fullmatch(r"[a-z_][a-z0-9_-]*", u or ""):
            print(f"Error: corrupt install manifest {manifest_path}: \"user\" is not a valid username", file=sys.stderr)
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
        # A refresh without a user preserves an existing user scope;
        # only a non-empty user re-scopes the refreshed baseline.
        if rec_user:
            existing_rec["user"] = rec_user
    elif rec_user and "user" not in existing_rec:
        # Upgrade a legacy system record to user-scoped; an existing
        # user field is first-wins like the baseline backup fields.
        existing_rec["user"] = rec_user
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

tmp_manifest = manifest_path + f".tmp{os.getpid()}"
try:
    with open(tmp_manifest, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp_manifest, manifest_path)
except BaseException:
    try:
        os.unlink(tmp_manifest)
    except OSError:
        pass
    raise
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "${backup_path:-}" "$refresh" "$user" || return 1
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
        # Validation mirrors the real rollback exactly (dict top level;
        # records/services/groups must be lists when present, missing
        # keys default to empty; any present "components" must be a list
        # of non-empty strings) and reads via sudo -n like the real
        # rollback, so a root-owned 0600 manifest does not warn spuriously
        # for an unprivileged caller. Per-record checks (user, bool
        # types) are scoped to the previewed component like the real
        # per-component rollback: malformed records belonging to other
        # components are preserved untouched by a real rollback of this
        # component, so they must not warn "corrupt" for this preview.
        if ! command -v python3 > /dev/null 2>&1; then
            log_warn "Dry-run rollback: python3 unavailable, cannot validate install manifest $MANIFEST_FILE; a real rollback would fail. Preview only, nothing mutated."
        elif ! sudo -n python3 -c '
import json, re, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    target_comp = sys.argv[2]
    if not isinstance(d, dict):
        sys.exit(1)
    for key in ("records", "services", "groups"):
        if not isinstance(d.get(key, []), list):
            sys.exit(1)
    def record_in_scope(r):
        # Mirror rec_owners attribution in the real rollback: a valid
        # non-empty "components" list wins, an empty list falls back to
        # the legacy component, and a malformed list falls back to the
        # legacy component only for attribution.
        if target_comp == "all":
            return True
        if "components" in r:
            comps = r["components"]
            if isinstance(comps, list) and comps and all(isinstance(c, str) and c for c in comps):
                return target_comp in comps
            if isinstance(comps, list) and not comps:
                pass
            else:
                return r.get("component") == target_comp
        return r.get("component") == target_comp
    for r in d.get("records", []):
        if not isinstance(r, dict):
            sys.exit(1)
        if not record_in_scope(r):
            continue
        if "components" in r:
            comps = r["components"]
            if not isinstance(comps, list) or any(not isinstance(c, str) or not c for c in comps):
                sys.exit(1)
        if "user" in r:
            u = r["user"]
            if not isinstance(u, str) or not re.fullmatch(r"[a-z_][a-z0-9_-]*", u or ""):
                sys.exit(1)
    for s in d.get("services", []):
        if not isinstance(s, dict):
            sys.exit(1)
        if target_comp != "all" and s.get("component") != target_comp:
            continue
        name = s.get("name")
        if not isinstance(name, str) or not name:
            sys.exit(1)
        if "user" in s:
            u = s["user"]
            if not isinstance(u, str) or not re.fullmatch(r"[a-z_][a-z0-9_-]*", u or ""):
                sys.exit(1)
        if "state_unknown" in s and not isinstance(s.get("state_unknown"), bool):
            sys.exit(1)
        if not s.get("state_unknown"):
            if not isinstance(s.get("was_enabled"), bool) or not isinstance(s.get("was_active"), bool):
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

def in_scope(path):
    # Literal prefix (system defaults like /etc/) or glob pattern (tests)
    return any(path.startswith(p) or fnmatch.fnmatch(path, p) for p in allowed_prefixes)

def in_user_scope(path, user):
    # User-scoped record (#48): in scope iff under the RECORD OWNER
    # home — per-record, never blanket /home. The home is the pw_dir
    # of the pwd entry (covers non-/home homes like /var/home/<user>);
    # unknown users fall back to /home/<user>/. Test sandboxes may
    # add an allowed prefix that is exactly a fake
    # <root>/home/<user>/ (or /root/) tree via
    # CROS_ENABLEMENT_ALLOWED_PREFIXES; production defaults add none.
    # The suffix escape hatch is checked independently of pw_dir.
    prefixes = []
    try:
        pw_dir = pwd.getpwnam(user).pw_dir.rstrip("/")
        if pw_dir:
            prefixes.append(pw_dir + "/")
    except KeyError:
        pass
    prefixes.append(f"/home/{user}/")
    if user == "root":
        prefixes.append("/root/")
    for p in allowed_prefixes:
        if p.endswith(f"/home/{user}/") or (user == "root" and p.endswith("/root/")):
            prefixes.append(p)
    return any(path.startswith(p) or fnmatch.fnmatch(path, p) for p in prefixes)

def user_home_candidates(user):
    # pw_dir first (covers non-/home homes), then the /home/<user>
    # fallback used by in_user_scope for unknown users, then any
    # test-sandbox allowed prefix that is exactly a fake
    # <root>/home/<user>/ tree (production defaults add none).
    candidates = []
    try:
        pw_dir = pwd.getpwnam(user).pw_dir.rstrip("/")
        if pw_dir:
            candidates.append(pw_dir)
    except KeyError:
        pass
    candidates.append(f"/home/{user}")
    if user == "root":
        candidates.append("/root")
    for p in allowed_prefixes:
        if p.endswith(f"/home/{user}/") or (user == "root" and p.endswith("/root/")):
            candidates.append(p.rstrip("/"))
    uniq = []
    for c in candidates:
        if c not in uniq:
            uniq.append(c)
    return uniq

def cleanup_wants_symlinks(unit_name, unit_dirs):
    # Remove symlink entries named exactly <unit_name> under
    # <unit_dir>/*.wants/ so a leftover enablement symlink cannot
    # resurrect a unit whose service record is dropped or whose
    # unit file was removed in the file phase. Symlink-only: regular
    # files/directories with that name are never touched. Best-effort:
    # a removal failure is logged but does not change the caller
    # record outcome (the unit file/record handling already decided it).
    if not unit_name or "/" in unit_name or unit_name in (".", ".."):
        return
    for unit_dir in unit_dirs:
        if not unit_dir:
            continue
        try:
            wants_dirs = sorted(glob.glob(os.path.join(unit_dir, "*.wants")))
        except OSError as e:
            print(f"  [WARN] failed to scan wants dirs under {unit_dir}: {e}", file=sys.stderr)
            continue
        for wants_dir in wants_dirs:
            candidate = os.path.join(wants_dir, unit_name)
            try:
                if os.path.islink(candidate):
                    os.remove(candidate)
                    print(f"  [REMOVED WANTS SYMLINK] {candidate} (wants enablement for removed unit {unit_name})")
            except OSError as e:
                print(f"  [WARN] failed to remove wants symlink {candidate}: {e}", file=sys.stderr)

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

def restore_backup(original_backup, target, rec_user=None):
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
    # User-scoped fallback (#48): a backup made as the owning user
    # (cp -a run as that user) already lstats to that user, but a
    # root-made backup whose owner is root is chowned to the record
    # owner instead, so the restored file lands in the right home.
    if os.geteuid() == 0:
        uid, gid = backup_stat.st_uid, backup_stat.st_gid
        if rec_user and rec_user != "root" and uid == 0:
            try:
                pw = pwd.getpwnam(rec_user)
                uid, gid = pw.pw_uid, pw.pw_gid
            except KeyError:
                pass
        try:
            os.lchown(target, uid, gid)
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

# Restore systemd service states BEFORE touching files, so units are still
# present when systemctl disable/start is called. Per-entry isolation: a
# malformed record or a failed systemctl call for a unit that still exists
# keeps that service record and counts a failure (overall rc=1 below),
# while file records are still processed. A unit that no longer exists
# (systemctl cat fails) is dropped as before, failures logged.
data.setdefault("services", [])
services = data["services"]
restored_services = []
# User records restored in phase A (known-state, unit existed, actions
# succeeded) that still need daemon-reload (+restart if was_active)
# after the file phase; see the reload phase before persistence below.
# data["services"] filtering is deferred until after that phase so a
# reload failure can keep a record by removing it from this set.
reload_candidates = []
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
        svc_user = svc.get("user")
        if "user" in svc and (not isinstance(svc_user, str) or not USER_RE.fullmatch(svc_user or "")):
            raise ValueError(f"malformed service record (user is not a valid username): {svc!r}")
        print(f"Restoring service state: {name}" + (f" (user: {svc_user})" if svc_user else ""))
        # Bool type validation before the state_unknown skip and before
        # any action, shared by user and system records (same loop):
        # "state_unknown" if present must be a bool, and on a
        # non-unknown record was_enabled/was_active must be present
        # bools. A string such as "false" must never be truthy-
        # interpreted. Malformed -> ValueError below: failure counted,
        # record kept, siblings proceed. A state_unknown record skips
        # the was_* check (its was_* values are never acted on).
        if "state_unknown" in svc and not isinstance(svc.get("state_unknown"), bool):
            raise ValueError(f"malformed service record (state_unknown is not a bool): {svc!r}")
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
        if not isinstance(svc.get("was_enabled"), bool) or not isinstance(svc.get("was_active"), bool):
            raise ValueError(f"malformed service record (was_enabled/was_active must be bool): {svc!r}")
        if svc_user:
            # Per-user unit (#47): address the owner bus explicitly:
            # sudo strips XDG_RUNTIME_DIR, so set it via env for the
            # target user manager.
            uid = None
            try:
                uid = pwd.getpwnam(svc_user).pw_uid
            except KeyError:
                try:
                    id_result = subprocess.run(["id", "-u", svc_user], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=5)
                except subprocess.TimeoutExpired:
                    id_result = None
                if id_result is not None and id_result.returncode == 0:
                    try:
                        uid = int(id_result.stdout.strip())
                    except ValueError:
                        uid = None
            if uid is None:
                # Deleted/renamed user poison pill: the owner can never
                # be addressed again, so keeping this record would fail
                # every future rollback forever. Log clearly, count one
                # service failure, and drop the record like a vanished
                # unit (file records are processed independently below).
                # An id timeout lands here too: the fallback failed.
                print(f"  [FAILED] cannot determine UID for user {svc_user!r} for {name} (pwd entry missing and id fallback failed or timed out); dropping service record like a vanished unit (user deleted/renamed?)", file=sys.stderr)
                cleanup_wants_symlinks(name, [h + "/.config/systemd/user" for h in user_home_candidates(svc_user)])
                service_failures += 1
                restored_services.append(svc)
                continue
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
        else:
            prefix = ["systemctl"]
            probe_detail = ""
            bus_unavailable = False
        actions = [["enable" if svc.get("was_enabled") else "disable", name],
                   ["start" if svc.get("was_active") else "stop", name]]
        failed = False
        if bus_unavailable:
            detail = probe_detail
            print(f"  [FAILED] systemctl --user show-environment failed for {name} (user bus unavailable)" + (f": {detail}" if detail else ""), file=sys.stderr)
            service_failures += 1
            continue
        cat_timed_out = False
        try:
            cat_result = subprocess.run(prefix + ["cat", name], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=5)
            unit_exists = cat_result.returncode == 0
        except subprocess.TimeoutExpired:
            cat_timed_out = True
            unit_exists = False
        if cat_timed_out and svc_user:
            # A cat timeout on a user record is a bus problem, not
            # evidence the unit vanished: keep for retry like a failed
            # show-environment probe, without running state actions.
            print(f"  [FAILED] systemctl --user cat {name} timed out after 5s (user bus unavailable)", file=sys.stderr)
            service_failures += 1
            continue
        if cat_timed_out:
            print(f"  [FAILED] systemctl cat {name} timed out after 5s; treating unit as missing", file=sys.stderr)
        for action in actions:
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
        if failed and unit_exists:
            service_failures += 1
            continue
        if svc_user and failed and not unit_exists:
            # Vanished-drop path: remove wants enablement symlinks so
            # the unit cannot be resurrected by a later enable.
            cleanup_wants_symlinks(name, [h + "/.config/systemd/user" for h in user_home_candidates(svc_user)])
        restored_services.append(svc)
        if svc_user and not failed and unit_exists:
            reload_candidates.append((svc, name, list(prefix), svc.get("was_active")))
    except Exception as e:
        print(f"  [FAILED] restoring service state failed: {e}", file=sys.stderr)
        service_failures += 1
# data["services"] is filtered from restored_services after the
# post-file reload phase, just before persistence (see below).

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
        if "user" in rec and (not isinstance(rec_user, str) or not USER_RE.fullmatch(rec_user or "")):
            raise ValueError(f"malformed record (user is not a valid username): {rec!r}")
        real = os.path.realpath(target)
        # Per-record scope: a user record is judged against its OWN
        # user home; system records keep the allowed-prefix logic.
        scoped = in_user_scope(real, rec_user) if rec_user else in_scope(real)
        if real in PROTECTED_DIRS or not scoped:
            # Out-of-scope records stay wholly untouched (owners intact),
            # exactly like sole-owner records: no file mutation and no
            # manifest bookkeeping mutation, so a retry after fixing the
            # scope/manifest sees the record as it was.
            print(f"  [SKIPPED OUT-OF-SCOPE TARGET] {target}", file=sys.stderr)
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
        if not os.path.lexists(target):
            if not was_existing:
                print(f"  [NOTE] {target} was created by install and is already gone; dropping record.")
                cleanup_wants_symlinks(os.path.basename(target), [os.path.dirname(target) or "."])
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
            restore_backup(original_backup, target, rec_user if isinstance(rec_user, str) else None)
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
            # Created-by-installer removal: also drop any wants
            # enablement symlink for this basename under the target
            # directory, so a bus-down first uninstall (service record
            # kept for retry) leaves nothing that can resurrect the unit.
            cleanup_wants_symlinks(os.path.basename(target), [os.path.dirname(target) or "."])
            continue
        original_backup = find_backup(rec, target)
        if original_backup:
            print(f"  [RESTORING PREVIOUS BACKUP] {original_backup} -> {target}")
            restore_backup(original_backup, target, rec_user if isinstance(rec_user, str) else None)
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

# User daemon-reload + restart after the file phase, before manifest
# persistence: phase-A start is a no-op on a stale loaded definition,
# so a restored unit definition/file only takes effect after a reload
# (and a restart when the unit was active before install). Only
# restored USER records are handled here (known-state, unit existed,
# phase-A actions succeeded; state_unknown/vanished/kept records are
# never candidates). System records get no reload/restart here: the
# ec caller daemon-reload compensates on the system side. A probe
# or reload/restart failure (e.g. the bus died between phases) counts
# a service failure and keeps the record for retry by removing it
# from restored_services. Any other exception in a candidate (probe,
# daemon-reload, or restart -- e.g. a missing systemctl binary) is
# caught per candidate like phase A: logged, counted once, record
# kept, next candidate proceeds, and persistence below still runs.
# The inner TimeoutExpired handlers run first and never reach the
# outer guard, so a timeout is never double-counted.
for reload_svc, reload_name, reload_prefix, reload_was_active in reload_candidates:
    try:
        reload_detail = ""
        reload_failed = False
        try:
            probe_result = subprocess.run(reload_prefix + ["show-environment"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=5)
            if probe_result.returncode != 0:
                reload_failed = True
                reload_detail = (probe_result.stderr or "").strip()
        except subprocess.TimeoutExpired:
            reload_failed = True
            reload_detail = "show-environment timed out after 5s"
        if reload_failed:
            print(f"  [FAILED] systemctl --user show-environment failed for {reload_name} in daemon-reload phase (user bus unavailable)" + (f": {reload_detail}" if reload_detail else ""), file=sys.stderr)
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
            print(f"  [FAILED] systemctl --user daemon-reload for {reload_name} failed" + (f": {reload_detail}" if reload_detail else ""), file=sys.stderr)
            service_failures += 1
            if reload_svc in restored_services:
                restored_services.remove(reload_svc)
            continue
        if reload_was_active:
            restart_detail = ""
            restart_failed = False
            try:
                restart_result = subprocess.run(reload_prefix + ["restart", reload_name], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=10)
                restart_failed = restart_result.returncode != 0
                restart_detail = (restart_result.stderr or "").strip()
            except subprocess.TimeoutExpired:
                restart_failed = True
                restart_detail = "restart timed out after 10s"
            if restart_failed:
                print(f"  [FAILED] systemctl --user restart {reload_name} failed" + (f": {restart_detail}" if restart_detail else ""), file=sys.stderr)
                service_failures += 1
                if reload_svc in restored_services:
                    restored_services.remove(reload_svc)
    except Exception as e:
        print(f"  [FAILED] daemon-reload phase failed for {reload_name}: {e}", file=sys.stderr)
        service_failures += 1
        if reload_svc in restored_services:
            restored_services.remove(reload_svc)

data["services"] = [s for s in services if s not in restored_services]

# Persist successes even when some records failed: remaining_records holds
# only other-component, out-of-scope, and failed records, plus shared
# records whose remaining owners still need the file (with the rolled-back
# component removed from their owners list).
tmp_manifest = manifest_path + f".tmp{os.getpid()}"
data["records"] = remaining_records
try:
    with open(tmp_manifest, "w") as f:
        json.dump(data, f, indent=2)
    os.replace(tmp_manifest, manifest_path)
except BaseException:
    try:
        os.unlink(tmp_manifest)
    except OSError:
        pass
    raise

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
