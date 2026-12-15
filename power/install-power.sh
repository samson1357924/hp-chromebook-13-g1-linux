#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# power/install-power.sh - Power Management & Modern Standby (S0ix) Optimizer for HP Chromebook 13 G1
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/distro.sh
source "$ROOT_DIR/lib/distro.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"
# shellcheck source=lib/syscheck.sh
# Tolerant source: --help/--check must keep working in incomplete checkouts
# missing lib/syscheck.sh. The install path still fails closed via the
# type -t guard in install_power (#42); diagnostic calls are guarded by
# || true, so diagnostics continue (may print command-not-found noise in
# incomplete checkouts).
source "$ROOT_DIR/lib/syscheck.sh" 2> /dev/null || true

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i      Install power optimization profiles & quirks (default)"
    echo "  --check, -c        Check power management status, mem_sleep & ASPM"
    echo "  --uninstall, -u    Uninstall power management profiles & restore defaults"
    echo "  --dry-run, -n      Preview changes without modifying the system"
    echo "  --allow-unverified Allow mutation on unverified (non-Chell) hardware (env: CROS_ENABLEMENT_ALLOW_UNVERIFIED=1)"
    echo "  --help, -h         Show this help message"
}

check_power_status() {
    log_section "HP Chromebook 13 G1 Power Management & Modern Standby Status"
    check_dmi_board || true

    local mem_sleep
    mem_sleep=$(cat /sys/power/mem_sleep 2> /dev/null || echo "unknown")
    log_info "Supported mem_sleep modes: $mem_sleep"
    local mem_sleep_default="${mem_sleep##*[}"
    mem_sleep_default="${mem_sleep_default%]*}"
    if [[ "$mem_sleep" == *"s2idle"* ]]; then
        log_success "  S0ix Modern Standby (s2idle) is available (default: $mem_sleep_default)."
    else
        log_warn "  S0ix (s2idle) is not advertised by /sys/power/mem_sleep; check firmware settings."
    fi

    log_info "PCIe ASPM Policy:"
    local aspm_policy
    aspm_policy=$(cat /sys/module/pcie_aspm/parameters/policy 2> /dev/null || echo "unknown")
    log_info "  Current ASPM Policy: $aspm_policy"

    log_info "Active Power Management Daemons:"
    if systemctl is-active --quiet thermald 2> /dev/null; then
        log_success "  thermald is active (Intel Thermal Management)."
    else
        log_warn "  thermald is not running. Consider installing thermald."
    fi

    if systemctl is-active --quiet tlp 2> /dev/null; then
        log_success "  tlp is active."
    fi
}

uninstall_power() {
    log_section "Uninstalling Power Optimization Profiles"
    rollback_component "power"

    # NOTE: do NOT restart systemd-logind here — with an active desktop session
    # it logs everyone out (session leader is lost on deserialization), which
    # appears as a system crash. The lid drop-in removal only takes effect at
    # the next boot/login anyway.
    if [ "${DRY_RUN:-0}" != "1" ]; then
        log_info "Reboot (or log out and back in) for the lid-switch change to take effect."
    fi
    log_success "Power optimization profiles removed."
}

install_power() {
    log_section "Installing Power & S0ix Optimizations for HP Chromebook 13 G1 ($DISTRO_NAME)"

    # Mutation gate (#42): exact Chell only, unless --allow-unverified or
    # DRY_RUN. A missing syscheck helper fails closed.
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        return 1
    fi
    syscheck_require_mutation_allowed power || return 1

    # 1. Install thermald & TLP if supported
    log_step 1 4 "Checking power management packages for $DISTRO_FAMILY..."
    case "$DISTRO_FAMILY" in
        debian)
            install_packages thermald tlp
            ;;
        fedora)
            install_packages thermald tlp
            ;;
        arch)
            install_packages thermald tlp
            ;;
        suse)
            install_packages thermald tlp
            ;;
        *)
            log_info "Please ensure thermald and tlp are installed."
            ;;
    esac

    # 2. Deploy TLP configuration (Chell / Skylake-Y)
    log_step 2 4 "Deploying Chell (Skylake-Y) TLP profile..."
    local tlp_dst="/etc/tlp.d/99-hp-chell.conf"
    local tlp_src="$SCRIPT_DIR/tlp/99-hp-chell.conf"
    local tlp_old="/etc/tlp.d/99-hp-c640.conf"
    if [ -f "$tlp_src" ]; then
        backup_file_manifest_aware "$tlp_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $tlp_src -> $tlp_dst"
        else
            sudo mkdir -p /etc/tlp.d
            sudo install -D -m 0644 "$tlp_src" "$tlp_dst"
            log_success "Deployed $tlp_dst"
            # Clean up legacy c640 file if present (migrated to chell)
            if [ -f "$tlp_old" ] && [ "$tlp_old" != "$tlp_dst" ]; then
                backup_file_manifest_aware "$tlp_old" "power"
                sudo rm -f "$tlp_old" 2> /dev/null || true
                log_info "Removed legacy $tlp_old (migrated to $tlp_dst)"
            fi
        fi
    fi

    # 3. Deploy i915 / iwlwifi modprobe quirks (anti-blackscreen & ASPM) - Chell verified enable_psr=0 fbc=0 dc=0
    log_step 3 4 "Deploying GPU & Wi-Fi power quirks (anti-blackscreen & ASPM)..."
    local modprobe_dst="/etc/modprobe.d/99-hp-chell-power.conf"
    local modprobe_src="$SCRIPT_DIR/modprobe.d/99-hp-chell-power.conf"
    local modprobe_old="/etc/modprobe.d/99-hp-c640-power.conf"
    if [ -f "$modprobe_src" ]; then
        backup_file_manifest_aware "$modprobe_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $modprobe_src -> $modprobe_dst"
        else
            sudo install -D -m 0644 "$modprobe_src" "$modprobe_dst"
            log_success "Deployed $modprobe_dst"
            if [ -f "$modprobe_old" ] && [ "$modprobe_old" != "$modprobe_dst" ]; then
                backup_file_manifest_aware "$modprobe_old" "power"
                sudo rm -f "$modprobe_old" 2> /dev/null || true
                log_info "Removed legacy $modprobe_old"
            fi
        fi
    fi

    # Deploy logind lid switch rule
    local logind_dst="/etc/systemd/logind.conf.d/99-hp-chell-lid.conf"
    local logind_old="/etc/systemd/logind.conf.d/99-hp-c640-lid.conf"
    local logind_src="$SCRIPT_DIR/systemd/logind.conf.d/99-hp-chell-lid.conf"
    if [ -f "$logind_src" ]; then
        backup_file_manifest_aware "$logind_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $logind_src -> $logind_dst"
        else
            sudo mkdir -p /etc/systemd/logind.conf.d
            sudo install -D -m 0644 "$logind_src" "$logind_dst"
            log_success "Deployed $logind_dst"
            if [ -f "$logind_old" ] && [ "$logind_old" != "$logind_dst" ]; then
                backup_file_manifest_aware "$logind_old" "power"
                sudo rm -f "$logind_old" 2> /dev/null || true
                log_info "Removed legacy $logind_old"
            fi
        fi
    fi

    # 4. Deploy WirePlumber anti-pop configuration
    log_step 4 4 "Deploying WirePlumber anti-pop rule..."
    local wp_dst="/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
    local wp_src="$SCRIPT_DIR/wireplumber/50-disable-suspend.conf"
    if [ -f "$wp_src" ]; then
        backup_file_manifest_aware "$wp_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $wp_src -> $wp_dst"
        else
            sudo mkdir -p /etc/wireplumber/wireplumber.conf.d
            sudo install -D -m 0644 "$wp_src" "$wp_dst"
            log_success "Deployed $wp_dst"
        fi
    fi

    if [ "${DRY_RUN:-0}" != "1" ]; then
        # Record pre-install service state so uninstall can restore it.
        # Both captures must succeed before either unit is enabled: a
        # failed capture would leave installer-created state untracked.
        #
        # Why this gates instead of warn-and-continue (the pre-#54 m9
        # caller wrapped each capture with `|| log_warn ...` and carried
        # on): that reasoning was specific to the old `systemctl cat`
        # probe, where a capture failure meant the unit was absent, the
        # enable --now below would fail too, and there was no state to
        # record. On the #54 recording calls a confirmed-absent unit is
        # NOT a capture failure (it records was_enabled/was_active
        # false/false), so rc!=0 here means the state is unknown (bus
        # down, timeout, missing tooling) or the manifest cannot be
        # trusted — continuing could enable a unit whose prior state
        # rollback cannot restore. A corrupt manifest is normally
        # unreachable at this point (the bare backup_file_manifest_aware
        # calls above abort under set -e first), but the gate stays as
        # defense if every source file above was skipped. Enable
        # failures likewise propagate below instead of being hidden
        # behind `|| true` and a success banner.
        local svc_rc=0
        manifest_add_service "thermald" "power" || svc_rc=1
        manifest_add_service "tlp" "power" || svc_rc=1
        if [ "$svc_rc" -ne 0 ]; then
            log_error "Could not record the previous service state; thermald/tlp will NOT be enabled."
            return 1
        fi
        # Both enables are attempted (best-effort across the pair), but a
        # failure must propagate: claiming success while thermald/tlp are
        # not enabled would hide a broken install. There are no later
        # steps after the enables except the success section, so return 1
        # here, before it.
        local enable_rc=0
        sudo systemctl enable --now thermald 2> /dev/null || enable_rc=1
        sudo systemctl enable --now tlp 2> /dev/null || enable_rc=1
        if [ "$enable_rc" -ne 0 ]; then
            log_error "Failed to enable thermald/tlp (systemctl enable --now); power services may not be running. Check 'systemctl status thermald tlp'."
            return 1
        fi
    fi

    log_section "Power optimizations installed successfully! ⚡"
    echo "To test your S0ix Modern Standby health, run:"
    echo "    ./scripts/check-s0ix.sh"
}

ACTION="install"
while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --check | -c)
            ACTION="check"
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
        --help | -h)
            show_help
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
done

# Allow the hermetic tests to source the functions without running the CLI.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "$ACTION" in
        install)
            install_power
            ;;
        check)
            check_power_status
            ;;
        uninstall)
            uninstall_power
            ;;
    esac
fi
