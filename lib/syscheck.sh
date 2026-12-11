#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/syscheck.sh - Hardware & Firmware Compatibility Pre-flight Checks (Chell / AVS)

if [ -n "${_LIB_SYSCHECK_SH_LOADED:-}" ]; then
    return 0
fi
_LIB_SYSCHECK_SH_LOADED=1

SCRIPT_DIR_SYSCHECK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/logger.sh
source "$SCRIPT_DIR_SYSCHECK/logger.sh"

# ---- DMI tier detection & mutation gate (#42) ----
# Tier precedence: an exact Chell match in ANY DMI field wins over a related
# Lars/Glados match, which wins over unrelated. DMI values are normalised
# (trimmed, lower-cased) before matching. The DMI directory can be overridden
# with CROS_DMI_DIR (tests/CI fixtures), mirroring the CROS_AVS_*_FILE
# overrides in audio/install-audio.sh.
# Only Skylake-Y Lars/Glados family is valid for Chell; Hatch/CometLake
# (dratini/jinlon) is intentionally NOT matched to avoid cross-generation
# AVS mis-deployment.

_syscheck_dmi_value() {
    # $1 = DMI file name; print trimmed value, or nothing when missing/empty.
    local file="${CROS_DMI_DIR:-/sys/class/dmi/id}/$1"
    local value=""
    if [ -f "$file" ]; then
        value="$(cat "$file" 2> /dev/null | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    fi
    printf '%s' "$value"
}

_syscheck_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

syscheck_dmi_tier() {
    # Print exactly one of: exact | related | unrelated | unknown
    #   exact     - any field matches *chell* or *hp*chromebook*13*g1*
    #   related   - any field matches *lars* or *glados* (but not exact)
    #   unrelated - DMI present but no match above
    #   unknown   - DMI files missing/empty (or directory absent)
    local board_name product_name sys_vendor product_family
    board_name="$(_syscheck_dmi_value board_name)"
    product_name="$(_syscheck_dmi_value product_name)"
    sys_vendor="$(_syscheck_dmi_value sys_vendor)"
    product_family="$(_syscheck_dmi_value product_family)"

    if [ -z "$board_name" ] && [ -z "$product_name" ] && [ -z "$sys_vendor" ] && [ -z "$product_family" ]; then
        echo "unknown"
        return 0
    fi

    local -a fields=(
        "$(_syscheck_lower "$board_name")"
        "$(_syscheck_lower "$product_name")"
        "$(_syscheck_lower "$sys_vendor")"
        "$(_syscheck_lower "$product_family")"
    )
    local value
    # Exact matches across ALL fields are checked first, so an exact Chell
    # identity in one field wins over a related Lars/Glados value in another.
    for value in "${fields[@]}"; do
        case "$value" in
            *chell* | *hp*chromebook*13*g1*)
                echo "exact"
                return 0
                ;;
        esac
    done
    for value in "${fields[@]}"; do
        case "$value" in
            *lars* | *glados*)
                echo "related"
                return 0
                ;;
        esac
    done
    echo "unrelated"
}

# Alias using the check_* naming convention of the other helpers below.
check_dmi_tier() {
    syscheck_dmi_tier "$@"
}

check_dmi_board() {
    # Compatibility wrapper for diagnostic callers: rc 0 for exact+related.
    local board_name product_name sys_vendor product_family
    board_name="$(_syscheck_dmi_value board_name)"
    product_name="$(_syscheck_dmi_value product_name)"
    sys_vendor="$(_syscheck_dmi_value sys_vendor)"
    product_family="$(_syscheck_dmi_value product_family)"
    if [ -z "$board_name" ]; then
        board_name="Unknown"
    fi
    if [ -z "$product_name" ]; then
        product_name="Unknown"
    fi
    if [ -z "$sys_vendor" ]; then
        sys_vendor="Unknown"
    fi
    if [ -z "$product_family" ]; then
        product_family="Unknown"
    fi

    log_info "Detected Hardware:"
    log_info "  - Vendor:  $sys_vendor"
    log_info "  - Product: $product_name"
    log_info "  - Board:   $board_name"
    log_info "  - Family:  $product_family"

    local tier
    tier="$(syscheck_dmi_tier)"
    case "$tier" in
        exact)
            log_success "Target Chromebook board ($board_name) matches HP Chromebook 13 G1 / Chell platform (tier: exact)."
            return 0
            ;;
        related)
            log_success "Target device board ($board_name) / product ($product_name) / family ($product_family) matches related Lars/Glados platform (tier: related); exact Chell verification not established."
            return 0
            ;;
        unknown)
            log_warn "DMI information unavailable (tier: unknown; CROS_DMI_DIR=${CROS_DMI_DIR:-/sys/class/dmi/id}). Generic Chromebook compatibility logic will be applied."
            return 1
            ;;
        *)
            log_warn "Board '$board_name' / Product '$product_name' is not Chell/Lars (tier: unrelated). Generic Chromebook compatibility logic will be applied."
            return 1
            ;;
    esac
}

syscheck_require_mutation_allowed() {
    # $1 = component label (required for diagnostics)
    # $2 = optional policy: "allow-related" permits the related tier without
    #      opt-in (keyboard hwdb targets Lars/Glados); anything else is
    #      treated as exact-only. Unknown policies fail closed.
    # Returns 0 only for exact-tier hardware, the keyboard related
    # exception, DRY_RUN previews, or explicit opt-in via
    # CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified.
    local component="${1:-component}"
    local policy="${2:-exact-only}"
    local tier
    tier="$(syscheck_dmi_tier)"

    case "$tier" in
        exact)
            log_success "syscheck: exact HP Chromebook 13 G1 / Chell DMI verified (tier: exact); $component mutation allowed."
            return 0
            ;;
    esac

    if [ "$tier" = "related" ] && [ "$policy" = "allow-related" ]; then
        log_warn "syscheck: related Lars/Glados hardware (tier: related); $component allowed by component policy without exact Chell verification."
        return 0
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_warn "syscheck: DRY_RUN=1; $component mutation gate bypassed for preview only (tier: $tier). No changes will be made."
        return 0
    fi

    if [ "${CROS_ENABLEMENT_ALLOW_UNVERIFIED:-0}" = "1" ]; then
        log_warn "syscheck: CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; $component allowed on unverified hardware (tier: $tier). Device-specific settings may not apply."
        return 0
    fi

    log_error "syscheck: refusing to mutate unverified hardware for $component (tier: $tier)."
    log_error "Remedy: run on an exact HP Chromebook 13 G1 (Chell), or re-run with --allow-unverified (or CROS_ENABLEMENT_ALLOW_UNVERIFIED=1) if you intentionally want to proceed on this machine."
    log_error "Diagnostics (--check) and uninstall/rollback remain available without opt-in."
    return 1
}

# ---- AVS (Chell) checks ----

check_avs_audio_modules() {
    local mods=(snd_soc_avs snd_soc_avs_ssm4567 snd_soc_avs_nau8825 snd_soc_avs_dmic snd_soc_avs_hdaudio)
    local missing=0
    for m in "${mods[@]}"; do
        if lsmod | grep -qw "$m"; then
            log_success "AVS module loaded: $m"
        else
            log_warn "AVS module NOT loaded: $m"
            missing=1
        fi
    done
    if [ "$missing" -eq 0 ]; then
        return 0
    else
        log_warn "Some AVS modules not loaded. Check kernel config CONFIG_SND_SOC_INTEL_AVS."
        return 1
    fi
}

check_avs_firmware_files() {
    local found=0
    if ls /lib/firmware/intel/avs/*.zst 1> /dev/null 2>&1; then
        found=1
    fi
    if ls /lib/firmware/intel/avs/skl/*.zst 1> /dev/null 2>&1; then
        found=1
    fi
    if [ "$found" -eq 1 ]; then
        log_success "AVS firmware present in /lib/firmware/intel/avs/ (incl. skl/dsp_basefw.bin.zst)"
        return 0
    else
        log_warn "AVS firmware not found in /lib/firmware/intel/avs/. Install linux-firmware."
        return 1
    fi
}

check_avs_mixer() {
    if amixer -cSSM4567 cget name='DSP Volume' 2> /dev/null | grep -q "values=0"; then
        log_warn "SSM4567 DSP Volume is 0 (muted) - run audio/install-audio.sh"
        return 1
    else
        log_success "SSM4567 DSP Volume OK"
        return 0
    fi
}

check_cros_ec_device() {
    if [ -e /dev/cros_ec ] || [ -e /dev/cros-ec ]; then
        log_success "ChromeOS EC device node present."
        return 0
    else
        log_warn "ChromeOS EC device node not found (/dev/cros_ec). Is cros_ec_chardev loaded?"
        return 1
    fi
}

# ---- Deprecated wrappers for backward compatibility (Dratini/SOF era) ----

check_cros_fp_device() {
    log_warn "check_cros_fp_device is deprecated for Chell (no fingerprint hardware)."
    check_cros_ec_device
}

check_sof_audio_modules() {
    log_warn "check_sof_audio_modules is deprecated for Chell (uses AVS, not SOF)."
    check_avs_audio_modules
}

check_sof_firmware_files() {
    log_warn "check_sof_firmware_files is deprecated for Chell (uses AVS)."
    check_avs_firmware_files
}
