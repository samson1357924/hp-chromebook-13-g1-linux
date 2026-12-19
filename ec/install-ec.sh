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
EC_BATTERY_SERVICE="${CROS_EC_BATTERY_SERVICE:-${CROS_BATTERY_LIMIT_UNIT_FILE:-/etc/systemd/system/c640-battery-limit.service}}"
EC_SLEEP_HOOK="${CROS_EC_SLEEP_HOOK:-/usr/lib/systemd/system-sleep/c640-ec-sleep.sh}"
EC_BATTERY_DEFAULT="${CROS_EC_BATTERY_DEFAULT:-/etc/default/c640-battery-limit}"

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

# EnvironmentFile classifier for the dedicated c640-battery-limit file
# (F2, Option A: single-line subset only). Input is $ENVFILE_CONTENT,
# obtained by the caller from a single privileged O_NOFOLLOW snapshot
# read (sudo python3) that rejects NUL bytes, invalid UTF-8, U+FEFF and
# Unicode noncharacters before classifying, because bash command
# substitution strips trailing newlines and cannot carry NUL bytes.
# Outputs are globals, reset on entry:
#   ENVFILE_REJECT    "" or "line N: <reason>" for the first reject
#   ENVFILE_PRESERVED safe lines, each LF-terminated and CR-stripped,
#                     in original order/content (BATTERY_LIMIT lines
#                     are never preserved)
#   ENVFILE_VALUE     last BATTERY_LIMIT extracted value ("" if none)
#   ENVFILE_COUNT     number of BATTERY_LIMIT assignments seen
# Anything outside the accepted single-line subset is rejected rather
# than edited in place, so systemd's continuation/quoting rules can
# never silently diverge from an installer edit. Rules: R1 trailing
# backslash on any line, R2 BOM prefix, R3 unterminated quote at value
# start, R4 junk after the closing quote, R5 backslash/quote escapes
# in a BATTERY_LIMIT value, R6 unrecognized line or invalid key.
envfile_classify() {
    local line="" trimmed="" key="" value_raw="" v="" inner="" tail=""
    local bom=$'\xef\xbb\xbf'
    local lineno=0 close=-1 i=0 qlen=0 inner_len=0 tail_offset=0 quoted=0
    local quote_char="" c=""
    ENVFILE_REJECT=""
    ENVFILE_PRESERVED=""
    ENVFILE_VALUE=""
    ENVFILE_COUNT=0
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        # Strip ONE trailing CR (CRLF files).
        line="${line%$'\r'}"
        # systemd treats a bare CR as a line boundary, even in comments.
        if [[ "$line" == *$'\r'* ]]; then
            ENVFILE_REJECT="line $lineno: embedded CR not supported"
            break
        fi
        if [[ "$line" == "$bom"* ]]; then
            ENVFILE_REJECT="line $lineno: R2 BOM prefix not supported"
            break
        fi
        # R1: a trailing backslash (post-CR-strip) on ANY line would be
        # a systemd line continuation, which this subset does not model.
        if [[ "$line" == *\\ ]]; then
            ENVFILE_REJECT="line $lineno: R1 trailing backslash (line continuation) not supported"
            break
        fi
        trimmed="$line"
        while [[ "$trimmed" == [[:blank:]]* ]]; do
            trimmed="${trimmed:1}"
        done
        if [ -z "$trimmed" ]; then
            ENVFILE_PRESERVED="${ENVFILE_PRESERVED}${line}"$'\n'
            continue
        fi
        case "$trimmed" in
            '#'*)
                ENVFILE_PRESERVED="${ENVFILE_PRESERVED}${line}"$'\n'
                continue
                ;;
            ';'*)
                ENVFILE_PRESERVED="${ENVFILE_PRESERVED}${line}"$'\n'
                continue
                ;;
        esac
        case "$trimmed" in
            *'='*) ;;
            *)
                ENVFILE_REJECT="line $lineno: R6 unrecognized line (no '=') not supported"
                break
                ;;
        esac
        key="${trimmed%%=*}"
        value_raw="${trimmed#*=}"
        while [[ "$key" == [[:blank:]]* ]]; do
            key="${key:1}"
        done
        while [[ "$key" == *[[:blank:]] ]]; do
            key="${key%?}"
        done
        if ! [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            ENVFILE_REJECT="line $lineno: R6 invalid key not supported"
            break
        fi
        # EnvironmentFile also applies to the privileged stop commands.
        case "$key" in
            LD_* | GCONV_PATH | GLIBC_TUNABLES | BASH* | ENV | PATH | SHELLOPTS | CDPATH | GLOBIGNORE | IFS | PYTHON* | C640_* | CROS_* | RUNTIME_DIRECTORY | INVOCATION_ID | SYSTEMD_* | DBUS_*)
                ENVFILE_REJECT="line $lineno: unsafe service environment key $key"
                break
                ;;
        esac
        v="$value_raw"
        while [[ "$v" == [[:blank:]]* ]]; do
            v="${v:1}"
        done
        inner=""
        quoted=0
        if [ -n "$v" ]; then
            case "${v:0:1}" in
                '"' | "'")
                    quoted=1
                    quote_char="${v:0:1}"
                    close=-1
                    qlen="${#v}"
                    for ((i = 1; i < qlen; i++)); do
                        c="${v:i:1}"
                        if [ "$quote_char" = '"' ] && [ "$c" = '\' ]; then
                            i=$((i + 1))
                            continue
                        fi
                        if [ "$c" = "$quote_char" ]; then
                            close=$i
                            break
                        fi
                    done
                    if [ "$close" -lt 0 ]; then
                        ENVFILE_REJECT="line $lineno: R3 unterminated quoted value not supported"
                        break
                    fi
                    inner_len=$((close - 1))
                    inner="${v:1:inner_len}"
                    tail_offset=$((close + 1))
                    tail="${v:tail_offset}"
                    while [[ "$tail" == [[:blank:]]* ]]; do
                        tail="${tail:1}"
                    done
                    while [[ "$tail" == *[[:blank:]] ]]; do
                        tail="${tail%?}"
                    done
                    if [ -n "$tail" ]; then
                        ENVFILE_REJECT="line $lineno: R4 junk after closing quote not supported"
                        break
                    fi
                    ;;
                *)
                    inner="$v"
                    while [[ "$inner" == *[[:blank:]] ]]; do
                        inner="${inner%?}"
                    done
                    ;;
            esac
        fi
        if [ "$key" = "BATTERY_LIMIT" ]; then
            if [ "$quoted" = "1" ]; then
                if [[ "$inner" == *\\* ]]; then
                    ENVFILE_REJECT="line $lineno: R5 backslash in quoted BATTERY_LIMIT value not supported"
                    break
                fi
            else
                if [[ "$inner" == *\\* ]] || [[ "$inner" == *\"* ]] || [[ "$inner" == *"'"* ]]; then
                    ENVFILE_REJECT="line $lineno: R5 backslash or quote in unquoted BATTERY_LIMIT value not supported"
                    break
                fi
            fi
            ENVFILE_VALUE="$inner"
            ENVFILE_COUNT=$((ENVFILE_COUNT + 1))
        else
            ENVFILE_PRESERVED="${ENVFILE_PRESERVED}${line}"$'\n'
        fi
    done < <(printf '%s' "${ENVFILE_CONTENT:-}")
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

    local bin_dst="$EC_CONTROL_BIN"
    local bin_src="$ROOT_DIR/scripts/c640-ec-control.sh"

    log_step 1 3 "Installing c640-ec-control to $bin_dst..."
    if ! backup_file_manifest_aware "$bin_dst" "ec"; then
        log_error "Install manifest could not be updated for $bin_dst (corrupt/unreadable manifest?); aborting install. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh."
        return 1
    fi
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
        if ! backup_file_manifest_aware "$lib_dst" "ec"; then
            log_error "Install manifest could not be updated for $lib_dst (corrupt/unreadable manifest?); aborting install. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh."
            return 1
        fi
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
        if ! backup_file_manifest_aware "$ectool_dst" "ec"; then
            log_error "Install manifest could not be updated for $ectool_dst (corrupt/unreadable manifest?); aborting install. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh."
            return 1
        fi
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
    if ! backup_file_manifest_aware "$udev_dst" "ec"; then
        log_error "Install manifest could not be updated for $udev_dst (corrupt/unreadable manifest?); aborting install. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh."
        return 1
    fi
    if ! backup_file_manifest_aware "$udev_kbd_dst" "ec"; then
        log_error "Install manifest could not be updated for $udev_kbd_dst (corrupt/unreadable manifest?); aborting install. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh."
        return 1
    fi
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
                        log_error "Failed to record plugdev membership state; not adding '$real_user' to plugdev. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh."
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
        return 1
    fi
    log_section "Enabling ${pct}% Battery Protection Service & Sleep Hook"
    local srv_dst="$EC_BATTERY_SERVICE"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="$EC_SLEEP_HOOK"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"
    local default_file="$EC_BATTERY_DEFAULT"
    local canonical_count=""
    local total_count=""
    local envfile_tmp=""
    local envfile_backup=""
    local envfile_backup_dir=""
    local envfile_new_content=""
    local envfile_readback_norm=""
    local envfile_snapshot=""
    local envfile_token=""
    local saved_envfile_traps=""
    local envfile_existed=0
    local envfile_restore_path=""
    local envfile_rollback_note=""
    local daemon_launched_with_new_limit=0
    local launch_attempted=0 enable_attempted=0 prior_enablement="" prior_activity=""
    local published_token=""
    # Capture the generation before rename, so even an edit between
    # publication and readback cannot become the trusted rollback token.
    local generation_helper='
import hashlib, os, stat, sys
def generation(path, sync=False):
    if not stat.S_ISREG(os.lstat(path).st_mode):
        raise ValueError("not a regular file")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not a regular file")
        if sync:
            os.fsync(fd)
        digest = hashlib.sha256(f.read()).hexdigest()
        cur = os.lstat(path)
        if (cur.st_dev, cur.st_ino, cur.st_ctime_ns) != (st.st_dev, st.st_ino, st.st_ctime_ns):
            raise ValueError("file changed while reading")
        return ":".join(map(str, (st.st_dev, st.st_ino, st.st_mode, st.st_uid,
                                   st.st_gid, st.st_size, st.st_mtime_ns, digest)))
'

    local verify_ok=1
    local advisory_ok=1
    local success_suffix=""
    local previous_invocation=""
    local previous_invocation_known=0
    local was_active=0
    local current_invocation="" replacement_invocation=""
    local snapshot_state=""
    local publication_attempt=0

    valid_invocation_id() {
        [[ "$1" =~ ^[0-9a-f]{32}$ ]] && [[ "$1" =~ [1-9a-f] ]]
    }

    battery_persistently_enabled() {
        # A successful --quiet probe also accepts runtime-only enablement.
        [ "$(systemctl_query_state_ex is-enabled c640-battery-limit.service)" = $'enabled\tenabled' ]
    }

    battery_invocation_matches() {
        local expected_id="$1" actual_id
        actual_id="$(systemctl show c640-battery-limit.service -p InvocationID --value 2> /dev/null)" || return 1
        valid_invocation_id "$actual_id" || return 1
        if [ "$actual_id" != "$expected_id" ]; then
            # Once observed, loss of ownership survives later query failures.
            replacement_invocation="$actual_id"
            return 1
        fi
    }

    verify_battery_generation() {
        local expected_id="$1"
        if ! systemctl is-active --quiet c640-battery-limit.service \
            || ! battery_persistently_enabled; then
            snapshot_state="service is not both active and enabled"
            return 1
        fi
        if ! battery_invocation_matches "$expected_id"; then
            snapshot_state="missing or stale invocation marker (manager InvocationID is missing, invalid, or changed)"
            return 1
        fi
        if sudo test -L /run/c640-battery-limit/invocation \
            || ! sudo test -f /run/c640-battery-limit/invocation \
            || ! printf '%s\n' "$expected_id" | sudo cmp -s - /run/c640-battery-limit/invocation; then
            snapshot_state="missing or stale invocation marker"
            return 1
        fi
        if sudo test -L /run/c640-battery-limit/limit \
            || ! sudo test -f /run/c640-battery-limit/limit; then
            snapshot_state="missing effective-limit snapshot"
            return 1
        fi
        if ! printf '%s\n' "$pct" | sudo cmp -s - /run/c640-battery-limit/limit; then
            snapshot_state="effective-limit mismatch (daemon snapshot is not ${pct})"
            return 1
        fi
        if ! systemctl is-active --quiet c640-battery-limit.service \
            || ! battery_persistently_enabled \
            || ! battery_invocation_matches "$expected_id"; then
            snapshot_state="missing or stale invocation marker (service changed during verification)"
            return 1
        fi
        snapshot_state="verified"
        return 0
    }

    cleanup_envfile_backup() {
        # Remove the private recovery copy after a successful rewrite or
        # restore. Failures are warned about with the retained path
        # (m5) instead of being silently swallowed; cleanup itself never
        # fails the step.
        local backup_dir="$1"
        [ -n "$backup_dir" ] || return 0
        if ! sudo rm -f "$backup_dir/original" 2> /dev/null; then
            log_warn "Could not remove temporary EnvFile backup $backup_dir/original; the recovery copy is retained — remove it manually: sudo rm -f $backup_dir/original && sudo rmdir $backup_dir"
            return 0
        fi
        if ! sudo rmdir "$backup_dir" 2> /dev/null; then
            log_warn "Could not remove temporary EnvFile backup directory $backup_dir; retained (it may be non-empty) — remove it manually if empty: sudo rmdir $backup_dir"
        fi
        return 0
    }

    envfile_rewrite_trap_handler() {
        # Interrupt cleanup for the retained-recovery window (m5, from
        # the rewrite through verification): remove the temp file,
        # report any retained recovery copy, and exit with the
        # interrupting signal's status (or the status the script was
        # already exiting with, for the EXIT trap).
        local trap_code="${1:-$?}"
        trap - EXIT INT TERM
        if [ -n "${envfile_tmp:-}" ]; then
            sudo rm -f "$envfile_tmp" 2> /dev/null || true
        fi
        if [ "$launch_attempted" = "1" ]; then
            log_error "Interrupted after a daemon launch was attempted. Its effective limit and service state are unverified. Check systemctl status c640-battery-limit.service before retrying."
        elif [ "$enable_attempted" = "1" ]; then
            log_error "Interrupted during service enablement, before daemon launch. Check systemctl is-enabled c640-battery-limit.service before retrying."
        else
            log_error "Interrupted before daemon launch. Check $default_file before retrying."
        fi
        if [ -n "${envfile_backup_dir:-}" ] && sudo test -f "$envfile_backup_dir/original" 2> /dev/null; then
            log_error "Interrupted while the $default_file recovery copy was retained (previous EnvFile state kept from rewrite through verification); recovery copy retained at $envfile_backup_dir/original (private directory $envfile_backup_dir); restore it manually if $default_file is missing or wrong."
        fi
        exit "$trap_code"
    }

    restore_envfile_traps() {
        trap - EXIT INT TERM
        if [ -n "$saved_envfile_traps" ]; then
            eval "$saved_envfile_traps"
        fi
    }

    envfile_restore_previous() {
        # Restore the EnvFile state captured before the atomic rewrite:
        # move the private recovery copy back over $default_file (same
        # directory, so the rename is atomic; the copy preserved the
        # original bytes and mode), or remove the newly written file
        # when the target was previously absent. Sets
        # $envfile_restore_path to the disclosure string for the final
        # file state. Returns 0 when the previous state is back in
        # place (recovery copy cleaned up), 1 when it could not be
        # restored and the recovery copy (or the written file) is
        # retained and named in $envfile_restore_path.
        # Keep the comparison and replace/unlink together in a single
        # privileged process. Do not reload an unverified administrator edit.
        if sudo python3 -c "$generation_helper"'
path, expected, backup = sys.argv[1:4]
try:
    if not expected or generation(path) != expected:
        raise ValueError("published generation changed")
    if backup:
        os.replace(backup, path)
    else:
        os.unlink(path)
except (ValueError, OSError) as e:
    print(f"EnvFile rollback refused or failed: {e}", file=sys.stderr)
    sys.exit(1)
' "$default_file" "$published_token" "$envfile_backup"; then
            cleanup_envfile_backup "$envfile_backup_dir"
            envfile_backup_dir=""
            if [ "$envfile_existed" = "1" ]; then
                envfile_restore_path="original bytes and mode restored"
            else
                envfile_restore_path="previous absence restored by removing the newly created file"
            fi
            return 0
        fi
        envfile_restore_path="could not safely restore $default_file (changed or inaccessible). Inspect the current file before retrying"
        if [ "$envfile_existed" = "1" ]; then
            envfile_restore_path="$envfile_restore_path. RECOVERY COPY retained at $envfile_backup; compare it with $default_file before manual recovery"
        fi
        return 1
    }

    envfile_rollback_after_failure() {
        # The manifest stores the first install baseline. Undo this run
        # against its own live snapshot, including partially failed verbs.
        local restored=0 unit=c640-battery-limit.service state="" service_note=""
        # A different running invocation may already use the new policy.
        # Recheck before compensation, including marker/limit failures.
        if [ -z "$replacement_invocation" ] && valid_invocation_id "$current_invocation"; then
            battery_invocation_matches "$current_invocation" || true
        fi
        if [ -n "$replacement_invocation" ]; then
            envfile_rollback_note="InvocationID changed to $replacement_invocation. Left the replacement service, boot policy and $default_file untouched. Verify systemctl status $unit before retrying."
            if [ -n "$envfile_backup" ]; then
                envfile_rollback_note="$envfile_rollback_note RECOVERY COPY retained at $envfile_backup; compare it with $default_file before manual recovery."
            fi
            restore_envfile_traps
            return 0
        fi
        if [ "$launch_attempted" = "1" ] && [ "$was_active" = "0" ]; then
            if ! sudo systemctl stop "$unit"; then
                service_note="; stop failed. Check sudo systemctl status $unit"
            fi
        fi
        if envfile_restore_previous; then
            restored=1
        fi
        if [ "$enable_attempted" = "1" ] && [ "$prior_enablement" != enabled ]; then
            state="$(systemctl_query_state_ex is-enabled "$unit")"
            if [ "${state#*$'\t'}" != "$prior_enablement" ]; then
                if ! sudo systemctl disable "$unit"; then
                    service_note="$service_note; disable failed. Verify boot policy for $unit"
                elif [ "$prior_enablement" = enabled-runtime ] && ! sudo systemctl enable --runtime "$unit"; then
                    service_note="$service_note; runtime enable failed. Run sudo systemctl enable --runtime $unit"
                fi
            fi
        fi
        envfile_rollback_note="previous EnvFile state: $envfile_restore_path$service_note"
        if [ "$launch_attempted" = "1" ] && [ "$was_active" = "1" ]; then
            # A failed restart can still have stopped or replaced the old
            # invocation. Leave a demonstrably unchanged daemon alone.
            if [ "$daemon_launched_with_new_limit" = "0" ] && [ "$previous_invocation_known" = "1" ] \
                && systemctl is-active --quiet "$unit" \
                && [ "$(systemctl show "$unit" -p InvocationID --value 2> /dev/null)" = "$previous_invocation" ]; then
                envfile_rollback_note="$envfile_rollback_note; original invocation remains active"
            elif [ "$restored" != "1" ]; then
                envfile_rollback_note="$envfile_rollback_note; service state unverified. Verify the file before manually restarting $unit"
            elif sudo systemctl restart "$unit"; then
                envfile_rollback_note="$envfile_rollback_note; restart issued best-effort so the restored limit can be recaptured; verify with sudo systemctl status c640-battery-limit.service or ./scripts/c640-ec-control.sh status"
            else
                envfile_rollback_note="$envfile_rollback_note; best-effort restart to recapture the restored limit FAILED — fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit $pct"
            fi
        fi
        restore_envfile_traps
        return 0
    }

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

    # EnvironmentFile validation BEFORE any backup/install mutation in
    # this step (also under DRY_RUN; these reads are read-only): exotic
    # constructs (continuation, multiline/unterminated quotes, symlink,
    # NUL byte) are refused untouched instead of being edited in place.
    # Safe lines are collected for the atomic rewrite below; an absent
    # file needs no validation (preserved stays empty, count stays 0).
    ENVFILE_CONTENT=""
    ENVFILE_REJECT=""
    ENVFILE_PRESERVED=""
    ENVFILE_VALUE=""
    ENVFILE_COUNT=0
    # A single privileged lstat/open snapshot distinguishes absence from
    # errors, rejects symlinks/non-regular files before reading, and
    # validates bytes/UTF-8. A final sentinel preserves trailing blank
    # lines through command substitution.
    if ! envfile_snapshot="$(sudo python3 -c '
import hashlib, os, stat, sys
p = sys.argv[1]
try:
    st = os.lstat(p)
except FileNotFoundError:
    print("ABSENT")
    raise SystemExit(0)
except OSError as e:
    print("ERROR:probe failed: " + str(e))
    raise SystemExit(4)
if not stat.S_ISREG(st.st_mode):
    print("ERROR:target is not a regular file")
    raise SystemExit(3)
try:
    fd = os.open(p, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    fst = os.fstat(fd)
    if fst.st_uid != os.geteuid() or fst.st_mode & 0o022:
        print("ERROR:unsafe EnvironmentFile ownership or permissions")
        raise SystemExit(4)
    with os.fdopen(fd, "rb") as f:
        data = f.read()
except OSError as e:
    print("ERROR:read failed: " + str(e))
    raise SystemExit(4)
if b"\0" in data:
    print("ERROR:NUL byte present")
    raise SystemExit(5)
try:
    text = data.decode("utf-8", errors="strict")
except UnicodeDecodeError as e:
    print("ERROR:invalid UTF-8: " + str(e))
    raise SystemExit(6)
for ch in text:
    cp = ord(ch)
    if cp == 0xFEFF or 0xFDD0 <= cp <= 0xFDEF or (cp & 0xFFFE) == 0xFFFE:
        print("ERROR:unsupported Unicode character U+%04X present" % cp)
        raise SystemExit(7)
token = "%d %d %d %d %d %d %d %s" % (fst.st_dev, fst.st_ino, fst.st_uid, fst.st_gid, fst.st_mode, len(data), fst.st_mtime_ns, hashlib.sha256(data).hexdigest())
sys.stdout.buffer.write(("TOKEN " + token + "\n").encode() + b"PRESENT:" + data + b"\x01")
' "$default_file")"; then
        ENVFILE_REJECT="privileged probe/read failed: ${envfile_snapshot:-no diagnostic}"
    elif [ "$envfile_snapshot" = "ABSENT" ]; then
        envfile_existed=0
        envfile_token="absent"
    elif [[ "$envfile_snapshot" == TOKEN\ *$'\n'PRESENT:* ]]; then
        envfile_existed=1
        envfile_token="${envfile_snapshot%%$'\n'*}"
        envfile_token="${envfile_token#TOKEN }"
        envfile_snapshot="${envfile_snapshot#*$'\n'}"
        if [[ "$envfile_snapshot" == PRESENT:*$'\001' ]]; then
            ENVFILE_CONTENT="${envfile_snapshot#PRESENT:}"
            ENVFILE_CONTENT="${ENVFILE_CONTENT%$'\001'}"
            envfile_classify
        else
            ENVFILE_REJECT="privileged probe returned invalid result"
        fi
    else
        ENVFILE_REJECT="privileged probe returned invalid result"
    fi
    if [ -n "$ENVFILE_REJECT" ]; then
        log_error "Refusing to edit $default_file: unsupported EnvironmentFile construct or probe failure ($ENVFILE_REJECT); battery protection was not enabled and the file was not modified. Resolve the reported access/type/content problem, then re-run ./ec/install-ec.sh --enable-battery-limit $pct. Symlink targets are not modified."
        return 1
    fi

    if ! command -v flock > /dev/null || ! command -v timeout > /dev/null; then
        log_error "Battery protection requires flock and timeout. Install util-linux and coreutils before retrying."
        return 1
    fi
    # Capture now and publish the baseline atomically with unit ownership.
    if ! manifest_add_service "c640-battery-limit.service" "ec" capture; then
        log_error "Could not record the pre-install state of c640-battery-limit.service in install manifest $MANIFEST_FILE, refusing to enable the service. Battery files unchanged. Check the unit and manifest, then rerun ./ec/install-ec.sh --enable-battery-limit $pct."
        return 1
    fi

    local -x CROS_MANIFEST_DEPLOY_PENDING=1
    # Deploy system-sleep hook for instant resume protection
    if ! backup_file_manifest_aware "$sleep_dst" "ec"; then
        log_error "Install manifest could not be updated for $sleep_dst (corrupt/unreadable manifest?); aborting battery-service install before deploying the resume hook. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh --enable-battery-limit $pct."
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
    else
        if ! sudo install -D -m 0755 "$sleep_src" "$sleep_dst"; then
            log_error "Resume hook not installed to $sleep_dst; partial install — re-run installer or manually: sudo install -D -m 0755 $sleep_src $sleep_dst"
            return 1
        fi
        if ! manifest_clear_deploy_pending ec "" "" "$sleep_dst" ""; then
            log_error "Could not commit resume hook ownership; retry after repairing the manifest."
            return 1
        fi
        log_success "Installed $sleep_dst (resume hook)"
    fi

    if ! CROS_MANIFEST_COMMIT_CAPTURED_SERVICE=1 backup_file_manifest_aware "$srv_dst" "ec"; then
        log_error "Install manifest could not be updated for $srv_dst (corrupt/unreadable manifest?); aborting battery-service install before deploying the service unit. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh --enable-battery-limit $pct."
        return 1
    fi
    if ! backup_file_manifest_aware "$default_file" "ec"; then
        log_error "Install manifest could not be updated for $default_file (corrupt/unreadable manifest?); aborting battery-service install before rewriting the EnvFile. Repair $MANIFEST_FILE, then re-run ./ec/install-ec.sh --enable-battery-limit $pct."
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Deploy and enable $srv_dst with BATTERY_LIMIT=$pct"
        log_dryrun "Write BATTERY_LIMIT=$pct to $default_file via atomic replace (privileged temp mode 0600), preserving safe lines and dropping existing BATTERY_LIMIT lines"
    else
        if ! sudo install -D -m 0644 "$srv_src" "$srv_dst"; then
            log_error "Battery service unit not installed to $srv_dst; partial install — re-run installer or manually: sudo install -D -m 0644 $srv_src $srv_dst"
            return 1
        fi
        # Atomic same-directory replace (F2): the new content is the
        # validated preserved safe lines plus exactly one canonical
        # BATTERY_LIMIT line, written to a temp file in the same
        # directory (chmodded to root-only 0600 before writing, fsynced),
        # token-rechecked against the validated snapshot (m4), then
        # mv'd over the target. This also tightens pre-existing configs
        # to 0600. No in-place sed/append ever touches exotic content,
        # and a failure before the mv leaves the original file untouched.
        envfile_new_content="${ENVFILE_PRESERVED}BATTERY_LIMIT=${pct}"$'\n'
        if ! envfile_tmp="$(sudo mktemp "${default_file}.c640-tmp.XXXXXX")"; then
            log_error "BATTERY_LIMIT=$pct not written to $default_file: could not create a secure same-directory temporary file; original file was not modified."
            return 1
        fi
        # Rewrite window (m5): on interrupt/exit, clean the temp file and
        # report any retained recovery copy. Prior traps are restored on
        # every normal exit from this window below.
        saved_envfile_traps="$(trap -p EXIT INT TERM 2> /dev/null || true)"
        trap 'envfile_rewrite_trap_handler 130' INT
        trap 'envfile_rewrite_trap_handler 143' TERM
        trap 'envfile_rewrite_trap_handler' EXIT
        if [ "$envfile_existed" = "1" ]; then
            if ! envfile_backup_dir="$(sudo mktemp -d "${default_file}.c640-backup.XXXXXX")"; then
                [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
                restore_envfile_traps
                log_error "BATTERY_LIMIT=$pct not written to $default_file: could not create a private backup directory; original was not modified."
                return 1
            fi
            envfile_backup="$envfile_backup_dir/original"
            if ! sudo cp -p "$default_file" "$envfile_backup"; then
                [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
                cleanup_envfile_backup "$envfile_backup_dir"
                restore_envfile_traps
                log_error "BATTERY_LIMIT=$pct not written to $default_file: could not preserve the original file and mode; original was not modified."
                return 1
            fi
        fi
        # n12: restrict the temp file to 0600 BEFORE writing any content
        # into it (mktemp already creates it 0600; this also pins the mode
        # if mktemp defaults ever change).
        if ! sudo chmod 0600 "$envfile_tmp"; then
            [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
            cleanup_envfile_backup "$envfile_backup_dir"
            restore_envfile_traps
            log_error "BATTERY_LIMIT=$pct not written to $default_file: temporary-file mode could not be set to root-only 0600; the original file was not modified. Fix the reported permission/storage problem and rerun ./ec/install-ec.sh --enable-battery-limit $pct."
            return 1
        fi
        if ! printf '%s' "$envfile_new_content" | sudo tee "$envfile_tmp" > /dev/null; then
            [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
            cleanup_envfile_backup "$envfile_backup_dir"
            restore_envfile_traps
            log_error "BATTERY_LIMIT=$pct not written to $default_file: the atomic temporary file could not be written; the original file was not modified. Fix the permission/storage problem and rerun ./ec/install-ec.sh --enable-battery-limit $pct."
            return 1
        fi
        # n11: fsync the temp file before the rename-replace.
        if ! published_token="$(sudo python3 -c "$generation_helper"'
print(generation(sys.argv[1], sync=True))
' "$envfile_tmp")" || [ -z "$published_token" ]; then
            [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
            cleanup_envfile_backup "$envfile_backup_dir"
            restore_envfile_traps
            log_error "BATTERY_LIMIT=$pct not written to $default_file: the atomic temporary file could not be synced to disk; the original file was not modified. Fix the reported permission/storage problem and rerun ./ec/install-ec.sh --enable-battery-limit $pct."
            return 1
        fi
        # m4 TOCTOU: recheck the snapshot token (device/inode/size/
        # mtime_ns/sha256 of the opened O_NOFOLLOW bytes, or absence)
        # immediately before the rename-replace. A mismatch means the
        # target changed since validation; abort without overwriting.
        local envfile_token_check=""
        if ! envfile_token_check="$(sudo python3 -c '
import errno, hashlib, os, stat, sys
p, expected, tmp = sys.argv[1:4]
try:
    st = os.lstat(p)
except OSError as e:
    if e.errno == errno.ENOENT and expected == "absent":
        # link never replaces a concurrently created destination.
        os.link(tmp, p)
        os.unlink(tmp)
        raise SystemExit(0)
    if e.errno == errno.ENOENT:
        print("TOKEN-MISMATCH: file existed at snapshot but is now absent")
        raise SystemExit(3)
    print("ERROR:token recheck failed: " + str(e))
    raise SystemExit(4)
if expected == "absent":
    print("TOKEN-MISMATCH: file was absent at snapshot but now exists")
    raise SystemExit(3)
if not stat.S_ISREG(st.st_mode):
    print("TOKEN-MISMATCH: target is no longer a regular file")
    raise SystemExit(3)
try:
    fd = os.open(p, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    fst = os.fstat(fd)
    with os.fdopen(fd, "rb") as f:
        data = f.read()
except OSError as e:
    print("ERROR:token recheck failed: " + str(e))
    raise SystemExit(4)
actual = "%d %d %d %d %d %d %d %s" % (fst.st_dev, fst.st_ino, fst.st_uid, fst.st_gid, fst.st_mode, len(data), fst.st_mtime_ns, hashlib.sha256(data).hexdigest())
if actual != expected:
    print("TOKEN-MISMATCH: target changed since the validated snapshot")
    raise SystemExit(3)
# Keep the check and rename in one process. POSIX has no conditional
# replacement by inode, so external writers must still avoid this window.
os.replace(tmp, p)
' "$default_file" "$envfile_token" "$envfile_tmp")"; then
            [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
            cleanup_envfile_backup "$envfile_backup_dir"
            restore_envfile_traps
            log_error "BATTERY_LIMIT=$pct not written to $default_file: publication failed or the file changed since it was validated (${envfile_token_check:-token recheck failed}); inspect the saved file before retrying. Re-run ./ec/install-ec.sh --enable-battery-limit $pct."
            return 1
        fi
        envfile_tmp=""
        # n11: fsync the containing directory after the rename.
        if ! sudo python3 -c '
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    os.fsync(fd)
finally:
    os.close(fd)
' "$(dirname "$default_file")"; then
            log_warn "Could not fsync directory $(dirname "$default_file") after replacing $default_file; the replacement is in place but its durability is unconfirmed."
        fi
        # Readback: strict re-classification of the replaced file (no
        # reject, exactly one BATTERY_LIMIT, normalized value == pct)
        # plus redundant grep counts. Readback goes through sudo so
        # this also works when sudo remaps the path (test harness).
        ENVFILE_REJECT=""
        if ! envfile_snapshot="$(sudo python3 -c '
import os, stat, sys
p = sys.argv[1]
try:
    st = os.lstat(p)
    if not stat.S_ISREG(st.st_mode):
        raise OSError("target is not a regular file")
    fd = os.open(p, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, "rb") as f:
        data = f.read()
    if b"\0" in data:
        raise OSError("NUL byte present")
    data.decode("utf-8", errors="strict")
except (OSError, UnicodeDecodeError) as e:
    print("ERROR:readback failed: " + str(e))
    raise SystemExit(4)
sys.stdout.buffer.write(b"PRESENT:" + data + b"\x01")
' "$default_file")"; then
            ENVFILE_REJECT="readback probe/read failed: ${envfile_snapshot:-no diagnostic}"
        elif [[ "$envfile_snapshot" == PRESENT:*$'\001' ]]; then
            ENVFILE_CONTENT="${envfile_snapshot#PRESENT:}"
            ENVFILE_CONTENT="${ENVFILE_CONTENT%$'\001'}"
            envfile_classify
        else
            ENVFILE_REJECT="readback returned invalid result"
        fi
        envfile_readback_norm=""
        if [ -z "$ENVFILE_REJECT" ] && [ "$ENVFILE_COUNT" = "1" ]; then
            envfile_readback_norm="$(battery_pct_normalize "$ENVFILE_VALUE" 2> /dev/null || true)"
        fi
        canonical_count="$(sudo grep -c -E "^BATTERY_LIMIT=${pct}$" "$default_file" 2> /dev/null || true)"
        total_count="$(sudo grep -c -E '^[[:space:]]*BATTERY_LIMIT[[:space:]]*=' "$default_file" 2> /dev/null || true)"
        if [ -n "$ENVFILE_REJECT" ] || [ "$ENVFILE_COUNT" != "1" ] || [ "$envfile_readback_norm" != "$pct" ] || [ "$canonical_count" != "1" ] || [ "$total_count" != "1" ]; then
            # No daemon was launched yet, so restore only (no restart).
            envfile_restore_previous || true
            [ -n "$envfile_tmp" ] && sudo rm -f "$envfile_tmp" 2> /dev/null || true
            restore_envfile_traps
            log_error "BATTERY_LIMIT=$pct written to $default_file but readback verification failed (reject='${ENVFILE_REJECT:-}' count=${ENVFILE_COUNT:-} normalized='${envfile_readback_norm:-}' canonical=$canonical_count total=$total_count); battery protection was not enabled; $envfile_restore_path. Check and repair the file, then rerun ./ec/install-ec.sh --enable-battery-limit $pct."
            return 1
        fi
        # The recovery copy is RETAINED from here until the final
        # post-advisory verify passes: every failure after the write
        # (manifest recording, daemon-reload, enable, (re)start, settle
        # and generation verification) rolls the EnvFile back through
        # envfile_rollback_after_failure instead of leaving the new
        # limit behind a failed install. Cleanup happens only on the
        # success path below.
        if ! manifest_clear_deploy_pending ec "" c640-battery-limit.service "$srv_dst" "$default_file"; then
            envfile_rollback_after_failure
            log_error "Cannot commit battery service ownership. Rollback result ($envfile_rollback_note)."
            return 1
        fi
        if ! sudo systemctl daemon-reload; then
            envfile_rollback_after_failure
            log_error "BATTERY_LIMIT=$pct written to $default_file but daemon-reload failed; partial install — re-run installer or manually: sudo systemctl daemon-reload; Rollback result ($envfile_rollback_note)."
            return 1
        fi
        # Read the current state even on a reinstall (the manifest is
        # first-wins). Only change policies we know how to restore.
        prior_enablement="$(systemctl_query_state_ex is-enabled c640-battery-limit.service)"
        prior_activity="$(systemctl_query_state_ex is-active c640-battery-limit.service)"
        if [ "$prior_activity" = $'inactive\tfailed' ]; then
            if ! sudo systemctl reset-failed c640-battery-limit.service; then
                envfile_rollback_after_failure
                log_error "Cannot reset failed battery service. Rollback result ($envfile_rollback_note)."
                return 1
            fi
        fi
        prior_activity="${prior_activity%%$'\t'*}"
        case "$prior_enablement" in
            $'enabled\tenabled' | $'enabled\tenabled-runtime' | $'disabled\tdisabled' | $'absent\tnot-found')
                prior_enablement="${prior_enablement#*$'\t'}"
                ;;
            *) prior_enablement="" ;;
        esac
        if [ -z "$prior_enablement" ] || [[ ! "$prior_activity" =~ ^(active|inactive|absent)$ ]]; then
            envfile_rollback_after_failure
            log_error "Cannot safely restore the current battery service policy. Refusing to enable it. Rollback result ($envfile_rollback_note)."
            return 1
        fi
        if [ "$prior_activity" = active ]; then
            was_active=1
        fi
        enable_attempted=1
        # Always enable: an active-but-disabled unit must not survive
        # install (it would not start on next boot). Plain enable
        # does not start yet; the branch below (re)starts with the
        # new limit. No restart is issued if this enable fails.
        if ! sudo systemctl enable c640-battery-limit.service; then
            envfile_rollback_after_failure
            log_error "BATTERY_LIMIT=$pct written to $default_file but service not enabled; fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit $pct; Rollback result ($envfile_rollback_note)."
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
        launch_attempted=1
        if [ "$was_active" = "1" ]; then
            if ! previous_invocation="$(systemctl show c640-battery-limit.service -p InvocationID --value 2> /dev/null)" \
                || ! valid_invocation_id "$previous_invocation"; then
                previous_invocation=""
            else
                previous_invocation_known=1
            fi
            if ! sudo systemctl restart c640-battery-limit.service; then
                envfile_rollback_after_failure
                log_error "BATTERY_LIMIT=$pct written to $default_file but daemon not restarted with the new limit; fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit $pct; Rollback result ($envfile_rollback_note)."
                return 1
            fi
            daemon_launched_with_new_limit=1
        elif ! sudo systemctl enable --now c640-battery-limit.service; then
            envfile_rollback_after_failure
            log_error "BATTERY_LIMIT=$pct written to $default_file but daemon not started with the new limit; fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit $pct; Rollback result ($envfile_rollback_note)."
            return 1
        else
            daemon_launched_with_new_limit=1
        fi
        # Settle, then verify BOTH running and enabled. The invocation
        # marker plus limit snapshot prove the daemon actually captured
        # this requested limit rather than an administrator drop-in value.
        sleep 2
        verify_ok=1
        systemctl is-active --quiet c640-battery-limit.service || verify_ok=0
        battery_persistently_enabled || verify_ok=0
        if [ "$verify_ok" != "1" ]; then
            envfile_rollback_after_failure
            log_error "BATTERY_LIMIT=$pct written to $default_file but daemon is not running and persistently enabled after (re)start. Check systemctl status c640-battery-limit.service. Rollback result ($envfile_rollback_note)."
            return 1
        fi
        if ! current_invocation="$(systemctl show c640-battery-limit.service -p InvocationID --value 2> /dev/null)" \
            || ! valid_invocation_id "$current_invocation" \
            || { [ "$was_active" = "1" ] && [ "$previous_invocation_known" != "1" ]; } \
            || { [ "$previous_invocation_known" = "1" ] && [ "$current_invocation" = "$previous_invocation" ]; }; then
            snapshot_state="missing or stale invocation marker (no valid fresh manager invocation ID)"
        else
            snapshot_state="effective-limit snapshot not published yet"
            for ((publication_attempt = 0; publication_attempt < 10; publication_attempt++)); do
                if verify_battery_generation "$current_invocation" || [ -n "$replacement_invocation" ]; then
                    break
                fi
                sleep 0.25
            done
        fi
        if [ "$snapshot_state" != "verified" ]; then
            envfile_rollback_after_failure
            log_error "The effective limit could not be verified for ${pct}% ($snapshot_state); refusing to claim it is running. Check systemctl cat c640-battery-limit.service and its drop-ins, then inspect journalctl -u c640-battery-limit. Rollback result ($envfile_rollback_note)."
            return 1
        fi
        # Advisory only: surface whether a backend confirms the
        # charge state right now. The daemon keeps retrying even
        # if this fails, so it warns (with a success-banner suffix)
        # but must not fail the install.
        if ! sudo env C640_BATTERY_EVAL_INTERNAL=1 "$EC_CONTROL_BIN" battery-eval "$pct"; then
            advisory_ok=0
        fi
        if ! verify_battery_generation "$current_invocation"; then
            envfile_rollback_after_failure
            log_error "The effective limit could not be verified after advisory evaluation ($snapshot_state); refusing to claim it is running. Check systemctl cat c640-battery-limit.service and its drop-ins, then inspect journalctl -u c640-battery-limit. Rollback result ($envfile_rollback_note)."
            return 1
        fi
        if ! sudo python3 -c "$generation_helper"'
try:
    sys.exit(0 if generation(sys.argv[1]) == sys.argv[2] else 1)
except (ValueError, OSError) as e:
    print(e, file=sys.stderr)
    sys.exit(1)
' "$default_file" "$published_token"; then
            restore_envfile_traps
            log_error "Daemon running at ${pct}%, but $default_file changed or became unreadable. Next-start limit unverified. Inspect the saved file before restarting.${envfile_backup:+ RECOVERY COPY retained at $envfile_backup; compare before recovery.}"
            return 1
        fi
        # Final hard verify passed: only now is the recovery copy
        # cleaned up (a cleanup failure is warned about and retained,
        # never silently swallowed; see cleanup_envfile_backup).
        cleanup_envfile_backup "$envfile_backup_dir"
        envfile_backup_dir=""
        restore_envfile_traps
        if [ "$advisory_ok" != "1" ]; then
            log_warn "Advisory check did not confirm charge state at install time; the verified daemon remains active with the effective limit and will keep retrying — see journalctl -u c640-battery-limit"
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
    local battery_restore_failed=0
    local fan_restore_failed=0
    local pending_battery=0
    local pending_fan=0
    local pending_daemon_reload=0
    local pending_marker_present=0
    local pending_read_failed=0
    local marker_write_failed=0
    local ec_remaining_rc=0
    local group_remove_failed=0
    local svc_owned=0
    local util_owned=0
    local util_file_owned=0
    local manifest_missing=0
    local missing_manifest_partial=0
    local missing_manifest_noop=0
    local ownership_unproven=0
    local untracked_service_left=0
    local untracked_util_left=0
    # Read-only preflight BEFORE any hardware/service/file side effect:
    # rollback would refuse an untrusted manifest later anyway, so stop
    # here instead of half-uninstalling. The ownership/pending probes
    # below still run on a trusted manifest (and remain as defense if
    # the manifest changes under us); on an untrusted one their rc2
    # paths would only repeat the same verdict less precisely, so the
    # partial-removal guidance is reported here directly.
    if ! manifest_validate; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            # Same dry-run policy as backup.sh: warn and preview, never
            # abort a preview (nothing is mutated in dry-run anyway).
            log_warn "EC uninstall dry-run: install manifest is not trustworthy; a real run would abort. Preview only."
        else
            log_error "Could not prove EC ownership from $MANIFEST_FILE (malformed/unreadable manifest); leaving the battery service and utility untouched until the manifest is repaired."
            log_error "EC uninstall aborted: install manifest is not trustworthy; no changes were made."
            log_error "EC utilities partially removed (restoration/disable/rollback/daemon-reload may have failed): repair the manifest, then retry uninstall."
            return 1
        fi
    fi
    if [ "${DRY_RUN:-0}" != "1" ]; then
        # A persisted pending marker records restorations that failed on
        # an earlier uninstall (rollback may already have consumed the
        # installed-utility record), so retries can resume exactly the
        # still-pending modes instead of reporting false success.
        local pending_modes=""
        if ! pending_modes="$(manifest_pending_list 2> /dev/null)"; then
            pending_read_failed=1
            log_error "Could not read pending EC restoration state from $MANIFEST_FILE; treating uninstall as partial."
        else
            case " $pending_modes " in
                *" battery "*) pending_battery=1 ;;
            esac
            case " $pending_modes " in
                *" fan "*) pending_fan=1 ;;
            esac
            case " $pending_modes " in
                *" daemon_reload "*) pending_daemon_reload=1 ;;
            esac
            if [ "$pending_battery" = "1" ] || [ "$pending_fan" = "1" ] || [ "$pending_daemon_reload" = "1" ]; then
                pending_marker_present=1
            fi
        fi
        # Daemon-reload-only retry with nothing left to roll back: reload
        # and finish without disabling/restoring anything. Only rc=1
        # ("no ec records/services remain") qualifies; rc=0 (records
        # remain) and rc=2 (manifest unreadable/malformed) fall through
        # to the normal flow.
        if [ "$pending_daemon_reload" = "1" ]; then
            manifest_has_ec_records_or_services || ec_remaining_rc=$?
        fi
        if [ "$pending_daemon_reload" = "1" ] && [ "$pending_battery" = "0" ] && [ "$pending_fan" = "0" ] && [ "$pending_read_failed" = "0" ] && [ "$ec_remaining_rc" = "1" ]; then
            if sudo systemctl daemon-reload; then
                pending_daemon_reload=0
                if ! manifest_pending_set 0 0 0; then
                    log_error "Daemon reload succeeded but the pending EC restoration marker in $MANIFEST_FILE could not be cleared; treating uninstall as partial: retry uninstall."
                    return 1
                fi
                log_success "EC utilities removed."
                return 0
            fi
            log_error "EC utilities partially removed (restoration/disable/rollback/daemon-reload may have failed): sudo systemctl daemon-reload;"
            return 1
        fi
        # Mixed pending state: attempt the pending reload early, then
        # continue the normal flow (the final reload retries on failure).
        # Skip the early attempt when the manifest could not be classified
        # (rc=2): clearing pending state then would race the malformed
        # manifest that rollback is about to reject.
        if [ "$pending_daemon_reload" = "1" ] && [ "$ec_remaining_rc" != "2" ]; then
            if sudo systemctl daemon-reload; then
                pending_daemon_reload=0
                if ! manifest_pending_set "$pending_battery" "$pending_fan" 0; then
                    marker_write_failed=1
                    log_error "Early daemon-reload succeeded but the pending EC restoration marker in $MANIFEST_FILE could not be updated; retrying the update before rollback."
                fi
            else
                log_error "Pending daemon-reload could not be completed early; it remains recorded for retry."
            fi
        fi
        # Ownership probe (GH-P2-2): determine from the manifest BEFORE
        # any disable/restore mutation whether this installation owns
        # the battery service and the installed utility. A pending
        # battery/fan marker implies UTILITY ownership only (the
        # utility may be needed to finish the restoration); it never
        # implies service ownership — a pending retry whose service
        # record was already consumed had its prior policy restored,
        # and disabling it would undo that intentional state. A
        # missing or malformed manifest proves nothing, so it is
        # treated as not-owned: never mutate on unproven ownership.
        local ec_control="$EC_CONTROL_BIN"
        local repo_control="$ROOT_DIR/scripts/c640-ec-control.sh"
        local battery_state
        if ! battery_state="$(manifest_ec_battery_state "$EC_BATTERY_SERVICE")"; then
            log_error "Cannot verify EC battery ownership; refusing uninstall."
            return 1
        fi
        local ownership_out="" ownership_rc=0
        ownership_out="$(manifest_ec_ownership "$EC_CONTROL_BIN" "$EC_BATTERY_SERVICE" 2> /dev/null)" || ownership_rc=$?
        read -r svc_owned util_owned util_file_owned <<< "${ownership_out:-0 0 0}"
        case "$svc_owned" in
            0 | 1) ;;
            *) svc_owned=0 ;;
        esac
        case "$util_owned" in
            0 | 1) ;;
            *) util_owned=0 ;;
        esac
        case "$util_file_owned" in
            0 | 1) ;;
            *) util_file_owned=0 ;;
        esac
        if [ "$pending_battery" = "1" ] || [ "$pending_fan" = "1" ]; then
            # Pending implies the utility may be needed (util_owned),
            # but NEVER file ownership: the ec file record may already
            # have been consumed by an earlier rollback, in which case
            # the binary at the fixed path may be a restored
            # pre-install utility, not the installer-owned one.
            util_owned=1
        fi
        if [ "$ownership_rc" = "1" ]; then
            manifest_missing=1
            svc_owned=0
            util_owned=0
            util_file_owned=0
        elif [ "$ownership_rc" != "0" ]; then
            ownership_unproven=1
            svc_owned=0
            util_owned=0
            util_file_owned=0
            log_error "Could not prove EC ownership from $MANIFEST_FILE (malformed/unreadable manifest); leaving the battery service and utility untouched until the manifest is repaired."
        fi
        case "$battery_state" in
            managed | legacy) ;;
            untracked | pending | reloading) svc_owned=0 ;;
            *) return 1 ;;
        esac
        # A successful, complete systemd report is the only evidence that
        # allows skipping disable: the unit is absent and neither active nor
        # enabled. Probe errors/unknown states are treated conservatively.
        local unit_state="" load_state="__unknown__" active_state="__unknown__" unit_file_state="__unknown__"
        local key="" value=""
        if unit_state="$(sudo systemctl show --all c640-battery-limit.service -p LoadState -p ActiveState -p UnitFileState 2> /dev/null)"; then
            while IFS='=' read -r key value; do
                case "$key" in
                    LoadState) load_state="$value" ;;
                    ActiveState) active_state="$value" ;;
                    UnitFileState) unit_file_state="$value" ;;
                esac
            done <<< "$unit_state"
        fi
        local unit_confirmed_absent=0
        local unit_present_probe=0
        local utility_exists=0
        if [ "$load_state" = "not-found" ] \
            && [ "$active_state" = "inactive" ] \
            && [ "$unit_file_state" = "" ]; then
            unit_confirmed_absent=1
        else
            unit_present_probe=1
        fi
        if [ -e "$ec_control" ] || [ -L "$ec_control" ]; then
            utility_exists=1
        fi
        # Missing manifest (m6): known EC paths present means removal
        # cannot be proven complete (rollback warns and returns 0);
        # nothing present is an honest qualified no-op.
        if [ "$manifest_missing" = "1" ]; then
            if [ "$unit_present_probe" = "1" ] || [ "$utility_exists" = "1" ]; then
                missing_manifest_partial=1
                log_error "No install manifest at $MANIFEST_FILE but EC battery service/utility paths are present; cannot prove ownership or complete removal. Leaving them untouched; remove manually if they are installer-owned: sudo systemctl disable --now c640-battery-limit.service; sudo ./scripts/c640-ec-control.sh battery-full; sudo ./scripts/c640-ec-control.sh fan-auto; sudo rm -f $ec_control"
            else
                missing_manifest_noop=1
                log_info "No install manifest at $MANIFEST_FILE and no EC battery service/utility paths found; nothing was removed by this uninstall."
            fi
        fi
        # Disable only installer-owned services (a repeated uninstall
        # must not disable a deliberately restored prior service).
        if [ "$unit_confirmed_absent" = "1" ]; then
            log_info "Battery protection unit is absent and inactive; skipping disable."
        elif [ "$svc_owned" = "1" ]; then
            if ! sudo systemctl disable --now c640-battery-limit.service; then
                disable_failed=1
            fi
        else
            untracked_service_left=1
            log_warn "c640-battery-limit.service is present but not installer-owned (no ec service/file record in $MANIFEST_FILE); leaving it untouched. To remove an untracked service yourself: sudo systemctl disable --now c640-battery-limit.service, then restore hardware modes with sudo ./scripts/c640-ec-control.sh battery-full and sudo ./scripts/c640-ec-control.sh fan-auto."
        fi
        # Disable-failure gate: when disable --now of an installer-owned
        # service failed, teardown may continue only if a fresh show
        # proves the unit inactive (loaded or not-found, ActiveState
        # inactive, SubState dead/exited). A still-running daemon would
        # re-apply its captured limit over battery-full and removing
        # its unit/executable/config under it would be destructive, so
        # an active/transitional/unknown state — or a failed or
        # incomplete show, which cannot prove inactivity — aborts here
        # before any hardware restoration or rollback_component call.
        # Manifest records and pending battery/fan markers are retained
        # for a retry; a preceding pending daemon-reload may already
        # have completed above and cleared its own marker before the
        # gate aborted. Tools-only/pending-only paths never attempt
        # disable (svc_owned=0), so disable_failed stays 0 and this gate
        # is unreachable there (Phase 2 semantics unchanged).
        if [ "$disable_failed" = "1" ]; then
            local gate_state="" gate_load_state="__unknown__" gate_active_state="__unknown__" gate_unit_file_state="__unknown__" gate_sub_state="__unknown__"
            local gate_key="" gate_value=""
            local gate_show_ok=0
            if gate_state="$(sudo systemctl show --all c640-battery-limit.service -p LoadState -p ActiveState -p UnitFileState -p SubState 2> /dev/null)"; then
                gate_show_ok=1
                while IFS='=' read -r gate_key gate_value; do
                    case "$gate_key" in
                        LoadState) gate_load_state="$gate_value" ;;
                        ActiveState) gate_active_state="$gate_value" ;;
                        UnitFileState) gate_unit_file_state="$gate_value" ;;
                        SubState) gate_sub_state="$gate_value" ;;
                    esac
                done <<< "$gate_state"
                case "$gate_load_state" in
                    loaded | not-found) ;;
                    *) gate_show_ok=0 ;;
                esac
                case "$gate_sub_state" in
                    dead | exited) ;;
                    *) gate_show_ok=0 ;;
                esac
                if [ "$gate_active_state" != "inactive" ] || [ "$gate_unit_file_state" = "__unknown__" ]; then
                    gate_show_ok=0
                fi
            fi
            if [ "$gate_show_ok" != "1" ]; then
                log_error "EC utilities partially removed (restoration/disable/rollback/daemon-reload may have failed): battery service disable failed and the final unit state could not be proven inactive (LoadState=${gate_load_state} ActiveState=${gate_active_state} UnitFileState=${gate_unit_file_state} SubState=${gate_sub_state}); no hardware restoration, file rollback, or record consumption was attempted at the gate; manifest records and any pending battery/fan markers are retained, but a preceding pending daemon-reload may already have completed and cleared its own marker before the gate aborted. Stop it manually: sudo systemctl stop c640-battery-limit.service (stop only), then rerun uninstall; disable manually: sudo systemctl disable --now c640-battery-limit.service"
                return 1
            fi
            # Proven inactive (e.g. stop succeeded but disable partially
            # failed, leaving the unit still enabled): refresh the stale
            # probe values and fall through to the existing flow, whose
            # downstream verifies in lib/backup.sh remain as backstop.
            load_state="$gate_load_state"
            active_state="$gate_active_state"
            unit_file_state="$gate_unit_file_state"
        fi
        # Attempt both independent mode restorations before rollback, while
        # the installed utility and runtime dependencies remain available.
        # Do not retry after rollback, which may restore a prior policy.
        # Successful commands are not a durable-state claim. Manual modes
        # are restored only through an installer-owned utility (or a
        # pending restoration), and never while an untracked active
        # battery daemon remains authoritative (it would immediately
        # override battery-full).
        if [ "$disable_failed" = "1" ]; then
            log_warn "Battery service disable failed; a running service may override battery-full. Before retrying battery-full, stop the service unless you intentionally restored its prior policy."
        fi
        # This is the fixed path used by install_ec_tools. Do not use PATH.
        # With no pending marker, attempt both modes (existing behavior).
        # With a marker, attempt only the still-pending modes. Executor
        # choice (pending-only retries must never invoke a restored
        # pre-install binary at the fixed path as the installer
        # executor): the fixed installed path is used only while its
        # ec file record still exists (util_file_owned=1, manifest-
        # owned installer utility); otherwise (pending-only, record
        # consumed) the checkout script derived from this script's
        # real location ($ROOT_DIR/scripts/c640-ec-control.sh) is the
        # executor when executable.
        local attempt_battery=1
        local attempt_fan=1
        if [ "$pending_marker_present" = "1" ]; then
            attempt_battery="$pending_battery"
            attempt_fan="$pending_fan"
        fi
        local restore_skip_reason=""
        if [ "$util_owned" != "1" ]; then
            restore_skip_reason="not-owned"
        elif [ "$svc_owned" != "1" ] && [ "$active_state" = "active" ]; then
            restore_skip_reason="untracked-active"
        fi
        if [ "$restore_skip_reason" = "not-owned" ]; then
            if [ "$pending_marker_present" = "1" ] && { [ "$attempt_battery" = "1" ] || [ "$attempt_fan" = "1" ]; }; then
                if [ "$attempt_battery" = "1" ]; then
                    battery_restore_failed=1
                fi
                if [ "$attempt_fan" = "1" ]; then
                    fan_restore_failed=1
                fi
                log_error "Pending EC restoration could not be attempted because EC ownership could not be proven from $MANIFEST_FILE; repair the manifest, then retry uninstall."
            elif [ "$utility_exists" = "1" ]; then
                untracked_util_left=1
                log_info "$ec_control is not installer-owned (no ec file record or pending battery/fan restoration in $MANIFEST_FILE); leaving the utility intact and skipping battery-full/fan-auto restoration."
            else
                log_info "$ec_control is absent; skipping battery-full and fan-auto restoration (safe for repeated uninstall or after the utility has been removed)."
            fi
        elif [ -z "$restore_skip_reason" ] && [ "$svc_owned" != "1" ] && [ "$unit_confirmed_absent" != "1" ] \
            && { [ "$load_state" != loaded ] || [ "$active_state" != inactive ] || [ -z "$unit_file_state" ] || [ "$unit_file_state" = __unknown__ ]; }; then
            # Keep both modes and the executor together for a safe retry,
            # as for an active untracked daemon. Do not consume file records.
            log_error "EC utilities partially removed. Untracked battery service could not be proven inactive. Check systemctl status c640-battery-limit.service and rerun uninstall when inactive. Restoration deferred and records retained."
            return 1
        elif [ "$restore_skip_reason" = "untracked-active" ]; then
            untracked_service_left=1
            log_warn "c640-battery-limit.service is not installer-owned and is active; skipping battery-full/fan-auto restoration because the untracked running daemon remains authoritative and would immediately override it. Leaving it untouched; to finish a pending restoration: stop it manually (sudo systemctl stop c640-battery-limit.service — stop only, do not disable a deliberately restored prior service), then sudo ./scripts/c640-ec-control.sh battery-full and sudo ./scripts/c640-ec-control.sh fan-auto, then rerun uninstall. To remove an untracked service entirely instead: sudo systemctl disable --now c640-battery-limit.service, then the same battery-full/fan-auto commands."
        else
            local executor=""
            if [ "$util_file_owned" = "1" ] && [ -x "$ec_control" ]; then
                executor="$ec_control"
            elif [ "$pending_marker_present" = "1" ] && [ -x "$repo_control" ]; then
                executor="$repo_control"
            fi
            if [ -n "$executor" ]; then
                if [ "$attempt_battery" = "1" ]; then
                    if ! "$executor" battery-full; then
                        battery_restore_failed=1
                        pending_battery=1
                        log_error "Failed to restore automatic battery charging with $executor battery-full."
                    else
                        pending_battery=0
                    fi
                fi
                if [ "$attempt_fan" = "1" ]; then
                    if ! "$executor" fan-auto; then
                        fan_restore_failed=1
                        pending_fan=1
                        log_error "Failed to restore automatic fan control with $executor fan-auto."
                    else
                        pending_fan=0
                    fi
                fi
            elif [ "$utility_exists" = "1" ]; then
                if [ "$pending_marker_present" = "1" ]; then
                    if [ "$attempt_battery" = "1" ]; then
                        battery_restore_failed=1
                    fi
                    if [ "$attempt_fan" = "1" ]; then
                        fan_restore_failed=1
                    fi
                    if [ "$util_file_owned" != "1" ]; then
                        log_error "No installer-owned executable EC utility available: $ec_control is not installer-owned (its ec file record was already consumed; it may be a restored pre-install utility) and was not invoked, and checkout utility $repo_control is unavailable; pending EC restoration could not be attempted and remains recorded for retry — rerun uninstall from a checkout (sudo ./scripts/c640-ec-control.sh battery-full / fan-auto) or reinstall the utility first."
                    else
                        log_error "No executable EC utility available ($ec_control is not executable and checkout utility $repo_control is unavailable); pending EC restoration could not be attempted and remains recorded for retry from a checkout."
                    fi
                else
                    battery_restore_failed=1
                    fan_restore_failed=1
                    pending_battery=1
                    pending_fan=1
                    log_error "$ec_control exists but is not executable; battery-full and fan-auto restoration could not run."
                fi
            else
                if [ "$pending_marker_present" = "1" ] && { [ "$attempt_battery" = "1" ] || [ "$attempt_fan" = "1" ]; }; then
                    if [ "$attempt_battery" = "1" ]; then
                        battery_restore_failed=1
                    fi
                    if [ "$attempt_fan" = "1" ]; then
                        fan_restore_failed=1
                    fi
                    log_error "No executable EC utility available ($ec_control is absent and checkout utility $repo_control is unavailable); pending EC restoration could not be attempted and remains recorded for retry from a checkout."
                else
                    log_info "$ec_control is absent; skipping battery-full and fan-auto restoration (safe for repeated uninstall or after the utility has been removed)."
                fi
            fi
        fi
        # Keyboard files and user services are scoped to their recorded
        # owners and restored by rollback_component below.
    fi

    # Persist still-pending modes BEFORE rollback consumes records, so a
    # later uninstall can resume them. A marker-write failure is a
    # rollback failure. Rollback rewrites the manifest from loaded data,
    # so the marker key survives it.
    if [ "${DRY_RUN:-0}" != "1" ]; then
        if [ "$pending_battery" = "1" ] || [ "$pending_fan" = "1" ] || [ "$pending_daemon_reload" = "1" ] || [ "$pending_marker_present" = "1" ]; then
            if manifest_pending_set "$pending_battery" "$pending_fan" "$pending_daemon_reload"; then
                marker_write_failed=0
            else
                # Consuming the ownership records now could erase the
                # only evidence that a hardware restore is still owed.
                log_error "Could not persist pending EC restoration state in $MANIFEST_FILE before rollback; retaining EC files and records. Repair the manifest storage and retry uninstall."
                return 1
            fi
        fi
    fi

    # Capture rollback/daemon-reload too: under set -e a bare call here
    # would exit before the partial-removal guidance below. The ||
    # context also suppresses set -e inside rollback_component, so its
    # cleanup steps still run after an internal failure.
    rollback_component "ec" "c640-battery-limit.service" || rollback_failed=1
    if [ "${DRY_RUN:-0}" != 1 ] && [ "$manifest_missing" = 0 ] \
        && ! manifest_verify_component_released ec; then
        log_error "Unresolved ec file records remain; check manifest ownership and retry."
        rollback_failed=1
    fi
    remove_group_membership "plugdev" "$(get_real_user)" "ec" 1 || group_remove_failed=1

    if [ "${DRY_RUN:-0}" != "1" ]; then
        local daemon_was_pending="$pending_daemon_reload"
        sudo systemctl daemon-reload || daemon_reload_failed=1
        if [ "$daemon_reload_failed" = "1" ]; then
            log_warn "Failed to reload systemd during EC uninstall after rollback; retry --uninstall."
            pending_daemon_reload=1
        elif [ "$rollback_failed" = "1" ] && [ "$daemon_was_pending" = "1" ]; then
            # Reload succeeded but rollback failed: keep the mode pending
            # rather than dropping it on a failed run.
            pending_daemon_reload=1
        else
            pending_daemon_reload=0
        fi
        if [ "$daemon_reload_failed" = "1" ] || [ "$daemon_was_pending" = "1" ] || [ "$marker_write_failed" = "1" ]; then
            if manifest_pending_set "$pending_battery" "$pending_fan" "$pending_daemon_reload"; then
                marker_write_failed=0
            else
                marker_write_failed=1
                rollback_failed=1
                log_error "Could not persist pending EC restoration state in $MANIFEST_FILE after daemon-reload; treating rollback as failed."
            fi
        fi
        # Reload user daemon if kbd follow was enabled
    fi
    if [ "$disable_failed" = "1" ] || [ "$rollback_failed" = "1" ] || [ "$daemon_reload_failed" = "1" ] || [ "$battery_restore_failed" = "1" ] || [ "$fan_restore_failed" = "1" ] || [ "$pending_battery" = "1" ] || [ "$pending_fan" = "1" ] || [ "$pending_daemon_reload" = "1" ] || [ "$pending_read_failed" = "1" ] || [ "$marker_write_failed" = "1" ] || [ "$group_remove_failed" = "1" ] || [ "$missing_manifest_partial" = "1" ] || [ "$ownership_unproven" = "1" ]; then
        local remediation=""
        if [ "$battery_restore_failed" = "1" ] || [ "$pending_battery" = "1" ]; then
            remediation="${remediation} if rollback restored an intentional battery policy, do not retry battery-full; otherwise stop c640-battery-limit.service before retrying battery restoration: sudo ./scripts/c640-ec-control.sh battery-full, then rerun uninstall to clear the pending mode (a plain rerun while the service is active will not clear it, because the restored daemon would override battery-full);"
        fi
        if [ "$fan_restore_failed" = "1" ] || [ "$pending_fan" = "1" ]; then
            remediation="${remediation} if the battery service is active, stop it first (sudo systemctl stop c640-battery-limit.service), then retry fan restoration with ectool available to sudo: sudo ./scripts/c640-ec-control.sh fan-auto, then rerun uninstall (ectool is optional; sysfs-only installations can report partial removal even without fan overrides);"
        fi
        if [ "$disable_failed" = "1" ]; then
            remediation="${remediation} unless rollback intentionally restored the prior service state, disable manually: sudo systemctl disable --now c640-battery-limit.service;"
        fi
        if [ "$daemon_reload_failed" = "1" ] || [ "$pending_daemon_reload" = "1" ]; then
            remediation="${remediation} sudo systemctl daemon-reload;"
        fi
        if [ "$rollback_failed" = "1" ]; then
            remediation="${remediation} resolve retained EC file/service records in $MANIFEST_FILE, then retry uninstall;"
        fi
        if [ "$pending_read_failed" = "1" ]; then
            remediation="${remediation} repair the pending EC restoration state in $MANIFEST_FILE, then retry uninstall;"
        elif [ "$marker_write_failed" = "1" ]; then
            remediation="${remediation} fix write access to $MANIFEST_FILE so pending EC restoration can be recorded, then retry uninstall;"
        fi
        if [ "$group_remove_failed" = "1" ]; then
            remediation="${remediation} retained plugdev membership for $(get_real_user) could not be removed (manifest group record kept for retry); retry uninstall or verify manually: sudo gpasswd -d $(get_real_user) plugdev;"
        fi
        if [ "$missing_manifest_partial" = "1" ]; then
            remediation="${remediation} no install manifest at $MANIFEST_FILE but EC paths are present (ownership unproven); remove manually if installer-owned: sudo systemctl disable --now c640-battery-limit.service; sudo ./scripts/c640-ec-control.sh battery-full; sudo ./scripts/c640-ec-control.sh fan-auto; sudo rm -f $EC_CONTROL_BIN;"
        fi
        if [ "$ownership_unproven" = "1" ]; then
            remediation="${remediation} EC ownership could not be proven from the malformed/unreadable manifest $MANIFEST_FILE; repair the manifest, then retry uninstall;"
        fi
        log_error "EC utilities partially removed (restoration/disable/rollback/daemon-reload may have failed):${remediation}"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_success "Dry run complete; nothing was removed."
        return 0
    fi
    local qualified_banner=0
    if [ "$untracked_service_left" = "1" ] || [ "$untracked_util_left" = "1" ]; then
        qualified_banner=1
    fi
    if [ "$svc_owned" != "1" ] && [ "$util_owned" != "1" ]; then
        qualified_banner=1
    fi
    if [ "$missing_manifest_noop" = "1" ]; then
        log_success "No install manifest found and no EC paths found; nothing was removed by this uninstall."
    elif [ "$qualified_banner" = "1" ]; then
        local qualified_parts=""
        if [ "$untracked_service_left" = "1" ]; then
            qualified_parts="the untracked c640-battery-limit service was left intact"
        fi
        if [ "$untracked_util_left" = "1" ]; then
            if [ -n "$qualified_parts" ]; then
                qualified_parts="${qualified_parts} and "
            fi
            qualified_parts="${qualified_parts}the untracked c640-ec-control utility was left intact"
        fi
        if [ -n "$qualified_parts" ]; then
            log_success "No installer-owned EC records remain; ${qualified_parts}."
        else
            log_success "No installer-owned EC records remain; nothing else was removed."
        fi
    else
        log_success "EC utilities removed."
    fi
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
    export CROS_MANIFEST_COMMIT_CAPTURED_SERVICE=1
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
