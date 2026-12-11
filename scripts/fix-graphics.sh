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
# from (must not be gated by) the #42 mutation gate, and the fallback
# loggers below make them work with zero libraries (#39). Mutating paths
# fail closed in graphics_require_mutation_allowed and
# graphics_require_backup_libs below.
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

# Self-contained runtime fallback (#39): the installed worker
# (/usr/local/bin/chell-cdclk-fix.sh) has no sibling lib/ directory, so
# --cycle-dpms* must work with zero libraries. Define minimal log_*
# helpers ONLY when the real ones could not be loaded; checkout runs keep
# the real logger verbatim. Mutating paths additionally require the real
# backup/manifest helpers (graphics_require_backup_libs below) and fail
# closed without them -- fallback logging must never mask a missing
# manifest layer on an install/uninstall path.
if [ "$(type -t log_info 2> /dev/null)" != "function" ]; then
    log_info() {
        printf '[INFO] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_success 2> /dev/null)" != "function" ]; then
    log_success() {
        printf '[OK] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_warn 2> /dev/null)" != "function" ]; then
    log_warn() {
        printf '[WARN] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_error 2> /dev/null)" != "function" ]; then
    log_error() {
        printf '[FAIL] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_dryrun 2> /dev/null)" != "function" ]; then
    log_dryrun() {
        printf '[DRY-RUN] %s\n' "$*" >&2
    }
fi
if [ "$(type -t log_section 2> /dev/null)" != "function" ]; then
    log_section() {
        printf '\n=== %s ===\n' "$*" >&2
    }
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

# Fail-closed backup/manifest guard for mutating paths (#39/#41). The
# installed worker copy has no lib/backup.sh, so installer/uninstall
# entry points require the checkout copy of the backup/manifest helpers
# BEFORE any mutation (file copy, rm, service enable). Runtime
# --cycle-dpms* paths never call this. Callers invoke it only when an
# actual (non-dry-run) mutation is about to run.
graphics_require_backup_libs() {
    local context="${1:-mutate the system}"
    local missing=""
    local fn
    for fn in backup_file_manifest_aware manifest_has_target manifest_add_entry manifest_add_service rollback_component; do
        if [ "$(type -t "$fn" 2> /dev/null)" != "function" ]; then
            missing="$missing $fn"
        fi
    done
    if [ -n "$missing" ]; then
        log_error "lib/backup.sh helpers unavailable (missing:$missing); refusing to $context from this copy. Re-run from a full repo checkout so backup/manifest tracking is available."
        return 1
    fi
    return 0
}

# Ensure a manifest record exists for a target (#54 forward-compat):
# capture manifest_has_target's rc instead of treating every nonzero
# as "absent" -- rc 0 = tracked, rc 1 = absent, rc > 1 = corrupt/
# unreadable manifest (ownership UNKNOWN), which must abort rather
# than silently re-record. stderr is deliberately NOT redirected:
# the lib's own corrupt-manifest diagnostic stays visible and this
# helper adds its own contextual log_error. NOTE residual: under the
# current lib/backup.sh a corrupt-JSON manifest folds to rc 1 (that
# is the lib #40 domain); the rc > 1 handling here is forward
# defence for the post-#40 rc=2 semantics, a no-behaviour-change
# layer until then. Between-backup-and-ensure window: an rc > 1
# (rc=2) arising after backup but before this ensure aborts after
# that file's install/write already happened (honest abort rc 1,
# no success claim); install preflight narrows the
# starting-corrupt case. Callers run under `|| return 1` / `|| exit 1`
# (errexit suppressed inside), so every failure is checked here.
graphics_ensure_manifest_entry() {
    local target="$1"
    local existed="$2"
    local rc=0
    manifest_has_target "$target" || rc=$?
    if [ "$rc" -gt 1 ]; then
        log_error "manifest corrupt/unreadable (manifest_has_target rc=$rc for $target); aborting."
        return 1
    fi
    if [ "$rc" -eq 1 ]; then
        if ! manifest_add_entry "$target" "graphics" "$existed"; then
            log_error "Failed to record $target in the manifest; aborting."
            return 1
        fi
    fi
    return 0
}

# Pending-regeneration marker (#60 P1): install/uninstall edit or
# restore /etc/default/grub and then regenerate the boot configuration.
# If regeneration fails, that failure must not be forgotten on the next
# run just because rollback consumed the manifest records (uninstall)
# or nomodeset is no longer present in /proc/cmdline|grub (install).
# Record the pending regeneration in a marker file BEFORE editing the
# GRUB file (install) / before rollback (uninstall), and clear it only
# after a successful regeneration. All helpers are errexit-safe: they
# are called from functions whose callers dispatch with `|| exit 1` /
# `|| return 1`, which suppresses set -e inside the callee, so every
# failing command is checked explicitly and every path returns an
# explicit status.
graphics_pending_regen_file() {
    printf '%s\n' "${MANIFEST_DIR:-${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}}/graphics-regen.pending"
}

graphics_pending_regen_exists() {
    local pending_file
    pending_file="$(graphics_pending_regen_file)"
    if [ -e "$pending_file" ]; then
        return 0
    fi
    return 1
}

graphics_pending_regen_write() {
    local pending_file
    local pending_dir
    local pending_tmp
    pending_file="$(graphics_pending_regen_file)"
    pending_dir="$(dirname "$pending_file")"
    pending_tmp="${pending_file}.tmp.$$"
    if ! mkdir -p "$pending_dir" 2> /dev/null; then
        if ! sudo mkdir -p "$pending_dir"; then
            log_error "Failed to create pending-regeneration directory $pending_dir; aborting before editing the boot configuration."
            return 1
        fi
    fi
    if [ -w "$pending_dir" ]; then
        if ! printf '%s\n' "pending" > "$pending_tmp" 2> /dev/null; then
            rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
        if ! mv "$pending_tmp" "$pending_file" 2> /dev/null; then
            rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
    else
        if ! printf '%s\n' "pending" | sudo tee "$pending_tmp" > /dev/null; then
            sudo rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
        if ! sudo mv "$pending_tmp" "$pending_file"; then
            sudo rm -f "$pending_tmp" 2> /dev/null || true
            log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
            return 1
        fi
    fi
    if [ -e "$pending_file" ]; then
        return 0
    fi
    log_error "Failed to record pending GRUB/boot regeneration in $pending_file; aborting before editing the boot configuration."
    return 1
}

graphics_pending_regen_clear() {
    local pending_file
    pending_file="$(graphics_pending_regen_file)"
    if [ ! -e "$pending_file" ]; then
        return 0
    fi
    if rm -f "$pending_file" 2> /dev/null; then
        if [ ! -e "$pending_file" ]; then
            return 0
        fi
    fi
    if sudo rm -f "$pending_file"; then
        if [ ! -e "$pending_file" ]; then
            return 0
        fi
    fi
    # Clear failure is a warning only, never fatal: the marker stays in
    # place, the caller still reports success, and a later run simply
    # re-runs regeneration idempotently before clearing again.
    log_warn "Failed to clear pending GRUB/boot regeneration marker $pending_file; it will be retried (idempotent regeneration) on the next graphics install/uninstall run."
    return 0
}

# GRUB/boot regeneration shared by the install and uninstall paths (#41).
# Policy: a regeneration tool that exists but fails is an ERROR (rc 1) --
# the config file was already edited/restored, so claiming success would
# hide a stale boot configuration. No tool at all is unsupported on this
# system: WARN (rc 0) with instructions to regenerate manually. Callers
# must not invoke this under DRY_RUN (the boot-config wrapper also
# re-checks DRY_RUN defensively).
graphics_regenerate_grub() {
    local attempted=0
    if command -v update-grub > /dev/null 2>&1; then
        attempted=1
        if sudo update-grub; then
            return 0
        fi
        log_error "GRUB regeneration failed: 'update-grub' exited nonzero."
    fi
    if command -v grub-mkconfig > /dev/null 2>&1; then
        attempted=1
        if sudo grub-mkconfig -o /boot/grub/grub.cfg; then
            return 0
        fi
        log_error "GRUB regeneration failed: 'grub-mkconfig -o /boot/grub/grub.cfg' exited nonzero."
    fi
    if [ "$attempted" = "1" ]; then
        log_error "Bootloader configuration was edited/restored but NOT regenerated. Fix the GRUB error and regenerate manually (e.g. 'sudo update-grub'); pending regeneration is recorded and will be retried on the next graphics install/uninstall run."
        return 1
    fi
    log_warn "GRUB regeneration unsupported: neither update-grub nor grub-mkconfig found; regenerate the bootloader configuration manually if this system uses GRUB."
    return 0
}

graphics_regenerate_initramfs() {
    if command -v update-initramfs > /dev/null 2>&1; then
        if sudo update-initramfs -u; then
            return 0
        fi
        log_error "Initramfs regeneration failed: 'update-initramfs -u' exited nonzero. The edited/restored configuration was NOT baked into the initramfs; fix the error and re-run 'sudo update-initramfs -u'; pending regeneration is recorded and will be retried on the next graphics install/uninstall run."
        return 1
    fi
    log_warn "Initramfs regeneration unsupported: update-initramfs not found; regenerate the initramfs manually if this system uses one."
    return 0
}

graphics_regenerate_boot_config() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u)"
        return 0
    fi
    local rc=0
    graphics_regenerate_grub || rc=1
    graphics_regenerate_initramfs || rc=1
    return "$rc"
}

get_cdclk_khz() {
    local f val
    # CROS_CDCLK_INFO_FILE is a test seam (mirroring CROS_DMI_DIR): when
    # set, only that file is read, letting tests force low/optimal CDCLK
    # fixtures without i915 debugfs. Unset in production.
    local -a cdclk_candidates
    if [ -n "${CROS_CDCLK_INFO_FILE:-}" ]; then
        cdclk_candidates=("$CROS_CDCLK_INFO_FILE")
    else
        cdclk_candidates=(
            /sys/kernel/debug/dri/0/i915_cdclk_info
            /sys/kernel/debug/dri/1/i915_cdclk_info
            /sys/kernel/debug/dri/*/i915_cdclk_info
        )
    fi
    for f in "${cdclk_candidates[@]}"; do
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
    local service_file="/etc/systemd/system/chell-cdclk-fix.service"
    local installed_script="/usr/local/bin/chell-cdclk-fix.sh"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $installed_script (if exists)"
        log_dryrun "Would record in manifest: [graphics] $installed_script"
        log_dryrun "Would install portable copy $SCRIPT_DIR/fix-graphics.sh -> $installed_script"
        log_dryrun "Would backup file: $service_file (if exists)"
        log_dryrun "Would record in manifest: [graphics] $service_file"
        log_dryrun "Would record chell-cdclk-fix.service state in the manifest before overwriting $service_file"
        log_dryrun "Would install $service_file and enable chell-cdclk-fix.service"
        return 0
    fi

    # Mutating install requires the checkout backup/manifest helpers;
    # the installed worker copy alone must fail closed before any copy,
    # unit write, or enable is attempted (#39).
    graphics_require_backup_libs "install the CDCLK auto-fix service" || return 1

    # Preflight (#54 forward-compat): probe manifest readability
    # BEFORE the first backup/install mutation. rc > 1 (corrupt/
    # unreadable, ownership unknown) aborts here, before `sudo
    # install` can install a worker the manifest can no longer
    # describe. stderr deliberately NOT redirected (see
    # graphics_ensure_manifest_entry). No-behaviour-change defence
    # under the current lib (rc is only ever 0/1 there).
    local probe_rc=0
    manifest_has_target "$service_file" || probe_rc=$?
    if [ "$probe_rc" -gt 1 ]; then
        log_error "manifest corrupt/unreadable (manifest_has_target rc=$probe_rc for $service_file); aborting before install."
        return 1
    fi

    # Install a portable copy so the service does not depend on the git checkout path.
    # The copy is self-contained for its --cycle-dpms* runtime (fallback
    # loggers above); it must not be run as an installer (guard above).
    local existed_script=0
    if [ -e "$installed_script" ]; then
        existed_script=1
    fi
    if ! backup_file_manifest_aware "$installed_script" "graphics"; then
        log_error "Failed to back up/record $installed_script in the manifest; aborting before install."
        return 1
    fi
    if ! sudo install -Dm755 "$SCRIPT_DIR/fix-graphics.sh" "$installed_script"; then
        log_error "Failed to install $installed_script; aborting."
        return 1
    fi
    # Ensure manifest records it (backup_file_manifest_aware may have already added, but ensure idempotent)
    graphics_ensure_manifest_entry "$installed_script" "$existed_script" || return 1

    local existed_service=0
    if [ -e "$service_file" ]; then
        existed_service=1
    fi
    if ! backup_file_manifest_aware "$service_file" "graphics"; then
        log_error "Failed to back up/record $service_file in the manifest; aborting before writing the unit."
        return 1
    fi
    # Record service state BEFORE overwriting the unit: the state
    # must be captured from the pre-existing unit before we overwrite
    # it, so rollback can restore the original enable/active state
    # on uninstall. On a fresh install there is no pre-existing unit:
    # manifest_add_service's `systemctl cat` gate records nothing,
    # which is expected -- uninstall then treats the service as
    # never-enabled (handled at uninstall via was_existing, Stage 3).
    # Failures here propagate (#39 honesty): abort before writing or
    # enabling the unit.
    if ! manifest_add_service "chell-cdclk-fix.service" "graphics"; then
        log_error "Failed to record chell-cdclk-fix.service state in the manifest; aborting before writing $service_file."
        return 1
    fi
    # NOTE (#51): do not order After=graphical.target -- this unit is
    # WantedBy=graphical.target, and targets implicitly order after
    # their Wants units, so After=<own target> is a reciprocal ordering
    # cycle. Depend only on the actual display-manager prerequisites.
    local write_rc=0
    sudo bash -c "cat > '$service_file'" << SERVICE_EOF || write_rc=$?
[Unit]
Description=HP Chromebook 13 G1 CDCLK Fastboot Fix
After=gdm.service display-manager.service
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
    if [ "$write_rc" -ne 0 ]; then
        log_error "Failed to write $service_file; aborting."
        return 1
    fi

    if ! sudo chmod 644 "$service_file"; then
        log_error "Failed to chmod $service_file; aborting."
        return 1
    fi
    graphics_ensure_manifest_entry "$service_file" "$existed_service" || return 1
    # daemon-reload/enable failures below are propagated (#39
    # honesty): the success log is printed only after every step
    # (including the pre-write service-state snapshot above) succeeded.
    if ! sudo systemctl daemon-reload; then
        log_error "systemctl daemon-reload failed; chell-cdclk-fix.service was installed to $installed_script/$service_file but NOT enabled. Fix the error and re-run the installer."
        return 1
    fi
    if ! sudo systemctl enable chell-cdclk-fix.service; then
        log_error "systemctl enable chell-cdclk-fix.service failed; worker installed to $installed_script and unit written to $service_file, but the service is NOT enabled. Fix the error and re-run the installer."
        return 1
    fi
    log_success "Enabled chell-cdclk-fix.service to automate CDCLK elevation on boot (installed to $installed_script)."
    return 0
}

uninstall_graphics() {
    log_section "Uninstalling Graphics Fix (graphics)"
    local installed_script="/usr/local/bin/chell-cdclk-fix.sh"
    local service_file="/etc/systemd/system/chell-cdclk-fix.service"
    local grub_file="/etc/default/grub"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would disable chell-cdclk-fix.service and rollback graphics component"
        # Preview-only rc semantics (see the ownership pre-checks in the
        # real path below): rc 0 = tracked, 1 = untracked, > 1 =
        # manifest corrupt/unreadable so tracked status is UNKNOWN.
        # A dry run mutates nothing (never writes or clears the pending
        # regeneration marker), so rc > 1 warns and the preview
        # continues at rc 0, but it must NOT claim untracked-removal
        # or regeneration for paths whose ownership is unknown. The
        # real uninstall path aborts on rc > 1 instead. Untracked
        # worker/unit files are preserved by default in every preview
        # branch (never-rm-on-miss, #60 P1).
        local pending_regen=0
        if graphics_pending_regen_exists; then
            pending_regen=1
        fi
        if [ "$(type -t manifest_has_target 2> /dev/null)" = "function" ]; then
            local worker_rc=0
            local unit_rc=0
            local grub_rc=0
            manifest_has_target "$installed_script" || worker_rc=$?
            manifest_has_target "$service_file" || unit_rc=$?
            manifest_has_target "$grub_file" || grub_rc=$?
            if [ "$worker_rc" -gt 1 ] || [ "$unit_rc" -gt 1 ] || [ "$grub_rc" -gt 1 ]; then
                log_warn "manifest tracked status unknown (manifest corrupt/unreadable; manifest_has_target rc worker=$worker_rc unit=$unit_rc grub=$grub_rc); a real uninstall would abort before rollback/removal/regeneration"
                log_dryrun "Would preserve untracked $installed_script and $service_file (remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1) -- ownership unknown here, so no removal is claimed in this preview"
                log_dryrun "Would regenerate GRUB/boot configuration only if $grub_file is proven tracked -- ownership unknown here, so no regeneration is claimed in this preview"
            elif [ "$grub_rc" -eq 0 ]; then
                log_dryrun "Would regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u) after restoring $grub_file"
                log_dryrun "Would preserve untracked $installed_script and $service_file (remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)"
            elif [ "$pending_regen" = "1" ]; then
                log_dryrun "Would regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u) for pending regeneration from an earlier failed run"
                log_dryrun "Would preserve untracked $installed_script and $service_file (remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)"
            else
                log_dryrun "Would regenerate GRUB/boot configuration only if $grub_file is manifest-tracked for graphics or pending regeneration is recorded (not tracked and no pending regeneration)"
                log_dryrun "Would preserve untracked $installed_script and $service_file (remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)"
            fi
        else
            log_dryrun "Would regenerate GRUB/boot configuration only if $grub_file is manifest-tracked for graphics or pending regeneration is recorded (manifest helpers unavailable in this copy)"
            log_dryrun "Would preserve untracked $installed_script and $service_file (remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)"
        fi
        return 0
    fi

    # Uninstall requires the checkout backup/manifest helpers. Without
    # them there is no proven ownership record, so abort loudly rather
    # than rm-ing files that rollback may have just restored (#41).
    graphics_require_backup_libs "uninstall the graphics fix" || return 1

    # Determine manifest ownership BEFORE any disable/rollback/rm/regen
    # and before rollback consumes the records. manifest_has_target rc
    # semantics across backup.sh versions: 0 = tracked, 1 =
    # absent/untracked (the ba4d059 backup.sh also folds unreadable
    # manifests into 1), 2 = corrupt/malformed manifest record
    # (post-#40 backup.sh; this can fire for a malformed record owned
    # by ANOTHER component while rollback_component "graphics" would
    # still succeed by isolating that record). rc > 1 therefore means
    # ownership is UNKNOWN, not untracked: abort now rather than
    # treating just-restored was_existing originals as removable
    # fallback files (the #41 hazard) or skipping GRUB regen for a
    # tracked grub file. Forward+backward compatible: the old
    # backup.sh never returns 2 here, and a corrupt-JSON manifest
    # under it still fails loudly in rollback_component below.
    local worker_rc=0
    local unit_rc=0
    local grub_rc=0
    manifest_has_target "$installed_script" || worker_rc=$?
    manifest_has_target "$service_file" || unit_rc=$?
    manifest_has_target "$grub_file" || grub_rc=$?
    if [ "$worker_rc" -gt 1 ] || [ "$unit_rc" -gt 1 ] || [ "$grub_rc" -gt 1 ]; then
        log_error "manifest corrupt/unreadable (manifest_has_target rc worker=$worker_rc unit=$unit_rc grub=$grub_rc); cannot determine ownership, aborting uninstall before rollback/removal/regeneration. Fix the manifest and re-run --uninstall."
        return 1
    fi
    local worker_tracked=0
    local unit_tracked=0
    local grub_tracked=0
    if [ "$worker_rc" -eq 0 ]; then
        worker_tracked=1
    fi
    if [ "$unit_rc" -eq 0 ]; then
        unit_tracked=1
    fi
    if [ "$grub_rc" -eq 0 ]; then
        grub_tracked=1
    fi

    # Record pending regeneration BEFORE rollback consumes the manifest
    # records (#60 P1): if the GRUB file is tracked, rollback will
    # restore it and regeneration must still run afterwards; if a
    # marker already exists from an earlier failed run, re-writing it
    # (never downgrading/removing it here) keeps the pending regen
    # alive across this run's rollback consuming the records. Fail
    # closed before disable/rollback if the marker cannot be recorded.
    if [ "$grub_tracked" = "1" ] || graphics_pending_regen_exists; then
        graphics_pending_regen_write || return 1
    fi

    # Disable service before rollback so manifest service state can be restored
    if systemctl is-enabled chell-cdclk-fix.service 2> /dev/null; then
        sudo systemctl disable --now chell-cdclk-fix.service 2> /dev/null || true
    else
        sudo systemctl stop chell-cdclk-fix.service 2> /dev/null || true
    fi

    # Rollback tracked files via manifest (grub, modprobe, service,
    # script). Do NOT suppress stderr or swallow the rc (#41): on
    # failure, return nonzero WITHOUT rm-ing tracked files, leaving the
    # restored/partial state and manifest records intact for a retry.
    # setup.sh aggregates this rc into its uninstall failure flag.
    local rollback_rc=0
    rollback_component "graphics" || rollback_rc=$?
    if [ "$rollback_rc" -ne 0 ]; then
        log_error "Rollback of the graphics component failed (rc=$rollback_rc); leaving tracked worker/unit files and manifest records untouched for retry. Fix the manifest/backup problem and re-run --uninstall."
        return "$rollback_rc"
    fi

    # Rollback already removed tracked files that did not exist before
    # install and restored tracked files that did. NEVER-RM-ON-MISS
    # (#60 P1): an untracked worker/unit here may be a just-restored
    # was_existing original whose manifest record rollback just
    # consumed, so preserved-by-default is the only safe fallback --
    # a second uninstall (or a retry after a regen failure) must never
    # sudo rm restored originals merely because they now look
    # untracked. Removal of untracked files (legacy installs predating
    # the manifest) requires the explicit CROS_GRAPHICS_REMOVE_UNTRACKED=1
    # opt-in; an rm failure then accumulates into rc and the run still
    # continues to daemon-reload/regeneration instead of aborting early.
    local rc=0
    local preserved_untracked_paths=""
    if [ "$worker_tracked" = "1" ]; then
        log_info "Preserving $installed_script as restored/removed by manifest rollback (tracked for [graphics])."
    elif [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ]; then
        if ! sudo rm -f "$installed_script"; then
            log_error "Failed to remove untracked $installed_script after successful rollback."
            rc=1
        fi
    else
        preserved_untracked_paths="$preserved_untracked_paths $installed_script"
        log_warn "Preserving untracked $installed_script (not manifest-tracked; rollback may have restored an original that now looks untracked)."
    fi
    if [ "$unit_tracked" = "1" ]; then
        log_info "Preserving $service_file as restored/removed by manifest rollback (tracked for [graphics])."
    elif [ "${CROS_GRAPHICS_REMOVE_UNTRACKED:-0}" = "1" ]; then
        if ! sudo rm -f "$service_file"; then
            log_error "Failed to remove untracked $service_file after successful rollback."
            rc=1
        fi
    else
        preserved_untracked_paths="$preserved_untracked_paths $service_file"
        log_warn "Preserving untracked $service_file (not manifest-tracked; rollback may have restored an original that now looks untracked)."
    fi
    if [ -n "$preserved_untracked_paths" ]; then
        log_warn "Untracked graphics files were preserved; remove them manually with 'sudo rm -f$preserved_untracked_paths' or re-run uninstall with CROS_GRAPHICS_REMOVE_UNTRACKED=1 to remove untracked files."
    fi

    # Reload units (restored/removed unit files, restored enablement),
    # then regenerate the boot configuration if rollback restored the
    # tracked GRUB file or a pending regeneration was recorded --
    # the same regen sequence the install path runs. Unsupported (no
    # GRUB tool) warns with rc 0; a tool that exists but fails is an
    # error (see graphics_regenerate_grub). Attempt both steps even
    # if the first fails, then report honestly.
    if ! sudo systemctl daemon-reload; then
        log_error "systemctl daemon-reload failed after graphics rollback; run 'sudo systemctl daemon-reload' manually."
        rc=1
    fi
    if [ "$grub_tracked" = "1" ] || graphics_pending_regen_exists; then
        local regen_rc=0
        graphics_regenerate_boot_config || regen_rc=$?
        # Clear the marker only on wrapper rc 0, independent of the
        # daemon-reload outcome above. Note the wrapper rc conflates
        # "regenerated" with "no regeneration tool found (warned,
        # unsupported)": clearing on rc 0 in the warned case is
        # acceptable because there is nothing runnable to retry, and
        # the warning already told the user to regenerate manually.
        if [ "$regen_rc" -eq 0 ]; then
            graphics_pending_regen_clear
        else
            rc=1
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    log_success "Graphics fix uninstalled."
    return 0
}

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --cycle-dpms               Trigger DPMS cycle to elevate CDCLK"
    echo "  --cycle-dpms-if-needed     Trigger DPMS cycle only if CDCLK < 400 MHz"
    echo "  --install-service          Install persistent CDCLK auto-fix service"
    echo "  --uninstall, -u            Uninstall graphics fix and rollback configs"
    echo "                             Untracked worker/unit files are preserved unless CROS_GRAPHICS_REMOVE_UNTRACKED=1"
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
        install_autofix_service || exit 1
        exit 0
        ;;
    uninstall)
        uninstall_graphics || exit 1
        exit 0
        ;;
esac

# Mutation gate (#42) for the default install path: this fall-through edits
# GRUB, installs the i915 modprobe config and (below) the CDCLK service, so
# it must pass the same gate as --install-service before ANY mutation. The
# --cycle-dpms* runtime paths above exit before reaching this point and are
# intentionally exempt.
graphics_require_mutation_allowed || exit 1

# Backup/manifest guard for the default path (#39): before the first
# mutation below (GRUB edit), a non-dry-run must have lib/backup.sh
# available from the checkout. Dry-run previews do not call the backup
# helpers and are allowed to proceed without them.
if [ "${DRY_RUN:-0}" != "1" ]; then
    graphics_require_backup_libs "install the graphics configuration" || exit 1
fi

log_section "Graphics & Display Pipeline Diagnosis for Chell (HD515 i915)"
echo "Current cmdline: $(cat /proc/cmdline 2> /dev/null | tr ' ' '\n' | grep -E 'nomodeset|quiet|i915' || true)"
if [ -f /etc/default/grub ]; then
    echo "GRUB file: $(grep GRUB_CMDLINE_LINUX_DEFAULT /etc/default/grub 2>&1 | head -1)"
else
    echo "GRUB file: (not found - /etc/default/grub missing)"
fi
echo "Driver now: $(readlink /sys/class/drm/card*/device/driver 2>&1 | head -1 | xargs basename 2> /dev/null || echo none)"

cdclk_khz="$(get_cdclk_khz)"
if [ -n "$cdclk_khz" ] && [ "$cdclk_khz" -gt 0 ] 2> /dev/null; then
    echo "Current CDCLK: ${cdclk_khz} kHz (Required: >= 361310 kHz / 450 MHz)"
fi

# 1. Check and fix nomodeset
GRUB_FILE="/etc/default/grub"
has_nomodeset=0
if grep -q "nomodeset" /proc/cmdline 2> /dev/null; then
    has_nomodeset=1
elif [ -f "$GRUB_FILE" ] && grep -q "nomodeset" "$GRUB_FILE" 2> /dev/null; then
    has_nomodeset=1
fi
# Pending regeneration (#60 P1): branch on has_nomodeset OR a recorded
# pending regeneration. A retry after a regen failure whose nomodeset
# was file-only would otherwise see has_nomodeset=0 (the first run's
# sed already removed it from the GRUB file and /proc/cmdline never
# had it), skip regeneration entirely and still exit 0. The marker is
# written before the sed below and cleared only after a successful
# regeneration, so the retry regenerates here; dry-runs never write
# or clear the marker.
pending_regen=0
needs_regen=0
if graphics_pending_regen_exists; then
    pending_regen=1
fi
if [ "$has_nomodeset" = "1" ] || [ "$pending_regen" = "1" ]; then
    needs_regen=1
fi
if [ "$needs_regen" = "1" ]; then
    if [ "$has_nomodeset" = "1" ]; then
        log_info "nomodeset detected - removing from $GRUB_FILE"
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$has_nomodeset" = "1" ]; then
            log_dryrun "Would backup file: $GRUB_FILE"
            log_dryrun "Would sed -i 's/ *nomodeset//g' $GRUB_FILE && regenerate GRUB/boot configuration (update-grub/grub-mkconfig and update-initramfs -u if present)"
        else
            log_dryrun "Would regenerate GRUB/boot configuration (pending regeneration from an earlier failed run)"
        fi
    else
        if [ -f "$GRUB_FILE" ]; then
            if ! backup_file_manifest_aware "$GRUB_FILE" "graphics"; then
                log_error "Failed to back up/record $GRUB_FILE in the manifest; aborting before editing the boot configuration."
                exit 1
            fi
            # Fail closed BEFORE sed: without a recorded pending
            # regeneration, a later regen failure could be forgotten
            # by a retry (nomodeset already sed'ed away above).
            graphics_pending_regen_write || exit 1
            if ! sudo sed -i 's/ *nomodeset//g' "$GRUB_FILE"; then
                log_error "Failed to remove nomodeset from $GRUB_FILE via sed; aborting. Pending regeneration is recorded and will be retried on the next graphics install/uninstall run."
                exit 1
            fi
            grep GRUB_CMDLINE_LINUX_DEFAULT "$GRUB_FILE" || true
            # Regen honesty (#41 review): a present-but-failing GRUB or
            # initramfs tool is an error and aborts nonzero here --
            # the config file is already edited, so the message in
            # graphics_regenerate_* says it was NOT regenerated and
            # how to recover. The marker persists on failure. No tool
            # at all warns (unsupported, rc 0).
            graphics_regenerate_boot_config || exit 1
            graphics_pending_regen_clear
            if [ "$has_nomodeset" = "1" ]; then
                log_success "Removed nomodeset from GRUB."
            else
                log_success "GRUB/boot configuration regenerated (pending regeneration completed)."
            fi
        else
            log_warn "GRUB file not found; cannot remove nomodeset from $GRUB_FILE"
        fi
    fi
fi

# 2. Check and configure modprobe parameters
MODPROBE_CONF="/etc/modprobe.d/99-hp-chell-power.conf"
if [ ! -f "$MODPROBE_CONF" ] || ! grep -q "enable_psr=0" "$MODPROBE_CONF" 2> /dev/null; then
    log_info "Configuring i915 tuning in $MODPROBE_CONF..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $MODPROBE_CONF (if exists)"
        log_dryrun "Would record in manifest: [graphics] $MODPROBE_CONF"
        log_dryrun "Install -D -m 0644 $ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf -> $MODPROBE_CONF (or embedded options)"
    else
        if ! backup_file_manifest_aware "$MODPROBE_CONF" "graphics"; then
            log_error "Failed to back up/record $MODPROBE_CONF in the manifest; aborting before installing the i915 tuning config."
            exit 1
        fi
        if ! sudo mkdir -p "$(dirname "$MODPROBE_CONF")"; then
            log_error "Failed to create $(dirname "$MODPROBE_CONF") for $MODPROBE_CONF; aborting."
            exit 1
        fi
        # Prefer source file if present, else embedded fallback
        if [ -f "$ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf" ]; then
            if ! sudo install -D -m 0644 "$ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf" "$MODPROBE_CONF"; then
                log_error "Failed to install $MODPROBE_CONF from $ROOT_DIR/power/modprobe.d/99-hp-chell-power.conf; aborting."
                exit 1
            fi
        else
            modprobe_write_rc=0
            sudo bash -c "cat > '$MODPROBE_CONF'" << 'CONF_EOF' || modprobe_write_rc=$?
# HP Chromebook 13 G1 (Chell) Graphics & Wireless Tuning
options i915 enable_psr=0 enable_fbc=0 enable_dc=0
options iwlwifi power_save=1 uapsd_disable=0
CONF_EOF
            if [ "$modprobe_write_rc" -ne 0 ]; then
                log_error "Failed to write $MODPROBE_CONF; aborting."
                exit 1
            fi
            if ! sudo chmod 644 "$MODPROBE_CONF"; then
                log_error "Failed to chmod $MODPROBE_CONF; aborting."
                exit 1
            fi
        fi
        log_success "Installed $MODPROBE_CONF"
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

# 4. Install / refresh the persistent service unconditionally (#39):
# install_autofix_service is manifest-aware (first backup wins) and
# handles DRY_RUN itself, so re-running the default path refreshes a
# previously installed (possibly broken) worker/unit instead of
# skipping it merely because a unit file already exists. A failure
# (enable/daemon-reload/manifest) aborts nonzero before the final
# success log below.
install_autofix_service || exit 1

log_success "Graphics configuration and verification completed."
