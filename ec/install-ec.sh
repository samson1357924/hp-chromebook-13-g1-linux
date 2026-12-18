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

# Install locations, overridable so hermetic tests (or a relocated package)
# can neutralize the real system paths.
EC_CONTROL_BIN="${CROS_EC_CONTROL_BIN:-/usr/local/bin/c640-ec-control}"
EC_LIB_DIR="${CROS_EC_LIB_DIR:-/usr/local/lib/c640-ec}"
EC_KBD_FOLLOW_SCRIPT="${CROS_EC_KBD_FOLLOW_SCRIPT:-/usr/local/bin/kbd-follow-idle.sh}"
EC_ETOOL_BIN="${CROS_EC_ETOOL_BIN:-/usr/local/bin/ectool}"
EC_UDEV_RULE="${CROS_EC_UDEV_RULE:-/etc/udev/rules.d/60-cros-ec.rules}"
EC_UDEV_KBD_RULE="${CROS_EC_UDEV_KBD_RULE:-/etc/udev/rules.d/61-chromeos-kbd-backlight.rules}"
EC_BATTERY_SERVICE="${CROS_EC_BATTERY_SERVICE:-/etc/systemd/system/c640-battery-limit.service}"
EC_SLEEP_HOOK="${CROS_EC_SLEEP_HOOK:-/usr/lib/systemd/system-sleep/c640-ec-sleep.sh}"
EC_BATTERY_DEFAULT="${CROS_EC_BATTERY_DEFAULT:-/etc/default/c640-battery-limit}"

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

    local bin_dst="$EC_CONTROL_BIN"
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
    local lib_dst_dir="$EC_LIB_DIR"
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
        local ectool_dst="$EC_ETOOL_BIN"
        backup_file_manifest_aware "$ectool_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $ROOT_DIR/ec/bin/ectool -> $ectool_dst"
        else
            sudo install -D -m 0755 "$ROOT_DIR/ec/bin/ectool" "$ectool_dst"
            log_success "Installed $ectool_dst"
        fi
    fi

    # Install udev rules for /dev/cros_ec and keyboard backlight
    local udev_dst="$EC_UDEV_RULE"
    local udev_kbd_dst="$EC_UDEV_KBD_RULE"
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
        local group_failed=0
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            if id -u "$real_user" > /dev/null 2>&1; then
                local was_member=0 had_record=0 rec_rc=0 qrc=0
                manifest_group_recorded "plugdev" "$real_user" "ec" || rec_rc=$?
                case "$rec_rc" in
                    0) had_record=1 ;;
                    1) had_record=0 ;;
                    *)
                        log_error "Cannot trust the recorded plugdev state; not changing '$real_user' membership."
                        group_failed=1
                        ;;
                esac
                if [ "$group_failed" -eq 0 ] && [ "$had_record" -eq 1 ]; then
                    # A valid record already exists: first record wins, so
                    # manifest_add_group below short-circuits without
                    # needing a live snapshot. Skip the id -nG query (a
                    # transient lookup failure must not break a reinstall);
                    # was_member is a dummy here (1 also keeps the
                    # "added to plugdev" re-login warning below from firing
                    # for a membership this run did not newly create).
                    # usermod still runs below to re-assert membership.
                    was_member=1
                elif [ "$group_failed" -eq 0 ]; then
                    group_contains_member "plugdev" "$real_user" || qrc=$?
                    if [ "$qrc" -eq 2 ]; then
                        log_error "Cannot determine whether '$real_user' is already in plugdev; not changing membership."
                        group_failed=1
                    elif [ "$qrc" -eq 0 ]; then
                        was_member=1
                    else
                        was_member=0
                    fi
                fi
                if [ "$group_failed" -eq 0 ]; then
                    # Persist the pre-install state BEFORE mutating: if the
                    # record cannot be written there is nothing for uninstall
                    # to undo, so do not change the group at all.
                    if ! manifest_add_group "plugdev" "$real_user" "ec" "$was_member"; then
                        log_error "Failed to record plugdev membership state; not adding '$real_user' to plugdev."
                        group_failed=1
                    elif ! sudo usermod -aG plugdev "$real_user"; then
                        log_error "Failed to add '$real_user' to plugdev."
                        group_failed=1
                        # Undo only a record this run created: an older
                        # record describes a membership that may exist.
                        if [ "$had_record" -eq 0 ]; then
                            if ! manifest_remove_group_record "plugdev" "$real_user" "ec"; then
                                log_warn "Could not remove the just-written group record; uninstall may retry the removal."
                            fi
                        fi
                    fi
                fi
            elif getent passwd "$real_user" > /dev/null 2>&1; then
                # id failed but the user EXISTS: an NSS/lookup failure, not
                # a missing user. Treat as unknown so install fails closed.
                log_error "Cannot determine the UID of '$real_user' although a passwd entry exists; not changing plugdev membership."
                group_failed=1
            else
                log_warn "User '$real_user' does not exist; skipping plugdev membership."
            fi
        fi

        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=misc 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=leds 2> /dev/null || true
        [ -e /dev/cros_ec ] && sudo chmod 0660 /dev/cros_ec 2> /dev/null || true
        if [ "${group_failed:-0}" -ne 0 ]; then
            log_error "Files and udev rules were installed, but plugdev membership is incomplete; rerun after fixing the error above."
            return 1
        fi
        # 0660 via plugdev + uaccess for leds; persistent after reboot via udev,
        # transient chmod for immediate use. Requires re-login for new group.
        # Only announced on the success path: a failed group step above must
        # not be reported as configured udev access.
        log_success "Configured udev access for /dev/cros_ec and chromeos::kbd_backlight."
        if [ -n "${real_user:-}" ] && [ "${group_failed:-0}" -eq 0 ] && [ "${was_member:-1}" = "0" ]; then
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
    # Mutation gate (#42, defense in depth; see install_ec_tools): exact
    # Chell only, unless --allow-unverified or DRY_RUN. Missing helper
    # fails closed.
    if [ "$(type -t syscheck_require_mutation_allowed 2> /dev/null)" != "function" ]; then
        log_error "syscheck_require_mutation_allowed helper missing (lib/syscheck.sh); refusing to mutate unverified system."
        return 1
    fi
    syscheck_require_mutation_allowed ec || return 1
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be 20-95 (got: $pct)."
        exit 1
    fi
    log_section "Enabling ${pct}% Battery Protection Service & Sleep Hook"
    local srv_dst="$EC_BATTERY_SERVICE"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="$EC_SLEEP_HOOK"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"
    local default_file="$EC_BATTERY_DEFAULT"

    # B4: preflight service capture before deploying any optional battery
    # artifacts or committing ownership. Fail closed on unsupported state or
    # unverified absence.
    if [ -f "$srv_src" ]; then
        if ! manifest_add_service "c640-battery-limit.service" "ec" "capture"; then
            log_error "Battery service state capture failed; refusing to deploy battery artifacts or record ownership."
            exit 1
        fi
    fi

    # Deploy/record optional battery artifacts only after preflight
    # succeeds. Mark records deploy_pending until deployment completes so a
    # failed install cannot leave normal ownership that deletes a user-
    # created replacement (B1/B4).
    if [ -f "$sleep_src" ]; then
        CROS_MANIFEST_DEPLOY_PENDING=1
        export CROS_MANIFEST_DEPLOY_PENDING
        if ! backup_file_manifest_aware "$sleep_dst" "ec"; then
            unset CROS_MANIFEST_DEPLOY_PENDING
            log_error "Failed to back up/record $sleep_dst; refusing to overwrite it."
            exit 1
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
            manifest_clear_deploy_pending "ec" "" "" "$sleep_dst" "" || true
            unset CROS_MANIFEST_DEPLOY_PENDING
        else
            if ! sudo install -D -m 0755 "$sleep_src" "$sleep_dst"; then
                unset CROS_MANIFEST_DEPLOY_PENDING
                log_error "Failed to install $sleep_dst. A pending deploy record may remain for reconciliation by uninstall."
                exit 1
            fi
            if ! manifest_clear_deploy_pending "ec" "" "" "$sleep_dst" ""; then
                unset CROS_MANIFEST_DEPLOY_PENDING
                log_error "Failed to clear deploy_pending for $sleep_dst after install; refusing to continue with stale pending marker."
                exit 1
            fi
            unset CROS_MANIFEST_DEPLOY_PENDING
            log_success "Installed $sleep_dst (resume hook)"
        fi
    fi

    if [ -f "$srv_src" ]; then
        # Commit captured service baseline atomically with the first file
        # ownership record (B1/B4), marked deploy_pending until complete.
        CROS_MANIFEST_DEPLOY_PENDING=1
        CROS_MANIFEST_COMMIT_CAPTURED_SERVICE=1
        export CROS_MANIFEST_DEPLOY_PENDING CROS_MANIFEST_COMMIT_CAPTURED_SERVICE
        if ! backup_file_manifest_aware "$srv_dst" "ec"; then
            unset CROS_MANIFEST_COMMIT_CAPTURED_SERVICE CROS_MANIFEST_DEPLOY_PENDING
            log_error "Failed to back up/record $srv_dst; refusing to overwrite it."
            exit 1
        fi
        unset CROS_MANIFEST_COMMIT_CAPTURED_SERVICE
        if ! backup_file_manifest_aware "$default_file" "ec"; then
            unset CROS_MANIFEST_DEPLOY_PENDING
            log_error "Failed to back up/record $default_file; refusing to overwrite it. A pending deploy record may remain for reconciliation by uninstall."
            exit 1
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Deploy and enable $srv_dst with BATTERY_LIMIT=$pct"
            log_dryrun "Write BATTERY_LIMIT=$pct to $default_file"
            manifest_clear_deploy_pending "ec" "" "c640-battery-limit.service" "$srv_dst" "$default_file" || true
            unset CROS_MANIFEST_DEPLOY_PENDING
        else
            if ! sudo install -D -m 0644 "$srv_src" "$srv_dst"; then
                unset CROS_MANIFEST_DEPLOY_PENDING
                log_error "Failed to install $srv_dst. A pending deploy record may remain for reconciliation by uninstall."
                exit 1
            fi
            # Preserve existing comments; update or add BATTERY_LIMIT
            if [ -f "$default_file" ] && grep -q "^BATTERY_LIMIT=" "$default_file" 2> /dev/null; then
                if ! sudo sed -i "s/^BATTERY_LIMIT=.*/BATTERY_LIMIT=$pct/" "$default_file"; then
                    unset CROS_MANIFEST_DEPLOY_PENDING
                    log_error "Failed to update $default_file. A pending deploy record may remain for reconciliation by uninstall."
                    exit 1
                fi
            else
                if ! printf '%s\n' "BATTERY_LIMIT=$pct" | sudo tee -a "$default_file" > /dev/null; then
                    unset CROS_MANIFEST_DEPLOY_PENDING
                    log_error "Failed to write $default_file. A pending deploy record may remain for reconciliation by uninstall."
                    exit 1
                fi
            fi
            # Service/unit/default files are in place; clear pending before
            # service mutation so rollback sees normal records if enable fails.
            if ! manifest_clear_deploy_pending "ec" "" "c640-battery-limit.service" "$srv_dst" "$default_file"; then
                unset CROS_MANIFEST_DEPLOY_PENDING
                log_error "Failed to clear deploy_pending for c640-battery-limit.service after file deployment; refusing to enable/start with stale pending marker."
                exit 1
            fi
            unset CROS_MANIFEST_DEPLOY_PENDING
            # Ensure service reads the new limit
            sudo systemctl daemon-reload
            sudo systemctl enable --now c640-battery-limit.service
            # One-shot eval to apply immediately without waiting 30s
            sudo "$EC_CONTROL_BIN" battery-eval "$pct" 2> /dev/null || true
            log_success "${pct}% Battery protection service and resume hook enabled! (BATTERY_LIMIT=$pct in $default_file)"
            log_info "Check: cat /sys/class/power_supply/BAT0/charge_behaviour (expect [inhibit-charge] when >=${pct}%)"
            log_info "If charging past ${pct}%, discharge below ${pct}% then re-plug to test inhibit."
        fi
    fi
}

uninstall_ec_tools() {
    log_section "Uninstalling ChromeOS EC Utilities"
    # Read-only preflight BEFORE any hardware/service/file side effect:
    # rollback would refuse an untrusted manifest later anyway, so stop
    # here instead of half-uninstalling.
    if ! manifest_validate; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            # Same dry-run policy as backup.sh: warn and preview, never
            # abort a preview (nothing is mutated in dry-run anyway).
            log_warn "EC uninstall dry-run: install manifest is not trustworthy; a real run would abort. Preview only."
        else
            log_error "EC uninstall aborted: install manifest is not trustworthy; no changes were made."
            return 1
        fi
    fi
    # Hermetic-test seams (default: the real installed paths): test-only
    # seams for tests/ec-kbd-idle-test.sh, stripped by default sudo.
    local ec_control_bin="${CROS_EC_CONTROL_BIN:-/usr/local/bin/c640-ec-control}"
    local battery_unit_file="${CROS_BATTERY_LIMIT_UNIT_FILE:-$EC_BATTERY_SERVICE}"
    local rc=0 manifest_absent_rc=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        manifest_path_absent || manifest_absent_rc=$?
        if [ "$manifest_absent_rc" -eq 2 ]; then
            log_error "Cannot check the EC install manifest. Refusing uninstall."
            return 1
        fi
        # A pending deployment is not authority to stop a foreign unit.
        # Leave reconciliation to rollback, including retries after reload.
        local battery_state battery_has_rc=1
        if ! battery_state="$(manifest_ec_battery_state "$battery_unit_file")"; then
            log_error "Cannot verify EC battery ownership; refusing uninstall."
            return 1
        fi
        case "$battery_state" in
            legacy | managed) battery_has_rc=0 ;;
            untracked | pending | reloading) ;;
            *)
                log_error "Unknown EC battery ownership state."
                return 1
                ;;
        esac
        local battery_is_enabled=0
        local battery_is_active=0
        local battery_state_unknown=0
        if [ "$battery_has_rc" -eq 0 ]; then
            local enabled_out="" active_out="" enabled_rc=0 active_rc=0
            enabled_out="$(sudo systemctl is-enabled c640-battery-limit.service 2> /dev/null)" || enabled_rc=$?
            active_out="$(sudo systemctl is-active c640-battery-limit.service 2> /dev/null)" || active_rc=$?
            if [ "$enabled_rc" -eq 0 ]; then
                battery_is_enabled=1
            elif [ "$enabled_out" = "disabled" ] || [ "$enabled_out" = "not-found" ]; then
                battery_is_enabled=0
            else
                battery_state_unknown=1
            fi
            if [ "$active_rc" -eq 0 ]; then
                battery_is_active=1
            elif [ "$active_out" = "inactive" ] || [ "$active_out" = "failed" ] || [ "$active_out" = "unknown" ] || [ "$active_out" = "not-found" ]; then
                battery_is_active=0
            else
                battery_state_unknown=1
            fi
        fi
        if [ "$battery_has_rc" -eq 0 ] && { [ "$battery_is_enabled" -eq 1 ] || [ "$battery_is_active" -eq 1 ] || [ "$battery_state_unknown" -eq 1 ]; }; then
            # Preserve the unit and file-only baseline on a failed stop.
            local battery_disable_err=""
            if ! battery_disable_err="$(sudo systemctl disable --now c640-battery-limit.service 2>&1)"; then
                log_error "Failed to disable c640-battery-limit.service during uninstall${battery_disable_err:+: $battery_disable_err}."
                return 1
            fi
            if [ -x "$ec_control_bin" ]; then
                if ! "$ec_control_bin" battery-full; then
                    log_warn "battery-full reset failed during uninstall; continuing (tracked-file rollback is authoritative)."
                fi
            else
                log_warn "Tracked battery-limit unit is enabled but $ec_control_bin is missing or not executable; skipping battery-full reset during uninstall."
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
    rollback_component "ec" || rc=1
    # Generic rollback can skip an out-of-scope system file and return
    # success. Check ownership before declaring this uninstall complete.
    if [ "$rc" -eq 0 ] && [ "$manifest_absent_rc" -eq 1 ] && ! manifest_verify_component_released ec; then
        log_error "EC file ownership remains or could not be verified. Check the manifest and target paths, then rerun --uninstall."
        rc=1
    fi
    local plugdev_user
    plugdev_user="$(get_real_user)"
    if [ "$plugdev_user" = "root" ]; then
        log_warn "Resolved user is root; skipping plugdev group cleanup during EC uninstall."
    else
        remove_group_membership "plugdev" "$plugdev_user" "ec" || rc=1
    fi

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
    if ! command -v timeout > /dev/null 2>&1; then
        if [ "${DRY_RUN:-0}" = 1 ]; then
            # Never fall back to unbounded account lookups for a preview.
            log_warn "Missing timeout command. Cannot verify the user or home directory. Install coreutils before enabling kbd-follow-idle."
            log_dryrun "After user verification, back up the user unit, record its service state, install the helper and enable $unit_name."
            return 0
        fi
        log_error "Cannot enable kbd-follow-idle without the timeout command."
        return 1
    fi
    local real_user
    # Prefer the invoking user over any SUDO_USER-derived resolution
    # when not already root; via sudo (EUID=0) keep get_real_user.
    if [ "$EUID" -ne 0 ]; then
        real_user="$(timeout -k 2s 5s id -un)" || real_user=""
    else
        real_user="$(get_real_user)"
    fi
    if [ -z "$real_user" ] || [ "$real_user" = "root" ]; then
        log_error "Unable to detect non-root user for kbd-follow-idle user service; refusing to enable it (run via sudo from your user)."
        return 1
    fi
    if ! [[ "$real_user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        log_error "Invalid username '$real_user' for kbd-follow-idle user service; expected ^[a-z_][a-z0-9_-]*$."
        return 1
    fi
    if ! timeout -k 2s 5s id -u "$real_user" > /dev/null 2>&1; then
        log_error "User '$real_user' lookup failed or timed out; cannot enable kbd-follow-idle."
        return 1
    fi
    local user_home
    user_home="$(timeout -k 2s 5s getent passwd "$real_user")" || user_home=""
    user_home="$(cut -d: -f6 <<< "$user_home")"
    if [ -z "$user_home" ] || [ ! -d "$user_home" ]; then
        log_error "Home lookup failed or timed out for '$real_user'; cannot enable kbd-follow-idle."
        return 1
    fi
    while [[ "$user_home" == */ && "$user_home" != / ]]; do
        user_home="${user_home%/}"
    done
    if [ "${user_home##*/}" != "$real_user" ]; then
        log_error "Unsupported home for '$real_user': final directory name must match the username."
        return 1
    fi
    local user_systemd_dir="$user_home/.config/systemd/user"
    local unit_dst="$user_systemd_dir/$unit_name"
    # Hermetic-test seam (default: the real installed path): test-only
    # seam for tests/ec-kbd-idle-test.sh, stripped by default sudo.
    local script_dst="${CROS_KBD_FOLLOW_IDLE_SCRIPT:-$EC_KBD_FOLLOW_SCRIPT}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Back up $unit_dst (user: $real_user), record its service state, install $script_dst and enable $unit_name for $real_user"
        return 0
    fi
    # Track the user unit and its pre-existing service state BEFORE
    # overwriting anything (#47): capture service state first (no manifest
    # write) so a fail-closed capture never leaves a file ownership record
    # behind (B1). Create the user systemd dir before committing ownership
    # so a mkdir failure does not leave prepared-but-undeployed records.
    # Then back up the unit and commit service+file records in one manifest
    # transaction marked deploy_pending so a later deployment failure can be
    # reconciled safely (P2 blocker 1) without regressing B1. Clear pending
    # only after each file mutation completes / deployment is complete.
    if ! manifest_add_service_user "$unit_name" "ec" "$real_user" "capture" "$script_dst"; then
        log_error "Failed to capture pre-existing state of $unit_name for '$real_user'; refusing to overwrite it (no ownership recorded)."
        return 1
    fi
    if ! sudo -u "$real_user" mkdir -p "$user_systemd_dir"; then
        log_error "Failed to create $user_systemd_dir for '$real_user'."
        return 1
    fi
    CROS_MANIFEST_DEPLOY_PENDING=1
    CROS_MANIFEST_COMMIT_CAPTURED_SERVICE=1
    if ! backup_file_manifest_aware "$unit_dst" "ec" 0 "$real_user"; then
        unset CROS_MANIFEST_COMMIT_CAPTURED_SERVICE CROS_MANIFEST_DEPLOY_PENDING
        log_error "Failed to back up/record $unit_dst; refusing to overwrite it (no ownership recorded)."
        return 1
    fi
    unset CROS_MANIFEST_COMMIT_CAPTURED_SERVICE
    # Install script (track backup/manifest before mutation; record stays
    # deploy_pending until the script is installed).
    if ! backup_file_manifest_aware "$script_dst" "ec"; then
        unset CROS_MANIFEST_DEPLOY_PENDING
        log_error "Failed to back up/record $script_dst; refusing to overwrite it. A pending deploy record may remain for reconciliation by uninstall."
        return 1
    fi
    if ! sudo install -D -m 0755 "$script_src" "$script_dst"; then
        unset CROS_MANIFEST_DEPLOY_PENDING
        log_error "Failed to install $script_dst. A pending deploy record may remain for reconciliation by uninstall."
        return 1
    fi
    # Script content is in place; clear its pending marker before unit
    # install so only the unit/service remain pending during the next step.
    if ! manifest_clear_deploy_pending "ec" "" "" "$script_dst" ""; then
        unset CROS_MANIFEST_DEPLOY_PENDING
        log_error "Failed to clear deploy_pending for $script_dst after install; refusing to continue with stale pending marker."
        return 1
    fi
    # Install user service (existence checked in the preconditions above)
    # Install as the owning user: install -D creates the dirs as
    # that user, replaces a destination symlink itself instead of
    # following it, and leaves the unit owned by the user. No
    # root-copy fallback: a failure here fails honestly.
    if ! sudo -u "$real_user" install -D -m 0644 "$src_dir/$unit_name" "$unit_dst"; then
        unset CROS_MANIFEST_DEPLOY_PENDING
        log_error "Failed to install $unit_dst. A pending deploy record may remain for reconciliation by uninstall."
        return 1
    fi
    # Unit file and service definition are deployed; clear pending markers
    # before enable. If enable fails after this point, rollback sees
    # normal (non-pending) records and can restore/remove them safely.
    if ! manifest_clear_deploy_pending "ec" "$real_user" "$unit_name" "$unit_dst" ""; then
        unset CROS_MANIFEST_DEPLOY_PENDING
        log_error "Failed to clear deploy_pending for $unit_name/$unit_dst after deployment; refusing to enable/start with stale pending marker."
        return 1
    fi
    unset CROS_MANIFEST_DEPLOY_PENDING
    # Address the owner's bus explicitly: sudo strips
    # XDG_RUNTIME_DIR, so set it for the target user's manager;
    # scrub any inherited DBUS_SESSION_BUS_ADDRESS so it cannot
    # point at the caller's bus instead.
    local real_uid
    real_uid="$(timeout -k 2s 5s id -u "$real_user" 2> /dev/null)" || real_uid=""
    if ! [[ "$real_uid" =~ ^[0-9]+$ ]]; then
        log_error "Cannot determine UID for '$real_user'; cannot enable $unit_name. Tracked files remain in place. A rerun preserves the original rollback baseline."
        return 1
    fi
    local -a user_systemctl=(sudo -u "$real_user" env -u DBUS_SESSION_BUS_ADDRESS "XDG_RUNTIME_DIR=/run/user/$real_uid" systemctl --user)
    if ! "${user_systemctl[@]}" daemon-reload; then
        log_error "Failed to reload the user systemd manager for '$real_user'. Ensure '$real_user' is logged in / the user manager is running, then rerun to enable $unit_name. Tracked files remain in place. A rerun preserves the original rollback baseline."
        return 1
    fi
    if ! "${user_systemctl[@]}" enable --now "$unit_name"; then
        log_error "Failed to enable+start $unit_name for '$real_user'. Ensure '$real_user' is logged in / the user manager is running (check: sudo -u $real_user env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/run/user/$real_uid systemctl --user status $unit_name), then rerun. Tracked files remain in place. A rerun preserves the original rollback baseline."
        return 1
    fi
    log_success "Keyboard follow-idle enabled (opt-in). Disable: systemctl --user disable --now kbd-backlight-follow-idle.service"
}

# Allow the hermetic tests to source the functions without running the CLI.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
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
fi
