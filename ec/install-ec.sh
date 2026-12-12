#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# ec/install-ec.sh - ChromeOS EC Tool & Battery Protection Installer for HP Chromebook 13 G1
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
source "$ROOT_DIR/lib/syscheck.sh"

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i                Install c640-ec-control utility (default)"
    echo "  --enable-battery-limit [PCT] Enable automatic battery protection service and sleep hook (default 90, range 20-95)"
    echo "  --battery-limit PCT          Set battery limit for next enable (implies --enable-battery-limit if service not yet enabled)"
    echo "  --enable-kbd-follow-idle     Enable optional keyboard backlight follow-screen-dim (user service, opt-in)"
    echo "  --uninstall, -u              Uninstall EC tools and services"
    echo "  --dry-run, -n                Preview steps without execution"
    echo "  --help, -h                   Show this help message"
}

install_ec_tools() {
    log_section "Installing ChromeOS EC Utilities for HP Chromebook 13 G1 ($DISTRO_NAME)"
    check_dmi_board || true

    local bin_dst="/usr/local/bin/c640-ec-control"
    local bin_src="$ROOT_DIR/scripts/c640-ec-control.sh"

    log_step 1 3 "Installing c640-ec-control to $bin_dst..."
    backup_file_manifest_aware "$bin_dst" "ec"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $bin_src -> $bin_dst"
    else
        sudo install -D -m 0755 "$bin_src" "$bin_dst"
        log_success "Installed $bin_dst"
    fi

    # Install runtime libraries required by c640-ec-control (logger + syscheck).
    # Without these the installed binary fails on every boot (missing libs).
    local lib_dst_dir="/usr/local/lib/c640-ec"
    log_step 2 3 "Installing runtime libraries to $lib_dst_dir..."
    local lib_files=("logger.sh" "syscheck.sh")
    for lib in "${lib_files[@]}"; do
        local lib_dst="$lib_dst_dir/$lib"
        backup_file_manifest_aware "$lib_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $ROOT_DIR/lib/$lib -> $lib_dst"
        else
            sudo install -D -m 0644 "$ROOT_DIR/lib/$lib" "$lib_dst"
            log_success "Installed $lib_dst"
        fi
    done

    # Deploy bundled ectool if the user placed one in ec/bin/ (optional)
    if [ -f "$ROOT_DIR/ec/bin/ectool" ]; then
        local ectool_dst="/usr/local/bin/ectool"
        backup_file_manifest_aware "$ectool_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $ROOT_DIR/ec/bin/ectool -> $ectool_dst"
        else
            sudo install -D -m 0755 "$ROOT_DIR/ec/bin/ectool" "$ectool_dst"
            log_success "Installed $ectool_dst"
        fi
    fi

    # Install udev rules for /dev/cros_ec and keyboard backlight
    local udev_dst="/etc/udev/rules.d/60-cros-ec.rules"
    local udev_kbd_dst="/etc/udev/rules.d/61-chromeos-kbd-backlight.rules"
    local udev_kbd_src="$SCRIPT_DIR/61-chromeos-kbd-backlight.rules"
    backup_file_manifest_aware "$udev_dst" "ec"
    backup_file_manifest_aware "$udev_kbd_dst" "ec"
    log_step 3 3 "Installing udev rules for /dev/cros_ec and kbd_backlight..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install 60-cros-ec.rules and 61-chromeos-kbd-backlight.rules"
    else
        sudo mkdir -p "$(dirname "$udev_dst")"
        echo 'KERNEL=="cros_ec", SUBSYSTEM=="misc", GROUP="plugdev", MODE="0660", TAG+="uaccess"' | sudo tee "$udev_dst" > /dev/null
        if [ -f "$udev_kbd_src" ]; then
            sudo install -D -m 0644 "$udev_kbd_src" "$udev_kbd_dst"
        else
            # Fallback inline if source missing (manual install)
            sudo mkdir -p "$(dirname "$udev_kbd_dst")"
            echo 'SUBSYSTEM=="leds", KERNEL=="chromeos::kbd_backlight", TAG+="uaccess", TAG+="seat"' | sudo tee "$udev_kbd_dst" > /dev/null
            echo 'SUBSYSTEM=="leds", KERNEL=="chromeos::kbd_backlight", GROUP="plugdev", MODE="0660"' | sudo tee -a "$udev_kbd_dst" > /dev/null
        fi

        # Ensure plugdev group exists and add user
        if ! getent group plugdev > /dev/null 2>&1; then
            sudo groupadd plugdev 2> /dev/null || true
        fi
        local real_user
        real_user="$(get_real_user)"
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            if id -u "$real_user" > /dev/null 2>&1; then
                local was_member=0
                id -nG "$real_user" 2> /dev/null | tr ' ' '\n' | grep -qx "plugdev" && was_member=1
                sudo usermod -aG plugdev "$real_user" || true
                manifest_add_group "plugdev" "$real_user" "ec" "$was_member"
            else
                log_warn "User '$real_user' does not exist; skipping plugdev membership."
            fi
        fi

        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=misc 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=leds 2> /dev/null || true
        [ -e /dev/cros_ec ] && sudo chmod 0660 /dev/cros_ec 2> /dev/null || true
        # 0660 via plugdev + uaccess for leds; persistent after reboot via udev,
        # transient chmod for immediate use. Requires re-login for new group.
        log_success "Configured udev access for /dev/cros_ec and chromeos::kbd_backlight."
        if [ -n "${real_user:-}" ] && [ "${was_member:-1}" = "0" ] 2> /dev/null; then
            log_warn "User '$real_user' added to plugdev; re-login or 'newgrp plugdev' required for kbd_backlight without sudo."
        fi
    fi

    log_section "c640-ec-control installed successfully! 🔋"
    echo "You can now run:"
    echo "    c640-ec-control status            # (legacy name, kept for compatibility)"
    echo "    c640-ec-control battery-limit 90  # binary retains c640 prefix for backward compat"
}

enable_battery_service() {
    local pct="${1:-90}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be 20-95 (got: $pct)."
        exit 1
    fi
    log_section "Enabling ${pct}% Battery Protection Service & Sleep Hook"
    local srv_dst="/etc/systemd/system/c640-battery-limit.service"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"
    local default_file="/etc/default/c640-battery-limit"

    # Deploy system-sleep hook for instant resume protection
    if [ -f "$sleep_src" ]; then
        backup_file_manifest_aware "$sleep_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
        else
            sudo install -D -m 0755 "$sleep_src" "$sleep_dst"
            log_success "Installed $sleep_dst (resume hook)"
        fi
    fi

    if [ -f "$srv_src" ]; then
        backup_file_manifest_aware "$srv_dst" "ec"
        backup_file_manifest_aware "$default_file" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Deploy and enable $srv_dst with BATTERY_LIMIT=$pct"
            log_dryrun "Write BATTERY_LIMIT=$pct to $default_file"
        else
            sudo install -D -m 0644 "$srv_src" "$srv_dst"
            # Preserve existing comments; update or add BATTERY_LIMIT
            if [ -f "$default_file" ] && grep -q "^BATTERY_LIMIT=" "$default_file" 2> /dev/null; then
                sudo sed -i "s/^BATTERY_LIMIT=.*/BATTERY_LIMIT=$pct/" "$default_file"
            else
                echo "BATTERY_LIMIT=$pct" | sudo tee -a "$default_file" > /dev/null
            fi
            # Ensure service reads the new limit
            manifest_add_service "c640-battery-limit.service" "ec"
            sudo systemctl daemon-reload
            sudo systemctl enable --now c640-battery-limit.service
            # One-shot eval to apply immediately without waiting 30s
            sudo /usr/local/bin/c640-ec-control battery-eval "$pct" 2> /dev/null || true
            log_success "${pct}% Battery protection service and resume hook enabled! (BATTERY_LIMIT=$pct in $default_file)"
            log_info "Check: cat /sys/class/power_supply/BAT0/charge_behaviour (expect [inhibit-charge] when >=${pct}%)"
            log_info "If charging past ${pct}%, discharge below ${pct}% then re-plug to test inhibit."
        fi
    fi
}

uninstall_ec_tools() {
    log_section "Uninstalling ChromeOS EC Utilities"
    # Hermetic-test seams (default: the real installed paths): test-only
    # seams for tests/ec-kbd-idle-test.sh, stripped by default sudo.
    local ec_control_bin="${CROS_EC_CONTROL_BIN:-/usr/local/bin/c640-ec-control}"
    local battery_unit_file="${CROS_BATTERY_LIMIT_UNIT_FILE:-/etc/systemd/system/c640-battery-limit.service}"
    if [ "${DRY_RUN:-0}" != "1" ]; then
        # Reset the EC charge behaviour only when the battery-limit
        # feature was actually opt-in enabled by this installer and is
        # currently enabled: its unit file is manifest-tracked
        # (enable_battery_service records it via
        # backup_file_manifest_aware), so manifest_has_target is the
        # tracked check, and is-enabled confirms it is live. rc=2
        # (corrupt manifest) is not tracked — never reset EC state on
        # an untrusted manifest; the rollback below fails loudly on it
        # anyway. Best-effort only: a failed reset warns and uninstall
        # continues (the tracked-file rollback below is the contract).
        local battery_has_rc=0
        manifest_has_target "$battery_unit_file" || battery_has_rc=$?
        if [ "$battery_has_rc" -eq 0 ] && sudo systemctl is-enabled c640-battery-limit.service > /dev/null 2>&1; then
            if [ -x "$ec_control_bin" ]; then
                if ! "$ec_control_bin" battery-full; then
                    log_warn "battery-full reset failed during uninstall; continuing (tracked-file rollback is authoritative)."
                fi
            else
                log_warn "Tracked battery-limit unit is enabled but $ec_control_bin is missing or not executable; skipping battery-full reset during uninstall."
            fi
            # Stop the tracked and currently enabled battery service
            # before rollback removes its unit (covers tracked installs
            # that predate the service-state record; rollback below
            # remains authoritative for the final state and re-enables
            # it if it was enabled before install). Untracked,
            # foreign, or currently disabled units are not disabled.
            local battery_disable_err=""
            if ! battery_disable_err="$(sudo systemctl disable --now c640-battery-limit.service 2>&1)"; then
                log_warn "Failed to disable c640-battery-limit.service during uninstall${battery_disable_err:+: $battery_disable_err}; continuing (tracked-file rollback is authoritative)."
            fi
        fi
        # Deliberately no fan-auto reset here: fan state is untracked
        # EC state, so resetting it would clobber manual choices even
        # when the fan features were never enabled (#47 E6).
        # Deliberately no explicit systemctl --user disable/rm for the
        # kbd-follow-idle service either: rollback_component below
        # restores tracked service state (including per-user services,
        # #47) and tracked files. Anything not tracked — a pre-existing
        # foreign user unit/script, or a service the user enabled
        # themselves — is left completely untouched.
    fi

    # Capture the rollback result (audio-pattern) instead of aborting
    # under set -e: group cleanup must still be attempted (it depends on
    # rollback having removed the udev rules), then propagate the rc.
    local rc=0
    rollback_component "ec" || rc=1
    local plugdev_user
    plugdev_user="$(get_real_user)"
    if [ "$plugdev_user" = "root" ]; then
        log_warn "Resolved user is root; skipping plugdev group cleanup during EC uninstall."
    fi
    remove_group_membership "plugdev" "$plugdev_user" "ec" || rc=1

    if [ "${DRY_RUN:-0}" != "1" ]; then
        # System daemon only: any per-user service state was already
        # restored by rollback_component, so uninstall makes no --user
        # calls of its own (#47). Capture a reload failure into rc
        # before the aggregate check below, instead of relying on
        # set -e (which a sourced set+e caller would not have).
        if ! sudo systemctl daemon-reload; then
            log_warn "Failed to reload systemd during EC uninstall after rollback; continuing to report the failure below."
            rc=1
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        log_error "EC rollback failed; some files may need manual restoration."
        return "$rc"
    fi
    log_success "EC utilities removed."
}

ACTION="install"
ENABLE_BATTERY=0
BATTERY_PCT="90"
ENABLE_KBD_FOLLOW=0

# CLI parsing/dispatch runs only when executed directly, so hermetic
# tests can source this file and call its functions (mirrors
# audio/install-audio.sh); conditioning the loop avoids re-indenting it.
while [ "${BASH_SOURCE[0]}" = "$0" ] && [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --enable-battery-limit)
            ENABLE_BATTERY=1
            # Optional numeric argument 20-95
            if [ -n "${2:-}" ] && [[ "$2" =~ ^[0-9]+$ ]]; then
                if [ "$2" -lt 20 ] || [ "$2" -gt 95 ]; then
                    log_error "--enable-battery-limit argument must be 20-95 (got: $2)"
                    exit 1
                fi
                BATTERY_PCT="$2"
                shift
            fi
            shift
            ;;
        --battery-limit)
            if [ -z "${2:-}" ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                log_error "--battery-limit requires a numeric argument 20-95"
                exit 1
            fi
            if [ "$2" -lt 20 ] || [ "$2" -gt 95 ]; then
                log_error "--battery-limit must be 20-95 (got: $2)"
                exit 1
            fi
            BATTERY_PCT="$2"
            ENABLE_BATTERY=1
            shift 2
            ;;
        --enable-kbd-follow-idle)
            ENABLE_KBD_FOLLOW=1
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

enable_kbd_follow_idle() {
    local unit_name="kbd-backlight-follow-idle.service"
    local src_dir="$SCRIPT_DIR/systemd/user"
    # Fallback to power/systemd/user if ec copy missing (canonical is power/)
    if [ ! -f "$src_dir/$unit_name" ] && [ -f "$ROOT_DIR/power/systemd/user/$unit_name" ]; then
        src_dir="$ROOT_DIR/power/systemd/user"
    fi
    local script_src="$SCRIPT_DIR/../power/kbd-follow-idle.sh"
    # Fallback to power/ if not in ec/systemd/user
    if [ ! -f "$script_src" ]; then
        script_src="$ROOT_DIR/power/kbd-follow-idle.sh"
    fi
    if [ ! -f "$script_src" ]; then
        log_error "kbd-follow-idle.sh not found at $script_src; cannot enable kbd-follow-idle."
        return 1
    fi
    # The unit is required: fail here, before user validation, any
    # backup/install and the dry-run preview, so a unit missing from
    # both locations above installs nothing.
    if [ ! -f "$src_dir/$unit_name" ]; then
        log_error "User unit $src_dir/$unit_name not found; refusing to enable kbd-follow-idle without it."
        return 1
    fi
    log_section "Enabling optional keyboard backlight follow-screen-dim (user service)"
    local real_user
    # Prefer the invoking user over any SUDO_USER-derived resolution
    # when not already root; via sudo (EUID=0) keep get_real_user.
    if [ "$EUID" -ne 0 ]; then
        real_user="$(id -un)"
    else
        real_user="$(get_real_user)"
    fi
    if [ -z "$real_user" ] || [ "$real_user" = "root" ]; then
        log_error "Unable to detect non-root user for kbd-follow-idle user service; refusing to enable it (run via sudo from your user)."
        return 1
    fi
    if ! [[ "$real_user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_error "Invalid username '$real_user' for kbd-follow-idle user service; refusing to enable it."
        return 1
    fi
    if ! id -u "$real_user" > /dev/null 2>&1; then
        log_error "User '$real_user' does not exist; cannot enable kbd-follow-idle."
        return 1
    fi
    local user_home
    user_home="$(getent passwd "$real_user" | cut -d: -f6)"
    if [ -z "$user_home" ] || [ ! -d "$user_home" ]; then
        log_error "Home for '$real_user' not found; cannot enable kbd-follow-idle."
        return 1
    fi
    local user_systemd_dir="$user_home/.config/systemd/user"
    local unit_dst="$user_systemd_dir/$unit_name"
    # Hermetic-test seam (default: the real installed path): test-only
    # seam for tests/ec-kbd-idle-test.sh, stripped by default sudo.
    local script_dst="${CROS_KBD_FOLLOW_IDLE_SCRIPT:-/usr/local/bin/kbd-follow-idle.sh}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Back up $unit_dst (user: $real_user), record its service state, install $script_dst and enable $unit_name for $real_user"
        return 0
    fi
    # Track the user unit and its pre-existing service state BEFORE
    # overwriting anything (#47): the file record is user-scoped (#48
    # schema, first backup wins) and the service record captures
    # was_enabled/was_active via the owner's bus (first record wins),
    # so uninstall restores both instead of clobbering them. An
    # unreachable bus records state_unknown rather than guessing.
    if ! backup_file_manifest_aware "$unit_dst" "ec" 0 "$real_user"; then
        log_error "Failed to back up/record $unit_dst; refusing to overwrite it."
        return 1
    fi
    if ! manifest_add_service_user "$unit_name" "ec" "$real_user"; then
        log_error "Failed to record pre-existing state of $unit_name for '$real_user'; refusing to overwrite it."
        return 1
    fi
    if ! sudo -u "$real_user" mkdir -p "$user_systemd_dir"; then
        log_error "Failed to create $user_systemd_dir for '$real_user'."
        return 1
    fi
    # Install script (track backup/manifest, as before)
    if ! backup_file_manifest_aware "$script_dst" "ec"; then
        log_error "Failed to back up/record $script_dst; refusing to overwrite it."
        return 1
    fi
    if ! sudo install -D -m 0755 "$script_src" "$script_dst"; then
        log_error "Failed to install $script_dst."
        return 1
    fi
    # Install user service (existence checked in the preconditions above)
    # Install as the owning user: install -D creates the dirs as
    # that user, replaces a destination symlink itself instead of
    # following it, and leaves the unit owned by the user. No
    # root-copy fallback: a failure here fails honestly.
    if ! sudo -u "$real_user" install -D -m 0644 "$src_dir/$unit_name" "$unit_dst"; then
        log_error "Failed to install $unit_dst."
        return 1
    fi
    # Address the owner's bus explicitly: sudo strips
    # XDG_RUNTIME_DIR, so set it for the target user's manager;
    # scrub any inherited DBUS_SESSION_BUS_ADDRESS so it cannot
    # point at the caller's bus instead.
    local real_uid
    real_uid="$(id -u "$real_user" 2> /dev/null)" || real_uid=""
    if ! [[ "$real_uid" =~ ^[0-9]+$ ]]; then
        log_error "Cannot determine UID for '$real_user'; cannot enable $unit_name. Tracked files remain in place, so a rerun is clean for files/enable — but note a rerun fixes the enable/files only: if the pre-install service state was captured as unknown, it remains unknown (first record wins) and uninstall will restore the unit file without changing its enabled/active state; if capture succeeded, rollback will restore the captured state."
        return 1
    fi
    local -a user_systemctl=(sudo -u "$real_user" env -u DBUS_SESSION_BUS_ADDRESS "XDG_RUNTIME_DIR=/run/user/$real_uid" systemctl --user)
    if ! "${user_systemctl[@]}" daemon-reload; then
        log_error "Failed to reload the user systemd manager for '$real_user'. Ensure '$real_user' is logged in / the user manager is running, then rerun to enable $unit_name. Tracked files remain in place, so a rerun is clean — but note a rerun fixes the enable/files only: if the pre-install service state was captured as unknown, it remains unknown (first record wins), so uninstall will restore the unit file without changing its enabled/active state; if capture succeeded, rollback will restore it."
        return 1
    fi
    if ! "${user_systemctl[@]}" enable --now "$unit_name"; then
        log_error "Failed to enable+start $unit_name for '$real_user'. Ensure '$real_user' is logged in / the user manager is running (check: sudo -u $real_user env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$real_uid systemctl --user status $unit_name), then rerun. Tracked files remain in place, so a rerun is clean — but note a rerun fixes the enable/files only: if the pre-install service state was captured as unknown, it remains unknown (first record wins), so uninstall will restore the unit file without changing its enabled/active state; if capture succeeded, rollback will restore it."
        return 1
    fi
    log_success "Keyboard follow-idle enabled (opt-in). Disable: systemctl --user disable --now kbd-backlight-follow-idle.service"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "$ACTION" in
        install)
            install_ec_tools
            if [ "$ENABLE_BATTERY" = "1" ]; then
                enable_battery_service "$BATTERY_PCT"
            fi
            if [ "$ENABLE_KBD_FOLLOW" = "1" ]; then
                enable_kbd_follow_idle || exit "$?"
            fi
            ;;
        uninstall)
            uninstall_ec_tools
            ;;
    esac
fi
