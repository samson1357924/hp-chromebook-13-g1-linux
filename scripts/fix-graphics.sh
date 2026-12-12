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
    # Record service state before enabling
    manifest_add_service "chell-cdclk-fix.service" "graphics" 2> /dev/null || true
    sudo systemctl daemon-reload 2> /dev/null || true
    sudo systemctl enable chell-cdclk-fix.service 2> /dev/null || true
    log_success "Enabled chell-cdclk-fix.service to automate CDCLK elevation on boot (installed to $installed_script)."
}

uninstall_graphics() {
    log_section "Uninstalling Graphics Fix (graphics)"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would disable chell-cdclk-fix.service and rollback graphics component"
        log_dryrun "Would remove $CDCLK_SCRIPT_FILE and $CDCLK_SERVICE_FILE if untracked"
        return 0
    fi

    # A missing/incomplete lib/backup.sh must not masquerade as a
    # successful uninstall (or trigger fallback removals): fail loudly
    # without touching anything. log_error may itself be undefined when
    # the logger failed to load, hence the printf fallback.
    if ! command -v manifest_has_target > /dev/null 2>&1 || ! command -v rollback_component > /dev/null 2>&1; then
        local _uninstall_lib_msg="lib/backup.sh failed to load or is incomplete (manifest_has_target/rollback_component unavailable); refusing to uninstall graphics without rollback coverage. Repair the checkout and rerun the uninstall."
        log_error "$_uninstall_lib_msg" || printf 'ERROR: %s\n' "$_uninstall_lib_msg" >&2
        return 1
    fi

    # Disable service before rollback so manifest service state can be restored
    if systemctl is-enabled chell-cdclk-fix.service 2> /dev/null; then
        sudo systemctl disable --now chell-cdclk-fix.service 2> /dev/null || true
    else
        sudo systemctl stop chell-cdclk-fix.service 2> /dev/null || true
    fi

    # Capture tracked-ness BEFORE rollback: the fallback cleanup below may
    # only remove files that were untracked at this point. A tracked file
    # is restored/removed by rollback_component itself (per was_existing),
    # and rc>1 (corrupt/unreadable manifest) is treated as
    # tracked/unknown so the fallback never deletes a file whose
    # ownership is unclear.
    local script_tracked_rc=0
    local service_tracked_rc=0
    manifest_has_target "$CDCLK_SCRIPT_FILE" || script_tracked_rc=$?
    manifest_has_target "$CDCLK_SERVICE_FILE" || service_tracked_rc=$?

    # Pending-uninstall marker (retry hazard): rollback persists its
    # successful records (dropping them) even when the overall rollback
    # fails, so on a RETRY a restored original looks untracked and the
    # fallback below would rm it. The marker records the targets that
    # were tracked when an uninstall first started; it is read into
    # memory here, rewritten as union(pre-existing, currently tracked),
    # and cleared only on the full-success path. Any failure return
    # retains it, so a retry never fallback-deletes a restored original.
    # If the marker cannot be written and tracked targets are at stake
    # (marker_content non-empty) we abort BEFORE rollback: continuing
    # would reopen the retry-deletes-originals hazard for failures
    # uncorrelated with manifest access (e.g. the marker path is a
    # directory). The systemctl disable/stop above has already run by
    # this point, but it is idempotent, so aborting here is safe. With
    # nothing tracked and no pre-existing entries there is no retry
    # hazard, so a marker-write failure only warns and continues.
    local pending_marker="${MANIFEST_DIR:-}/graphics-uninstall-pending"
    local preexisting_marker_entries=""
    if [ -n "${MANIFEST_DIR:-}" ] && [ -f "$pending_marker" ]; then
        preexisting_marker_entries="$(sudo cat "$pending_marker" 2> /dev/null || true)"
    fi
    local marker_content="$preexisting_marker_entries"
    if [ "$script_tracked_rc" -eq 0 ] && ! printf '%s\n' "$marker_content" | grep -Fxq -- "$CDCLK_SCRIPT_FILE"; then
        marker_content="${marker_content:+$marker_content
}$CDCLK_SCRIPT_FILE"
    fi
    if [ "$service_tracked_rc" -eq 0 ] && ! printf '%s\n' "$marker_content" | grep -Fxq -- "$CDCLK_SERVICE_FILE"; then
        marker_content="${marker_content:+$marker_content
}$CDCLK_SERVICE_FILE"
    fi
    local marker_write_rc=0
    if [ -z "${MANIFEST_DIR:-}" ]; then
        marker_write_rc=1
    fi
    if [ "$marker_write_rc" -eq 0 ]; then
        sudo mkdir -p "$MANIFEST_DIR" 2> /dev/null || marker_write_rc=$?
    fi
    if [ "$marker_write_rc" -eq 0 ]; then
        printf '%s\n' "$marker_content" | sudo tee "$pending_marker" > /dev/null 2> /dev/null || marker_write_rc=$?
    fi
    if [ "$marker_write_rc" -ne 0 ]; then
        if [ -n "$marker_content" ]; then
            log_error "Could not write pending-uninstall marker $pending_marker; cannot record pending-uninstall state for tracked targets, aborting before rollback. Fix the marker path/permissions and rerun the uninstall."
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

    # Fallback cleanup for files that were untracked before rollback
    # (e.g. left behind by old manifests with no record) AND absent from
    # the pre-existing pending marker. Tracked files (rc=0) were already
    # restored/removed above and must not be deleted here; a file in the
    # pre-existing marker was tracked when an earlier (failed) uninstall
    # started, so on this retry it may be a restored original whose
    # record was already dropped by that rollback. Unknown
    # tracked-ness (rc>1) warns and leaves the file, as does a failed
    # fallback rm: both set unknown so the run cannot report success.
    local unknown=0
    if [ "$script_tracked_rc" -eq 1 ]; then
        if [ "$script_in_preexisting_marker" -eq 1 ]; then
            log_info "Leaving $CDCLK_SCRIPT_FILE in place: it was tracked when a previous uninstall attempt started (pending marker), so it may be a restored original."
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
        elif ! sudo rm -f "$CDCLK_SERVICE_FILE" 2> /dev/null; then
            unknown=1
            log_warn "Could not remove untracked $CDCLK_SERVICE_FILE; leaving it in place."
        fi
    elif [ "$service_tracked_rc" -gt 1 ]; then
        unknown=1
        log_warn "Could not confirm whether $CDCLK_SERVICE_FILE is tracked (manifest check rc=$service_tracked_rc); leaving it in place."
    fi
    sudo systemctl daemon-reload 2> /dev/null || true
    if [ "$rollback_rc" -ne 0 ] || [ "$unknown" -ne 0 ]; then
        log_error "Graphics uninstall incomplete: some script/service files were left in place because their tracked-ness could not be confirmed or they could not be removed. Fix the install manifest (see warnings above) and rerun the uninstall."
        return 1
    fi
    # Full success only: clear the pending marker before reporting it.
    # Guarded on MANIFEST_DIR so an empty value cannot turn this into
    # "rm -f /graphics-uninstall-pending". A clear failure only warns:
    # a stale marker is the fail-safe direction (a future retry leaves
    # restored originals in place rather than deleting them), so the
    # success result is unchanged.
    if [ -n "${MANIFEST_DIR:-}" ] && ! sudo rm -f "$pending_marker" 2> /dev/null; then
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
        install_autofix_service
        exit 0
        ;;
    uninstall)
        uninstall_graphics
        exit 0
        ;;
esac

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

# 4. Prompt / enable persistent service
if [ ! -f "$CDCLK_SERVICE_FILE" ]; then
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would install chell-cdclk-fix.service (not present)"
    else
        install_autofix_service
    fi
fi

log_success "Graphics configuration and verification completed."
