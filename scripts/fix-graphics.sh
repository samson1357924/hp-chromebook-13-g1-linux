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

# Resolve syscheck with the same fallback as scripts/c640-ec-control.sh:
# repo checkout ($ROOT_DIR/lib) first, then the installed layout
# (/usr/local/lib/c640-ec). Each candidate is considered on syscheck.sh
# alone, regardless of a logger.sh pairing (logger above is sourced
# tolerantly and independently). Unlike c640-ec-control this does not
# abort when no lib dir is found: runtime --cycle-dpms* paths are exempt
# from (must not be gated by) the #42 mutation gate — although they still
# need lib/logger.sh at runtime, which a self-contained installed worker
# (#39) will address.
# Mutating paths fail closed in graphics_require_mutation_allowed below.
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

# Test seams (defaults are the production paths): hermetic tests point the
# GRUB/cmdline and autofix service/script targets at sandbox files.
GRUB_FILE="${CROS_ENABLEMENT_GRUB_FILE:-/etc/default/grub}"
CMDLINE_FILE="${CROS_ENABLEMENT_CMDLINE_FILE:-/proc/cmdline}"
CDCLK_SERVICE_FILE="${CROS_ENABLEMENT_CDCLK_SERVICE_FILE:-/etc/systemd/system/chell-cdclk-fix.service}"
CDCLK_SCRIPT_FILE="${CROS_ENABLEMENT_CDCLK_SCRIPT_FILE:-/usr/local/bin/chell-cdclk-fix.sh}"

get_cdclk_khz() {
    local f val
    for f in /sys/kernel/debug/dri/0/i915_cdclk_info /sys/kernel/debug/dri/1/i915_cdclk_info /sys/kernel/debug/dri/*/i915_cdclk_info; do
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
        log_success "CDCLK successfully raised to ${cur_clk} kHz (>= 450 MHz required for 3200x1800)."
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
        log_dryrun "Would backup file: $installed_script (if exists)"
        log_dryrun "Would record in manifest: [graphics] $installed_script"
        log_dryrun "Would install portable copy $SCRIPT_DIR/fix-graphics.sh -> $installed_script"
        log_dryrun "Would backup file: $service_file (if exists)"
        log_dryrun "Would record in manifest: [graphics] $service_file"
        log_dryrun "Would install $service_file and enable chell-cdclk-fix.service"
        return 0
    fi

    # Replacing a unit can hide its original enablement policy. Check new
    # baselines before writing either file. Existing records remain authoritative
    # and untrusted manifests still go through the checked capture below.
    local baseline_rc=0
    manifest_service_record_state "chell-cdclk-fix.service" "graphics" || baseline_rc=$?
    if [ "$baseline_rc" -eq 1 ] && [ "$(systemctl_query_state is-enabled chell-cdclk-fix.service)" = unknown ]; then
        log_error "Cannot determine enable/active state of chell-cdclk-fix.service as a restorable boolean baseline; refusing to enable it or overwrite files. Check systemctl is-enabled chell-cdclk-fix.service."
        return 1
    fi

    # Install a portable copy so the service does not depend on the git checkout path
    local existed_script=0
    [ -e "$installed_script" ] && existed_script=1
    backup_file_manifest_aware "$installed_script" "graphics"
    sudo install -Dm755 "$SCRIPT_DIR/fix-graphics.sh" "$installed_script"
    # Ensure manifest records it (backup_file_manifest_aware may have already added, but ensure idempotent)
    if ! manifest_has_target "$installed_script" 2> /dev/null; then
        manifest_add_entry "$installed_script" "graphics" "$existed_script"
    fi

    backup_file_manifest_aware "$service_file" "graphics"
    sudo bash -c "cat > '$service_file'" << SERVICE_EOF
[Unit]
Description=HP Chromebook 13 G1 CDCLK Fastboot Fix
After=gdm.service display-manager.service graphical.target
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

    sudo chmod 644 "$service_file"
    if ! manifest_has_target "$service_file" 2> /dev/null; then
        manifest_add_entry "$service_file" "graphics" "0"
    fi
    # Make the newly written unit visible to systemd before capturing its
    # prior state. A failed reload means the manager/reload contract cannot
    # be established, so fail before capturing or enabling the unit. stderr
    # is deliberately not suppressed so the reload error is visible.
    if ! sudo systemctl daemon-reload; then
        log_error "Failed to reload systemd after installing chell-cdclk-fix.service; refusing to capture its state or enable it. Fix the systemd error above and rerun: $0 --install-service"
        return 1
    fi
    # Record service state before enabling. A failed capture (e.g. the
    # manifest's global validation rejecting an unrelated malformed
    # components record) must abort here: enabling without a record would
    # leave rollback unable to restore the unit's prior state. stderr is
    # deliberately not suppressed so the validation error is visible.
    local svc_record_rc=0
    manifest_add_service "chell-cdclk-fix.service" "graphics" || svc_record_rc=$?
    if [ "$svc_record_rc" -ne 0 ]; then
        log_error "Could not record chell-cdclk-fix.service state in the install manifest (rc=$svc_record_rc); refusing to enable it without rollback coverage. Fix the error above (manifest contents/permissions), then rerun: $0 --install-service"
        return 1
    fi
    # Caller-side required-record postcondition: capture returning 0 must
    # mean a usable, persisted service-state record exists (first-record-wins
    # returns 0; no matching record returns 1; malformed/duplicate/unreadable
    # returns 2). Never enable the unit on a writer/helper rc=0 that left no
    # rollback baseline behind.
    local svc_verify_rc=0
    manifest_service_record_state "chell-cdclk-fix.service" "graphics" || svc_verify_rc=$?
    if [ "$svc_verify_rc" -ne 0 ]; then
        log_error "chell-cdclk-fix.service service-state record is missing or unusable after capture (rc=$svc_verify_rc); refusing to enable it without rollback coverage. Fix the install manifest (contents/permissions) and rerun: $0 --install-service"
        return 1
    fi
    # Checked enable: a unit systemd cannot see (failed install or wrong
    # unit path) makes systemctl enable fail, and swallowing that would
    # report a service enabled when it is not. stderr is preserved so the
    # systemctl failure is visible for diagnosis.
    if ! sudo systemctl enable chell-cdclk-fix.service; then
        log_error "Failed to enable chell-cdclk-fix.service after installing its unit; the unit may be unavailable to systemd. Fix the service installation and rerun: $0 --install-service"
        return 1
    fi
    log_success "Enabled chell-cdclk-fix.service to automate CDCLK elevation on boot (installed to $installed_script)."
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
        printf '%s\n' "$content" | sudo tee -- "$tmp" > /dev/null 2> /dev/null || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        sudo chmod 0644 -- "$tmp" 2> /dev/null || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        sudo mv -f -- "$tmp" "$marker" > /dev/null 2> /dev/null || rc=$?
    fi
    if [ "$rc" -ne 0 ] && [ -n "$tmp" ]; then
        sudo rm -f -- "$tmp" 2> /dev/null || true
    fi
    return "$rc"
}

graphics_service_teardown_checked() {
    # Checked disable/stop for a graphics unit that must be torn down
    # outside the services pass (legacy no-manifest cleanup or an older
    # installer-created unit file lacking a service-state baseline).
    # Separate actions cover disabled-but-active/partial retries; success
    # requires strict queries confirming disabled/absent + inactive/absent.
    local unit="chell-cdclk-fix.service"
    local enabled_state active_state disable_rc=0 stop_rc=0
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
    enabled_state="$(systemctl_query_state is-enabled "$unit")"
    active_state="$(systemctl_query_state is-active "$unit")"
    case "$enabled_state:$active_state" in
        enabled:active | enabled:inactive | disabled:active | disabled:inactive | absent:absent | absent:inactive) ;;
        *)
            log_error "Failed to disable/stop $unit safely (is-enabled=$enabled_state, is-active=$active_state); refusing to change an unverified service state."
            return 1
            ;;
    esac
    if { [ "$enabled_state" = "disabled" ] || [ "$enabled_state" = "absent" ]; } \
        && { [ "$active_state" = "inactive" ] || [ "$active_state" = "absent" ]; }; then
        log_info "Service $unit is already disabled/inactive; no teardown action needed."
        return 0
    fi
    sudo systemctl disable "$unit" || disable_rc=$?
    sudo systemctl stop "$unit" || stop_rc=$?
    enabled_state="$(systemctl_query_state is-enabled "$unit")"
    active_state="$(systemctl_query_state is-active "$unit")"
    if { [ "$enabled_state" = "disabled" ] || [ "$enabled_state" = "absent" ]; } \
        && { [ "$active_state" = "inactive" ] || [ "$active_state" = "absent" ]; }; then
        if [ "$disable_rc" -ne 0 ] || [ "$stop_rc" -ne 0 ]; then
            log_info "Service $unit teardown reported errors but final state is confirmed disabled/inactive (disable rc=$disable_rc, stop rc=$stop_rc)."
        fi
        return 0
    fi
    log_error "Failed to disable/stop $unit safely (disable rc=$disable_rc, stop rc=$stop_rc; is-enabled=$enabled_state, is-active=$active_state); leaving its files and manifest records in place. Fix the systemd error above and rerun the uninstall."
    return 1
}

uninstall_graphics() {
    log_section "Uninstalling Graphics Fix (graphics)"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would roll back the graphics component and restore its recorded service state; for an older tracked installer-created unit file without a service baseline, confirm disable/stop of chell-cdclk-fix.service before removing files (legacy leftover with no manifest: checked disable/stop)"
        log_dryrun "Would remove $CDCLK_SCRIPT_FILE and $CDCLK_SERVICE_FILE if untracked, no install manifest exists, and no pending-uninstall marker protects them; teardown failures retain files, records, and the pending marker"
        return 0
    fi

    # A missing/incomplete lib/backup.sh must not masquerade as a
    # successful uninstall (or trigger fallback removals): fail loudly
    # without touching anything. log_error may itself be undefined when
    # the logger failed to load, hence the printf fallback.
    if ! command -v manifest_has_target > /dev/null 2>&1 \
        || ! command -v manifest_verify_component_released > /dev/null 2>&1 \
        || ! command -v manifest_unit_teardown_state > /dev/null 2>&1 \
        || ! command -v systemctl_query_state > /dev/null 2>&1 \
        || ! command -v rollback_component > /dev/null 2>&1; then
        local _uninstall_lib_msg="lib/backup.sh failed to load or is incomplete (manifest_has_target/manifest_verify_component_released/manifest_unit_teardown_state/systemctl_query_state/rollback_component unavailable); refusing to uninstall graphics without rollback coverage. Repair the checkout and rerun the uninstall."
        log_error "$_uninstall_lib_msg" || printf 'ERROR: %s\n' "$_uninstall_lib_msg" >&2
        return 1
    fi

    # Capture tracked-ness and manifest presence BEFORE rollback: the
    # fallback cleanup below may only remove files that were untracked at
    # this point and are not covered by the pending marker. A tracked
    # file is restored/removed by rollback_component itself (per
    # was_existing). rc>1 (corrupt/unreadable manifest) is unknown
    # trackedness: the fallback warns and leaves the file, and the
    # pending marker below conservatively protects it too, because a
    # later manifest repair turns the query into rc=1 and must not make
    # the file look like a deletable leftover.
    local script_tracked_rc=0
    local service_tracked_rc=0
    manifest_has_target "$CDCLK_SCRIPT_FILE" || script_tracked_rc=$?
    manifest_has_target "$CDCLK_SERVICE_FILE" || service_tracked_rc=$?
    # Manifest presence must not rely on a raw unprivileged [ -f ]: a
    # root-owned 0700 MANIFEST_DIR is invisible to the invoking user even
    # though the manifest layer reads it via sudo -n (manifest_has_target
    # succeeds), and misclassifying it as absent would re-enable the
    # legacy cleanup (pre-disable + fallback delete) on a tracked install.
    # Use the sudo-aware tri-state: only provably absent is "absent";
    # exists or unknown (2) both count as present (fail-safe).
    local manifest_present=0
    if [ -n "${MANIFEST_FILE:-}" ]; then
        local manifest_absent_rc=0
        manifest_path_absent || manifest_absent_rc=$?
        if [ "$manifest_absent_rc" -ne 0 ]; then
            manifest_present=1
        fi
    fi

    # Pending-uninstall marker (retry hazard): rollback persists its
    # successful records (dropping them) even when the overall rollback
    # fails, so on a RETRY a restored original looks untracked and must
    # not be fallback-deleted. The marker records the two script/service
    # targets that were tracked -- or whose trackedness was unknown
    # (rc>1) -- when an uninstall first started; those are the only
    # paths it ever holds. It is read into memory here, rewritten as
    # union(pre-existing, currently tracked-or-unknown), and cleared
    # only on the full-success path. Any failure return retains it.
    # A marker that exists but cannot be read aborts BEFORE rollback:
    # swallowing the read failure as empty state and overwriting the
    # marker would discard the retry protection recorded by an earlier
    # attempt. rc>1 targets join the marker even though a corrupt
    # manifest makes every query unknown: rollback may still isolate
    # the corrupt record, restore/drop the valid siblings, and fail, so
    # only the marker can protect the restored originals on the retry
    # after the manifest is repaired (queries then return rc=1).
    # If the marker cannot be written and marker_content is non-empty
    # we abort BEFORE rollback: continuing would reopen the
    # retry-deletes-originals hazard for failures uncorrelated with
    # manifest access (e.g. a permissions or disk failure writing or
    # renaming the temp marker; non-regular marker paths are rejected
    # earlier by the read preflight). No service-state mutation has run
    # before this point (the legacy-only cleanup below is after the
    # marker preflight), so aborting here leaves the unit state
    # untouched. With nothing tracked/unknown and no pre-existing
    # entries there is no retry hazard, so a marker-write failure only
    # warns and continues.
    local pending_marker="${MANIFEST_DIR:-}/graphics-uninstall-pending"
    local preexisting_marker_entries=""
    # Same sudo-aware tri-state for the marker: a root-owned 0700 directory
    # hides it from raw [ -f ], which would overwrite earlier retry state.
    # Provably absent (0) = no prior marker; exists (1) = read via sudo,
    # read failure aborts; unknown (2) = cannot confirm existence, abort
    # before rolling back or rewriting the marker.
    if [ -n "${MANIFEST_DIR:-}" ]; then
        local marker_absent_rc=0
        path_absent "$pending_marker" || marker_absent_rc=$?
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
    if [ "$script_tracked_rc" -ne 1 ] && ! printf '%s\n' "$marker_content" | grep -Fxq -- "$CDCLK_SCRIPT_FILE"; then
        marker_content="${marker_content:+$marker_content
}$CDCLK_SCRIPT_FILE"
    fi
    if [ "$service_tracked_rc" -ne 1 ] && ! printf '%s\n' "$marker_content" | grep -Fxq -- "$CDCLK_SERVICE_FILE"; then
        marker_content="${marker_content:+$marker_content
}$CDCLK_SERVICE_FILE"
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
    local script_in_preexisting_marker=0
    local service_in_preexisting_marker=0
    case "
$preexisting_marker_entries
" in
        *"
$CDCLK_SCRIPT_FILE
"*) script_in_preexisting_marker=1 ;;
    esac
    case "
$preexisting_marker_entries
" in
        *"
$CDCLK_SERVICE_FILE
"*) service_in_preexisting_marker=1 ;;
    esac

    # Service-state mutation policy: rollback's services pass owns
    # recorded state (restores was_enabled/was_active and drops the
    # record). No pre-rollback disable/stop for tracked pre-existing
    # originals, marker-protected restored originals/legacy leftovers,
    # shared/other-owner records, or valid-baseline targets: a
    # retry/repeat must never undo a restored unit state, and an abort
    # must not mutate it. Two direct-teardown cases remain:
    #   1) an older manifest with a confirmed installer-created
    #      single-owner unit file record (was_existing=false) but no
    #      matching service baseline: checked disable/stop must succeed
    #      (or be confirmed not needed) BEFORE rollback consumes files;
    #      ambiguous/corrupt service state fails closed leaving records,
    #      files, and marker in place;
    #   2) genuine legacy cleanup -- no manifest, untracked, not
    #      marker-protected -- checked disable/stop before fallback removal.
    local legacy_service_cleanup=0
    if [ "$manifest_present" -eq 0 ] \
        && [ "$service_tracked_rc" -eq 1 ] \
        && [ "$service_in_preexisting_marker" -eq 0 ]; then
        legacy_service_cleanup=1
    fi
    if [ "$manifest_present" -eq 1 ] && [ "$service_tracked_rc" -ne 1 ]; then
        local teardown_state_rc=0
        manifest_unit_teardown_state "$CDCLK_SERVICE_FILE" "graphics" "chell-cdclk-fix.service" || teardown_state_rc=$?
        case "$teardown_state_rc" in
            0)
                graphics_service_teardown_checked || return 1
                ;;
            1) ;;
            *)
                log_error "Cannot safely determine graphics service teardown state for $CDCLK_SERVICE_FILE (manifest/service state ambiguous or corrupt); leaving its files, manifest records, and pending-uninstall marker in place. Fix the manifest/service state above and rerun the uninstall."
                return 1
                ;;
        esac
    elif [ "$legacy_service_cleanup" -eq 1 ]; then
        graphics_service_teardown_checked || return 1
    fi

    # Rollback tracked files via manifest (grub, modprobe, service, script).
    # Stderr is deliberately not suppressed, and a failure aborts before
    # the fallback cleanup or any success line: the tracked files stay in
    # place so a rerun can retry the rollback.
    local rollback_rc=0
    rollback_component "graphics" || rollback_rc=$?
    if [ "$rollback_rc" -ne 0 ]; then
        log_error "Graphics rollback failed (rc=$rollback_rc); not removing tracked script/service files. Fix the error above and rerun the uninstall to retry."
        return "$rollback_rc"
    fi

    if [ "$manifest_present" -eq 1 ] && ! manifest_verify_component_released graphics; then
        log_error "Graphics uninstall incomplete: could not verify release of all graphics records. Check retained targets and rollback scope in $MANIFEST_FILE, then rerun the uninstall."
        return 1
    fi

    # Fallback cleanup for files that were untracked before rollback
    # (e.g. left behind by old manifests with no record), absent from
    # the pre-existing pending marker, and with NO install manifest
    # present. Tracked files (rc=0) were already restored/removed above
    # and must not be deleted here; a file in the pre-existing marker
    # was tracked when an earlier (failed) uninstall started, so on this
    # retry it may be a restored original whose record was already
    # dropped by that rollback. A manifest-present untracked file is
    # also left in place: it may be a restored original from an earlier
    # SUCCESSFUL uninstall (which cleared the marker) or a file of
    # unknown ownership. This makes a repeated --uninstall idempotent:
    # the second run sees the restored originals as untracked, but the
    # manifest is still present, so it never fallback-deletes them.
    # Legacy leftovers whose manifest was deleted between runs remain
    # covered by the pending marker when a failed attempt left one
    # behind; only a file with no record and no manifest is still
    # fallback-deleted, and exactly that legacy-only case also
    # disables/stops the unit before this removal (rollback's services
    # pass owns recorded state and restores it instead). Unknown
    # trackedness (rc>1) warns and leaves the file, as does a failed
    # fallback rm: both set unknown so the run cannot report success.
    local unknown=0
    if [ "$script_tracked_rc" -eq 1 ]; then
        if [ "$script_in_preexisting_marker" -eq 1 ]; then
            log_info "Leaving $CDCLK_SCRIPT_FILE in place: it was tracked when a previous uninstall attempt started (pending marker), so it may be a restored original."
        elif [ "$manifest_present" -eq 1 ]; then
            log_info "Leaving $CDCLK_SCRIPT_FILE in place: untracked in a present install manifest (may be a restored original or a file of unknown ownership); not fallback-deleting."
        elif ! sudo rm -f "$CDCLK_SCRIPT_FILE" 2> /dev/null; then
            unknown=1
            log_warn "Could not remove untracked $CDCLK_SCRIPT_FILE; leaving it in place."
        fi
    elif [ "$script_tracked_rc" -gt 1 ]; then
        unknown=1
        log_warn "Could not confirm whether $CDCLK_SCRIPT_FILE is tracked (manifest check rc=$script_tracked_rc); leaving it in place."
    fi
    if [ "$service_tracked_rc" -eq 1 ]; then
        if [ "$service_in_preexisting_marker" -eq 1 ]; then
            log_info "Leaving $CDCLK_SERVICE_FILE in place: it was tracked when a previous uninstall attempt started (pending marker), so it may be a restored original."
        elif [ "$manifest_present" -eq 1 ]; then
            log_info "Leaving $CDCLK_SERVICE_FILE in place: untracked in a present install manifest (may be a restored original or a file of unknown ownership); not fallback-deleting."
        elif ! sudo rm -f "$CDCLK_SERVICE_FILE" 2> /dev/null; then
            unknown=1
            log_warn "Could not remove untracked $CDCLK_SERVICE_FILE; leaving it in place."
        fi
    elif [ "$service_tracked_rc" -gt 1 ]; then
        unknown=1
        log_warn "Could not confirm whether $CDCLK_SERVICE_FILE is tracked (manifest check rc=$service_tracked_rc); leaving it in place."
    fi
    if ! sudo systemctl daemon-reload; then
        log_error "Graphics uninstall incomplete: systemctl daemon-reload failed. Fix the systemd error and rerun the uninstall."
        return 1
    fi
    if [ "$unknown" -ne 0 ]; then
        log_error "Graphics uninstall incomplete: some script/service files were left in place because their tracked-ness could not be confirmed or they could not be removed. Fix the install manifest (see warnings above) and rerun the uninstall."
        return 1
    fi
    # If the manifest disappeared after a partial rollback, the marker is
    # now the only evidence that these files may be restored originals.
    # Keep it across every repeat until a manifest protects them again.
    if [ "$manifest_present" -eq 0 ] && [ -n "$marker_content" ]; then
        log_error "Graphics uninstall incomplete: cannot verify restoration without the manifest. Keeping $pending_marker and protected files. Recover the manifest before retrying."
        return 1
    elif [ -n "${MANIFEST_DIR:-}" ] && ! sudo rm -f "$pending_marker" 2> /dev/null; then
        log_warn "Could not clear pending-uninstall marker $pending_marker; a stale marker remains, which only makes a future uninstall retry leave restored originals in place. Remove it manually or rerun the uninstall."
    fi
    log_success "Graphics fix uninstalled."
}

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --cycle-dpms               Trigger DPMS cycle to elevate CDCLK"
    echo "  --cycle-dpms-if-needed     Trigger DPMS cycle only if CDCLK < 400 MHz"
    echo "  --install-service          Install persistent CDCLK auto-fix service"
    echo "  --uninstall, -u            Uninstall graphics fix and rollback configs"
    echo "  --dry-run, -n              Preview without modifying system"
    echo "  --allow-unverified         Allow mutation on unverified (non-Chell) hardware (env: CROS_ENABLEMENT_ALLOW_UNVERIFIED=1; install paths only)"
    echo "                             Note: if lib/syscheck.sh is missing, install paths fail closed even with --dry-run"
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
        # Plain call on purpose: set -e stays active inside
        # install_autofix_service. Wrapping it in || exit, if, or a
        # pipeline would put it in a tested context and swallow
        # interior failures. set -e at top level already aborts when
        # the mutation gate inside returns 1.
        install_autofix_service
        exit 0
        ;;
    uninstall)
        uninstall_graphics
        exit 0
        ;;
esac

# Mutation gate (#42) for the default install path: this fall-through edits
# GRUB, installs the i915 modprobe config and (below) the CDCLK service, so
# it must pass the same gate as --install-service before ANY mutation. The
# --cycle-dpms* runtime paths above exit before reaching this point and are
# intentionally exempt.
graphics_require_mutation_allowed || exit 1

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
    echo "Current CDCLK: ${cdclk_khz} kHz (Required: >= 361310 kHz / 450 MHz)"
fi

# 1. Check and configure modprobe parameters. This block runs before the
# GRUB edit below (the two blocks share no variables) so a failure here —
# in particular a dependency-registration failure in the skip branch —
# aborts with GRUB untouched instead of leaving a half-applied config.
MODPROBE_CONF="$CHELL_SHARED_MODPROBE_TARGET"
# NOTE (shared ownership, lib/backup.sh refcounts manifest owners): power
# deploys this same file. Deploying it below registers "graphics" as a
# co-owner of the record. If it already exists with enable_psr=0 (e.g.
# power deployed it first), the else branch below registers "graphics" as
# a dependency co-owner ONLY when the file is already tracked in the
# manifest, so a later power-only uninstall keeps the file graphics
# depends on until graphics also rolls back. An untracked file with
# correct content stays unclaimed (user-owned; graphics did not deploy
# it, and claiming it would make a graphics uninstall remove it).
if ! command -v register_dependency_if_tracked > /dev/null 2>&1; then
    _graphics_guard_msg="register_dependency_if_tracked unavailable (lib/backup.sh failed to load or is incomplete); aborting before modifying GRUB or ${MODPROBE_CONF:-(unset)}. Repair the checkout and rerun fix-graphics."
    log_error "$_graphics_guard_msg" || printf 'ERROR: %s\n' "$_graphics_guard_msg" >&2
    exit 1
fi
if [ ! -f "$MODPROBE_CONF" ] || ! grep -q "enable_psr=0" "$MODPROBE_CONF" 2> /dev/null; then
    log_info "Configuring i915 tuning in $MODPROBE_CONF..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $MODPROBE_CONF (if exists)"
        log_dryrun "Would record in manifest: [graphics] $MODPROBE_CONF"
        log_dryrun "Install -D -m 0644 $ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf -> $MODPROBE_CONF (or embedded options)"
    else
        # Bare call: a failure aborts here (set -e), before the GRUB edit.
        backup_file_manifest_aware "$MODPROBE_CONF" "graphics"
        sudo mkdir -p "$(dirname "$MODPROBE_CONF")"
        # Prefer source file if present, else embedded fallback
        if [ -f "$ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf" ]; then
            sudo install -D -m 0644 "$ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf" "$MODPROBE_CONF"
        else
            sudo bash -c "cat > '$MODPROBE_CONF'" << 'CONF_EOF'
# HP Chromebook 13 G1 (Chell) Graphics & Wireless Tuning
options i915 enable_psr=0 enable_fbc=0 enable_dc=0
options iwlwifi power_save=1 uapsd_disable=0
CONF_EOF
            sudo chmod 644 "$MODPROBE_CONF"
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
    register_dependency_if_tracked "$MODPROBE_CONF" graphics || register_rc=$?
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
if [ "$has_nomodeset" = "1" ]; then
    log_info "nomodeset detected - removing from $GRUB_FILE"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $GRUB_FILE"
        log_dryrun "Would sed -i 's/ *nomodeset//g' $GRUB_FILE && update-grub && update-initramfs -u"
    else
        if [ -f "$GRUB_FILE" ]; then
            backup_file_manifest_aware "$GRUB_FILE" "graphics"
            sudo sed -i 's/ *nomodeset//g' "$GRUB_FILE"
            grep GRUB_CMDLINE_LINUX_DEFAULT "$GRUB_FILE" || true
            sudo update-grub 2> /dev/null || sudo grub-mkconfig -o /boot/grub/grub.cfg 2> /dev/null || true
            sudo update-initramfs -u 2> /dev/null || true
            log_success "Removed nomodeset from GRUB."
        else
            log_warn "GRUB file not found; cannot remove nomodeset from $GRUB_FILE"
        fi
    fi
fi

# 3. Check CDCLK frequency status
if [ -n "$cdclk_khz" ] && [ "$cdclk_khz" -lt 400000 ] 2> /dev/null; then
    log_warn "CDCLK is ${cdclk_khz} kHz (< 450 MHz target). Triggering DPMS cycle..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would trigger DPMS cycle (skipped in dry-run)"
    else
        cycle_dpms
    fi
else
    log_success "CDCLK is optimal (${cdclk_khz} kHz)."
fi

# 4. Prompt / enable persistent service. Re-run when the unit file is
# missing, when the manifest does not contain exactly one valid matching
# service-state record (missing, malformed, duplicate, or untrusted manifest
# all enter the step; malformed/duplicate/corrupt records then fail in
# install_autofix_service instead of being treated as an already-configured
# unit), or when the strict systemctl_query_state is-enabled query does not
# return "enabled" (disabled, absent/not-found, or unknown — including a
# timed-out or unparseable query such as chroot/offline without working
# systemd).
# The record is what lets uninstall restore the unit's prior state, and it
# is written immediately before enabling; a run that wrote the unit file
# but aborted during capture (corrupt/global validation) or enablement
# must not make a repaired rerun treat the existing file as "already
# configured" and silently complete with the boot-time fix disabled and no
# rollback baseline. The enabled-state query covers a capture that
# succeeded but whose enable failed (e.g. a conflicting wants symlink):
# the record exists, so the file/record terms alone would skip the step
# forever. A plain rerun is installer semantics and re-enables a unit the
# user disabled after install. Disabled, absent, and unknown query states
# enter the step; capture/enable then fail loudly (Phase 12) for unknown
# state rather than reporting success, which is the accepted fail-fast.
# Only a strictly confirmed "enabled" state with a single valid record
# skips the step when the file and record are present.
# Re-entry is safe/idempotent: tracked file records keep their original
# backups (no double-backup, baseline preserved) and manifest_add_service's
# first record wins, so a retry only captures missing state and finishes
# the enable without overwriting the original baseline.
if [ ! -f "$CDCLK_SERVICE_FILE" ] \
    || ! manifest_service_record_state "chell-cdclk-fix.service" "graphics" \
    || [ "$(systemctl_query_state is-enabled chell-cdclk-fix.service)" != "enabled" ]; then
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would install chell-cdclk-fix.service (unit file, service state record, or enabled state missing)"
    else
        install_autofix_service
    fi
fi

log_success "Graphics configuration and verification completed."
