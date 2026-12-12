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
# Tolerant source: --help must keep working in incomplete checkouts
# missing lib/syscheck.sh. Install paths still fail closed via the
# type -t guards in install_ec_tools and the EC sub-installers (#42).
source "$ROOT_DIR/lib/syscheck.sh" 2> /dev/null || true

# Print the normalized (decimal) battery-limit percentage for $1, or
# return 1. The length-bounded digit regex runs BEFORE any arithmetic
# test: a huge digit string would overflow [ -lt ]/[ -gt ] (rc 2,
# which an || chain can misread as a range failure pass). The 10#
# prefix then forces decimal so leading zeros are never octal.
battery_pct_normalize() {
    local raw="${1:-}"
    if ! [[ "$raw" =~ ^[0-9]{1,3}$ ]]; then
        return 1
    fi
    local norm=$((10#$raw))
    if [ "$norm" -lt 20 ] || [ "$norm" -gt 95 ]; then
        return 1
    fi
    printf '%s\n' "$norm"
}

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i                Install c640-ec-control utility (default)"
    echo "  --enable-battery-limit [PCT] Enable automatic battery protection service and sleep hook (default 90, range 20-95)"
    echo "  --battery-limit PCT          Set battery limit (implies --enable-battery-limit: enables service, or restarts running daemon with new limit)"
    echo "  --enable-kbd-follow-idle     Enable optional keyboard backlight follow-screen-dim (user service, opt-in)"
    echo "  --uninstall, -u              Uninstall EC tools and services"
    echo "  --dry-run, -n                Preview steps without execution"
    echo "  --allow-unverified           Allow mutation on unverified (non-Chell) hardware (env: CROS_ENABLEMENT_ALLOW_UNVERIFIED=1)"
    echo "  --help, -h                   Show this help message"
}

install_ec_tools() {
    log_section "Installing ChromeOS EC Utilities for HP Chromebook 13 G1 ($DISTRO_NAME)"
    # Mutation gate (#42): exact Chell only, unless --allow-unverified or
    # DRY_RUN. A missing syscheck helper fails closed. The battery-limit
    # and kbd-follow sub-installers repeat this gate as defense in depth
    # (a second call on already-gated hardware passes/warns again; the
    # dispatch below also exits before them if this call fails).
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        return 1
    fi
    syscheck_require_mutation_allowed ec || return 1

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
    echo "    c640-ec-control battery-limit 90  # binary retains c640 prefix for backward compat; one-shot evaluation only — does not persist (use install-ec.sh --enable-battery-limit PCT to persist)"
}

enable_battery_service() {
    local pct_raw="${1:-90}"
    # Mutation gate (#42, defense in depth; see install_ec_tools): exact
    # Chell only, unless --allow-unverified or DRY_RUN. Missing helper
    # fails closed.
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        return 1
    fi
    syscheck_require_mutation_allowed ec || return 1
    local pct=""
    if ! pct="$(battery_pct_normalize "$pct_raw")"; then
        log_error "Battery limit must be 20-95 (got: $pct_raw)."
        exit 1
    fi
    log_section "Enabling ${pct}% Battery Protection Service & Sleep Hook"
    local srv_dst="/etc/systemd/system/c640-battery-limit.service"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"
    local default_file="/etc/default/c640-battery-limit"
    local canonical_count=""
    local total_count=""
    local verify_ok=1
    local advisory_ok=1
    local success_suffix=""

    # Preflight BEFORE any backup/mutation: both sources must exist,
    # so a broken tree can never leave a partial install behind.
    if [ ! -f "$srv_src" ]; then
        log_error "Battery service unit $srv_src not found; refusing partial install"
        return 1
    fi
    if [ ! -f "$sleep_src" ]; then
        log_error "Sleep hook $sleep_src not found; refusing partial install"
        return 1
    fi

    # Deploy system-sleep hook for instant resume protection
    backup_file_manifest_aware "$sleep_dst" "ec"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
    else
        if ! sudo install -D -m 0755 "$sleep_src" "$sleep_dst"; then
            log_error "Resume hook not installed to $sleep_dst; partial install — re-run installer or manually: sudo install -D -m 0755 $sleep_src $sleep_dst"
            return 1
        fi
        log_success "Installed $sleep_dst (resume hook)"
    fi

    backup_file_manifest_aware "$srv_dst" "ec"
    backup_file_manifest_aware "$default_file" "ec"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Deploy and enable $srv_dst with BATTERY_LIMIT=$pct"
        log_dryrun "Write BATTERY_LIMIT=$pct to $default_file"
    else
        if ! sudo install -D -m 0644 "$srv_src" "$srv_dst"; then
            log_error "Battery service unit not installed to $srv_dst; partial install — re-run installer or manually: sudo install -D -m 0644 $srv_src $srv_dst"
            return 1
        fi
        # Normalize the EnvFile: strip EVERY existing BATTERY_LIMIT
        # line (including indented/duplicated ones the old ^-anchored
        # sed missed), then append exactly one canonical line. The
        # leading newline kills glue onto a last line that lacks a
        # trailing newline. Readback goes through sudo grep so this
        # also works when sudo remaps the path (test harness).
        if sudo test -f "$default_file"; then
            if ! sudo sed -i -E '/^[[:space:]]*BATTERY_LIMIT[[:space:]]*=/d' "$default_file"; then
                log_error "BATTERY_LIMIT=$pct not written to $default_file (existing entries could not be removed); partial install — re-run installer or manually: sudo sed -i -E '/^[[:space:]]*BATTERY_LIMIT[[:space:]]*=/d' $default_file && printf '\nBATTERY_LIMIT=$pct\n' | sudo tee -a $default_file"
                return 1
            fi
        fi
        if ! printf '\nBATTERY_LIMIT=%s\n' "$pct" | sudo tee -a "$default_file" > /dev/null; then
            log_error "BATTERY_LIMIT=$pct not written to $default_file; partial install — re-run installer or manually: printf '\nBATTERY_LIMIT=$pct\n' | sudo tee -a $default_file"
            return 1
        fi
        if ! sudo chmod 0644 "$default_file"; then
            log_error "BATTERY_LIMIT=$pct written to $default_file but mode could not be set to 0644; partial install — re-run installer or manually: sudo chmod 0644 $default_file"
            return 1
        fi
        canonical_count="$(sudo grep -c -E "^BATTERY_LIMIT=${pct}$" "$default_file" 2> /dev/null || true)"
        total_count="$(sudo grep -c -E '^[[:space:]]*BATTERY_LIMIT[[:space:]]*=' "$default_file" 2> /dev/null || true)"
        if [ "$canonical_count" != "1" ] || [ "$total_count" != "1" ]; then
            log_error "BATTERY_LIMIT=$pct written to $default_file but readback found canonical=$canonical_count total=$total_count (expected 1/1); partial install — re-run installer or manually: sudo sed -i -E '/^[[:space:]]*BATTERY_LIMIT[[:space:]]*=/d' $default_file && printf '\nBATTERY_LIMIT=$pct\n' | sudo tee -a $default_file && sudo chmod 0644 $default_file"
            return 1
        fi
        # Record pre-install service state BEFORE enabling: the
        # manifest is first-record-wins, so was_enabled/was_active
        # must snapshot the state before this install enables the
        # unit, or rollback would restore the wrong state.
        manifest_add_service "c640-battery-limit.service" "ec"
        if ! sudo systemctl daemon-reload; then
            log_error "BATTERY_LIMIT=$pct written to $default_file but daemon-reload failed; partial install — re-run installer or manually: sudo systemctl daemon-reload"
            return 1
        fi
        # Always enable: an active-but-disabled unit must not survive
        # install (it would not start on next boot). Plain enable
        # does not start yet; the branch below (re)starts with the
        # new limit. No restart is issued if this enable fails.
        if ! sudo systemctl enable c640-battery-limit.service; then
            log_error "BATTERY_LIMIT=$pct written to $default_file but service not enabled; enable manually: sudo systemctl enable c640-battery-limit"
            return 1
        fi
        # Ensure service reads the new limit. The daemon captures
        # BATTERY_LIMIT at startup (ExecStart argument), and
        # `enable --now` does not restart an already-active unit,
        # so restart when active; otherwise that daemon keeps
        # enforcing the old percentage while the resume hook reads
        # the new file. The (re)started daemon evaluates
        # immediately at startup; the advisory battery-eval after
        # the settle verify below is observability only and
        # never gates install success.
        if systemctl is-active --quiet c640-battery-limit.service; then
            if ! sudo systemctl restart c640-battery-limit.service; then
                log_error "BATTERY_LIMIT=$pct written to $default_file but daemon not restarted with the new limit; restart manually: systemctl restart c640-battery-limit"
                return 1
            fi
        elif ! sudo systemctl enable --now c640-battery-limit.service; then
            log_error "BATTERY_LIMIT=$pct written to $default_file but daemon not started with the new limit; start manually: systemctl enable --now c640-battery-limit"
            return 1
        fi
        # Settle, then verify BOTH running and enabled before any
        # success claim: a unit that crashes right after start
        # reports rc 0 from (re)start but is not actually running.
        sleep 2
        verify_ok=1
        systemctl is-active --quiet c640-battery-limit.service || verify_ok=0
        systemctl is-enabled --quiet c640-battery-limit.service || verify_ok=0
        if [ "$verify_ok" != "1" ]; then
            log_error "BATTERY_LIMIT=$pct written to $default_file but daemon is not running and enabled with the new limit after (re)start; enable manually: sudo systemctl enable c640-battery-limit; restart manually: sudo systemctl restart c640-battery-limit"
            return 1
        fi
        # Advisory only: surface whether a backend confirms the
        # charge state right now. The daemon keeps retrying even
        # if this fails, so it warns (with a success-banner suffix)
        # but must not fail the install.
        if ! sudo /usr/local/bin/c640-ec-control battery-eval "$pct"; then
            advisory_ok=0
            log_warn "Advisory check did not confirm charge state at install time; the daemon is running with the new limit and will keep retrying — see journalctl -u c640-battery-limit"
        fi
        if [ "$advisory_ok" != "1" ]; then
            success_suffix=" (charge state NOT yet confirmed by advisory check; daemon running with new limit and retrying)"
        fi
        log_success "${pct}% Battery protection service and resume hook enabled! (BATTERY_LIMIT=$pct in $default_file; daemon running with the new limit)${success_suffix}"
        log_info "Check: cat /sys/class/power_supply/BAT0/charge_behaviour (expect [inhibit-charge] once ON AC at/above ${pct}% if kernel exposes charge_behaviour)"
        log_info "If charging past ${pct}%, discharge below ${pct}% then re-plug to test inhibit."
    fi
}

uninstall_ec_tools() {
    log_section "Uninstalling ChromeOS EC Utilities"
    local disable_failed=0
    local rollback_failed=0
    local daemon_reload_failed=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        if [ -x "/usr/local/bin/c640-ec-control" ]; then
            /usr/local/bin/c640-ec-control battery-full 2> /dev/null || true
            /usr/local/bin/c640-ec-control fan-auto 2> /dev/null || true
        fi
        # Capture the result (no silent swallow): on failure we keep
        # rolling back the files, then report a partial removal.
        if ! sudo systemctl disable --now c640-battery-limit.service; then
            disable_failed=1
        fi
        # Optional kbd follow idle cleanup (user service, not tracked in manifest)
        local real_user
        real_user="$(get_real_user)"
        if [ -n "$real_user" ]; then
            sudo -u "$real_user" systemctl --user disable --now kbd-backlight-follow-idle.service 2> /dev/null || true
            local user_sd
            user_sd="$(getent passwd "$real_user" | cut -d: -f6)/.config/systemd/user/kbd-backlight-follow-idle.service"
            [ -f "$user_sd" ] && rm -f "$user_sd" 2> /dev/null || true
            sudo rm -f /usr/local/bin/kbd-follow-idle.sh 2> /dev/null || true
        fi
    fi

    # Capture rollback/daemon-reload too: under set -e a bare call here
    # would exit before the partial-removal guidance below. The ||
    # context also suppresses set -e inside rollback_component, so its
    # cleanup steps still run after an internal failure.
    rollback_component "ec" || rollback_failed=1
    remove_group_membership "plugdev" "$(get_real_user)" "ec"

    if [ "${DRY_RUN:-0}" != "1" ]; then
        sudo systemctl daemon-reload || daemon_reload_failed=1
        # Reload user daemon if kbd follow was enabled
        sudo -u "$(get_real_user)" systemctl --user daemon-reload 2> /dev/null || true
    fi
    if [ "$disable_failed" = "1" ] || [ "$rollback_failed" = "1" ] || [ "$daemon_reload_failed" = "1" ]; then
        log_error "EC utilities partially removed (disable/rollback/daemon-reload may have failed): disable manually: sudo systemctl disable --now c640-battery-limit.service; sudo systemctl daemon-reload"
        return 1
    fi
    log_success "EC utilities removed."
}

ACTION="install"
ENABLE_BATTERY=0
BATTERY_PCT="90"
ENABLE_KBD_FOLLOW=0

while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --enable-battery-limit)
            ENABLE_BATTERY=1
            # Optional numeric argument 20-95. Any all-digits $2 is
            # consumed and validated (length-bounded regex before
            # arithmetic), so a huge digit string errors here
            # instead of falling through to "Unknown option". A
            # non-numeric $2 is left for the next loop iteration
            # (no-arg default behavior).
            if [ -n "${2:-}" ] && [[ "$2" =~ ^[0-9]+$ ]]; then
                if ! BATTERY_PCT="$(battery_pct_normalize "$2")"; then
                    log_error "--enable-battery-limit argument must be 20-95 (got: $2)"
                    exit 1
                fi
                shift
            fi
            shift
            ;;
        --battery-limit)
            if [ -z "${2:-}" ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                log_error "--battery-limit requires a numeric argument 20-95"
                exit 1
            fi
            if ! BATTERY_PCT="$(battery_pct_normalize "$2")"; then
                log_error "--battery-limit must be 20-95 (got: $2)"
                exit 1
            fi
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

enable_kbd_follow_idle() {
    # Mutation gate (#42, defense in depth; see install_ec_tools): exact
    # Chell only, unless --allow-unverified or DRY_RUN. Missing helper
    # fails closed.
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        return 1
    fi
    syscheck_require_mutation_allowed ec || return 1
    local src_dir="$SCRIPT_DIR/systemd/user"
    # Fallback to power/systemd/user if ec copy missing (canonical is power/)
    if [ ! -f "$src_dir/kbd-backlight-follow-idle.service" ] && [ -f "$ROOT_DIR/power/systemd/user/kbd-backlight-follow-idle.service" ]; then
        src_dir="$ROOT_DIR/power/systemd/user"
    fi
    local script_src="$SCRIPT_DIR/../power/kbd-follow-idle.sh"
    # Fallback to power/ if not in ec/systemd/user
    if [ ! -f "$script_src" ]; then
        script_src="$ROOT_DIR/power/kbd-follow-idle.sh"
    fi
    if [ ! -f "$script_src" ]; then
        log_warn "kbd-follow-idle.sh not found; skip."
        return 0
    fi
    log_section "Enabling optional keyboard backlight follow-screen-dim (user service)"
    local real_user
    real_user="$(get_real_user)"
    if [ -z "$real_user" ] || [ "$real_user" = "root" ]; then
        log_warn "Unable to detect non-root user for kbd-follow-idle user service; skipping (run via sudo from your user)."
        return 0
    fi
    if ! id -u "$real_user" > /dev/null 2>&1; then
        log_warn "User '$real_user' does not exist; skipping kbd-follow-idle."
        return 0
    fi
    local user_home
    user_home="$(getent passwd "$real_user" | cut -d: -f6)"
    if [ -z "$user_home" ] || [ ! -d "$user_home" ]; then
        log_warn "Home for '$real_user' not found; skipping."
        return 0
    fi
    local user_systemd_dir="$user_home/.config/systemd/user"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install kbd-follow-idle.sh and enable user service"
        return 0
    fi
    sudo -u "$real_user" mkdir -p "$user_systemd_dir" 2> /dev/null || mkdir -p "$user_systemd_dir" 2> /dev/null || true
    # Install script to /usr/local/bin (track backup/manifest)
    backup_file_manifest_aware "/usr/local/bin/kbd-follow-idle.sh" "ec"
    sudo install -D -m 0755 "$script_src" /usr/local/bin/kbd-follow-idle.sh
    # Install user service if present
    if [ -f "$src_dir/kbd-backlight-follow-idle.service" ]; then
        sudo -u "$real_user" mkdir -p "$user_systemd_dir"
        # Use manual cp to user dir (systemd --user)
        if [ -w "$user_systemd_dir" ]; then
            cp "$src_dir/kbd-backlight-follow-idle.service" "$user_systemd_dir/" 2> /dev/null || sudo cp "$src_dir/kbd-backlight-follow-idle.service" "$user_systemd_dir/"
        else
            sudo -u "$real_user" cp "$src_dir/kbd-backlight-follow-idle.service" "$user_systemd_dir/" 2> /dev/null || true
        fi
        sudo -u "$real_user" systemctl --user daemon-reload 2> /dev/null || true
        sudo -u "$real_user" systemctl --user enable --now kbd-backlight-follow-idle.service 2> /dev/null || log_warn "Enable user service requires re-login: systemctl --user enable --now kbd-backlight-follow-idle.service"
        log_success "Keyboard follow-idle enabled (opt-in). Disable: systemctl --user disable --now kbd-backlight-follow-idle.service"
    fi
}

case "$ACTION" in
    install)
        # Plain call on purpose: set -e stays active inside
        # install_ec_tools. Wrapping it in || exit, if, or a pipeline
        # would put it in a tested context and swallow interior
        # failures. set -e at top level already aborts when the
        # mutation gate inside returns 1.
        install_ec_tools
        if [ "$ENABLE_BATTERY" = "1" ]; then
            enable_battery_service "$BATTERY_PCT"
        fi
        if [ "$ENABLE_KBD_FOLLOW" = "1" ]; then
            enable_kbd_follow_idle
        fi
        ;;
    uninstall)
        uninstall_ec_tools
        ;;
esac
