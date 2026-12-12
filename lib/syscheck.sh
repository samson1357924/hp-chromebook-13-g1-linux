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
# Tier is decided by product_name first, then board_name alone:
#   product chell -> exact, related -> related, other -> unrelated;
#   product none (empty/generic) -> board chell/related/other map the
#   same way, board none -> unknown. sys_vendor is used only for the
#   HP "chromebook 13 g1" product fallback (HP-family means the
#   anchored leading-token vendor, see _syscheck_dmi_vendor_is_hp_family;
#   the full "hp chromebook 13 g1" sequence is vendor-gated the same way, and
#   board_name gets no vendor fallback); product_family is display
#   only and never affects classification. Matching is whole-token on
#   a normalised (lowercase, non-alphanumeric runs collapsed to one
#   space) first-line-only DMI value, so substrings such as Mitchell,
#   Chella or G10/G1x do not match. A field containing both Chell and
#   Lars/Glados tokens is a conflict and its class is "other".
# CROS_DMI_DIR may point at fixtures, but any override of the real
# /sys/class/dmi/id source is SIMULATED: the tier stays pure, yet the
# mutation gate refuses to treat it as verified hardware (dry-run
# preview and explicit --allow-unverified opt-in still pass).
# Keyboard-only exception: policy "allow-keyboard-hwdb" passes without
# opt-in only on the real source when vendor+product match a shipped
# rule in keyboard/90-chromebook-keyboard.hwdb (see
# syscheck_keyboard_hwdb_applies: normalised whole-token allowlist AND
# raw case-sensitive hwdb glob match on the kernel modalias read from
# the same DMI source). The raw side reads the kernel modalias from
# ${CROS_DMI_DIR}/modalias and fails closed when it is unavailable; no
# synthetic field assembly is performed. Exact tier short-circuits
# before that helper, so helper false does not mean gate false on the
# exact tier. Only Skylake-Y Lars/Glados family is related for Chell;
# Hatch/CometLake (dratini/jinlon) is not a Chell tier match
# (dratini/hatch appear only in the keyboard pair).

_syscheck_dmi_value() {
    # $1 = DMI file name; print trimmed first-line value, or nothing.
    local file="${CROS_DMI_DIR:-/sys/class/dmi/id}/$1"
    local value=""
    if [ -f "$file" ]; then
        value="$(head -n 1 "$file" 2> /dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    fi
    printf '%s' "$value"
}

_syscheck_keyboard_hwdb_raw_modalias() {
    # Print the kernel modalias (first line of the modalias DMI file),
    # stripping a single trailing CR only (CRLF handling): no trimming
    # and no interior-CR removal, like the real kernel modalias. Returns
    # nothing (fail-closed) when the file is missing or unreadable.
    # Contrast _syscheck_dmi_value.
    local file="${CROS_DMI_DIR:-/sys/class/dmi/id}/modalias"
    local value=""
    if [ -f "$file" ]; then
        value="$(head -n 1 "$file" 2> /dev/null)"
        value="${value%$'\r'}"
    fi
    printf '%s' "$value"
}

_syscheck_dmi_normalize() {
    # $1 = raw DMI value; print token string: LC_ALL=C lowercase, every
    # run of non-[a-z0-9] collapsed to a single space, trimmed.
    printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -e 's/[^a-z0-9][^a-z0-9]*/ /g' -e 's/^ //' -e 's/ $//'
}

_syscheck_dmi_has_token() {
    # $1 = normalised string, $2 = one token or a token sequence.
    # Whole-token matching via the padded string " $norm ".
    case " $1 " in
        *" $2 "*)
            return 0
            ;;
    esac
    return 1
}

_syscheck_dmi_vendor_is_hp_family() {
    # $1 = normalised vendor. True iff HP-family by leading token(s):
    # first token "hp", or first two tokens "hewlett packard"
    # (mirrors the hwdb svn prefix anchoring). Any-token matches such
    # as "Not HP" do not count.
    local vendor_norm="$1"
    if [ "$vendor_norm" = "hp" ] || [ "${vendor_norm#hp }" != "$vendor_norm" ] \
        || [ "$vendor_norm" = "hewlett packard" ] || [ "${vendor_norm#hewlett packard }" != "$vendor_norm" ]; then
        return 0
    fi
    return 1
}

_syscheck_dmi_identity_class() {
    # $1 = field ("board" or "product"), $2 = raw value,
    # $3 = normalised vendor (product HP-sequence fallback only).
    # Prints one of: chell | related | other | none
    local field="$1" raw="$2" vendor_norm="${3:-}"
    local norm
    norm="$(_syscheck_dmi_normalize "$raw")"
    if [ -z "$norm" ]; then
        echo "none"
        return 0
    fi
    case " $norm " in
        " base board " | " to be filled by o e m " | " default string " | " not applicable " | " unknown " | " none " | " tbd " | " n a " | " not specified " | " system product name ")
            echo "none"
            return 0
            ;;
    esac

    local is_chell=0 is_related=0
    if _syscheck_dmi_has_token "$norm" "chell"; then
        is_chell=1
    fi
    if [ "$field" = "product" ] && [ "$is_chell" -eq 0 ] && _syscheck_dmi_has_token "$norm" "chromebook 13 g1"; then
        if _syscheck_dmi_vendor_is_hp_family "$vendor_norm"; then
            is_chell=1
        fi
    fi
    if _syscheck_dmi_has_token "$norm" "lars" || _syscheck_dmi_has_token "$norm" "glados"; then
        is_related=1
    fi

    if [ "$is_chell" -eq 1 ] && [ "$is_related" -eq 1 ]; then
        # Intra-field conflict: Chell and Lars/Glados in one field.
        echo "other"
    elif [ "$is_chell" -eq 1 ]; then
        echo "chell"
    elif [ "$is_related" -eq 1 ]; then
        echo "related"
    else
        echo "other"
    fi
}

_syscheck_dmi_tier_from_values() {
    # $1 = board_name, $2 = product_name, $3 = sys_vendor (all raw).
    # product_family is deliberately absent: display only, never used.
    local board_name="$1" product_name="$2" sys_vendor="$3"
    local vendor_norm product_class board_class
    vendor_norm="$(_syscheck_dmi_normalize "$sys_vendor")"
    product_class="$(_syscheck_dmi_identity_class product "$product_name" "$vendor_norm")"
    case "$product_class" in
        chell)
            echo "exact"
            return 0
            ;;
        related)
            echo "related"
            return 0
            ;;
        other)
            echo "unrelated"
            return 0
            ;;
    esac
    board_class="$(_syscheck_dmi_identity_class board "$board_name" "$vendor_norm")"
    case "$board_class" in
        chell)
            echo "exact"
            ;;
        related)
            echo "related"
            ;;
        other)
            echo "unrelated"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

syscheck_dmi_tier() {
    # Print exactly one of: exact | related | unrelated | unknown
    # Pure function of the DMI values: it does not consider whether
    # the source is simulated (that is the mutation gate's job).
    local board_name product_name sys_vendor
    board_name="$(_syscheck_dmi_value board_name)"
    product_name="$(_syscheck_dmi_value product_name)"
    sys_vendor="$(_syscheck_dmi_value sys_vendor)"
    _syscheck_dmi_tier_from_values "$board_name" "$product_name" "$sys_vendor"
}

# Alias using the check_* naming convention of the other helpers below.
check_dmi_tier() {
    syscheck_dmi_tier "$@"
}

_syscheck_dmi_simulated() {
    # True (rc 0) iff CROS_DMI_DIR is set/non-empty (after stripping
    # trailing slashes) and is not the real /sys/class/dmi/id source.
    local dir="${CROS_DMI_DIR:-}"
    if [ -z "$dir" ]; then
        return 1
    fi
    while [ "${#dir}" -gt 1 ] && [ "${dir%/}" != "$dir" ]; do
        dir="${dir%/}"
    done
    if [ "$dir" = "/sys/class/dmi/id" ]; then
        return 1
    fi
    return 0
}

_syscheck_keyboard_hwdb_raw_glob_matches() {
    # $1 = raw modalias string (kernel modalias, first line, single
    # trailing CR stripped). Build evdev:atkbd:${modalias} and
    # case-match it against the patterns mirroring
    # keyboard/90-chromebook-keyboard.hwdb L7-22 verbatim. Keep in sync
    # with hwdb L7-22. The case match runs in a subshell with nocasematch
    # forced off, so matching is always case-sensitive (like shipped hwdb
    # matching) regardless of any caller nocasematch setting; the
    # caller's option is untouched. Returns 1 (fail-closed) when the
    # modalias is empty.
    local raw_modalias="${1:-}"
    if [ -z "$raw_modalias" ]; then
        return 1
    fi
    local modalias="evdev:atkbd:${raw_modalias}"
    (
        shopt -u nocasematch
        case "$modalias" in
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*Chell*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*chell*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*Glados*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*glados*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*Lars*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHP*:pn*HP*Chromebook*13*G1*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHP*:pn*Chell*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHewlett-Packard*:pn*HP*Chromebook*13*G1*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHewlett-Packard*:pn*Chell*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*Dratini*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*dratini*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnGoogle*:pn*Hatch*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHP*:pnHP*Pro*c640*Chromebook*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHP*:pn*c640*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHewlett-Packard*:pnHP*Pro*c640*Chromebook*:pvr*)
                exit 0
                ;;
            evdev:atkbd:dmi:bvn*:bvr*:bd*:svnHewlett-Packard*:pn*c640*:pvr*)
                exit 0
                ;;
        esac
        exit 1
    )
}

syscheck_keyboard_hwdb_applies() {
    # True (rc 0) iff BOTH sides match a shipped rule in
    # keyboard/90-chromebook-keyboard.hwdb (intersection, keep in sync
    # with hwdb L7-22):
    #   1. normalised whole-token allowlist: Google + product token
    #      chell/glados/lars/dratini/hatch, or HP-family + product token
    #      chell, product token c640, or the contiguous full sequence
    #      hp chromebook 13 g1 (the bare chromebook 13 g1 sequence alone
    #      is not a pair product). The vendor is anchored to the leading
    #      token(s), mirroring the hwdb svn prefix: Google only when the
    #      first vendor token is google; HP-family only when the first
    #      token is hp or the first two tokens are hewlett packard.
    #   2. raw case-sensitive hwdb glob match on the kernel modalias
    #      read from the same DMI source (see
    #      _syscheck_keyboard_hwdb_raw_glob_matches), so normalised-only
    #      variants the shipped hwdb cannot match (e.g. Google/lars,
    #      HP/chell) do not pass here. The raw side fails closed when
    #      the modalias is unavailable; no synthetic field assembly is
    #      performed. Board and family are not consulted. Exact tier
    #      short-circuits before this helper in the gate, so helper
    #      false != gate false on the exact tier.
    local vendor_norm product_norm modalias
    local token_ok=0
    vendor_norm="$(_syscheck_dmi_normalize "$(_syscheck_dmi_value sys_vendor)")"
    product_norm="$(_syscheck_dmi_normalize "$(_syscheck_dmi_value product_name)")"
    modalias="$(_syscheck_keyboard_hwdb_raw_modalias)"

    if [ "$vendor_norm" = "google" ] || [ "${vendor_norm#google }" != "$vendor_norm" ]; then
        if _syscheck_dmi_has_token "$product_norm" "chell" \
            || _syscheck_dmi_has_token "$product_norm" "glados" \
            || _syscheck_dmi_has_token "$product_norm" "lars" \
            || _syscheck_dmi_has_token "$product_norm" "dratini" \
            || _syscheck_dmi_has_token "$product_norm" "hatch"; then
            token_ok=1
        fi
    fi
    if _syscheck_dmi_vendor_is_hp_family "$vendor_norm"; then
        if _syscheck_dmi_has_token "$product_norm" "chell" \
            || _syscheck_dmi_has_token "$product_norm" "c640" \
            || _syscheck_dmi_has_token "$product_norm" "hp chromebook 13 g1"; then
            token_ok=1
        fi
    fi

    if [ "$token_ok" -eq 1 ] && [ -n "$modalias" ] && _syscheck_keyboard_hwdb_raw_glob_matches "$modalias"; then
        return 0
    fi
    return 1
}

check_dmi_board() {
    # Compatibility wrapper for diagnostic callers: rc 0 for exact+related.
    local board_name product_name sys_vendor product_family
    board_name="$(_syscheck_dmi_value board_name)"
    product_name="$(_syscheck_dmi_value product_name)"
    sys_vendor="$(_syscheck_dmi_value sys_vendor)"
    product_family="$(_syscheck_dmi_value product_family)"

    local tier sim_suffix=""
    tier="$(_syscheck_dmi_tier_from_values "$board_name" "$product_name" "$sys_vendor")"
    if _syscheck_dmi_simulated; then
        sim_suffix=" (simulated DMI source)"
    fi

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

    case "$tier" in
        exact)
            log_success "DMI identity ($product_name / $board_name) matches HP Chromebook 13 G1 / Chell platform (tier: exact)$sim_suffix."
            return 0
            ;;
        related)
            log_warn "DMI identity ($product_name / $board_name) matches related Lars/Glados platform (tier: related)$sim_suffix; exact Chell verification not established."
            return 0
            ;;
        unknown)
            log_warn "DMI information unavailable (tier: unknown; CROS_DMI_DIR=${CROS_DMI_DIR:-/sys/class/dmi/id})$sim_suffix. Mutating installs are refused without --allow-unverified; diagnostics remain available."
            return 1
            ;;
        *)
            log_warn "Board '$board_name' / Product '$product_name' is not Chell/Lars (tier: unrelated)$sim_suffix. Mutating installs are refused without --allow-unverified; diagnostics remain available."
            return 1
            ;;
    esac
}

syscheck_require_mutation_allowed() {
    # $1 = component label (required for diagnostics)
    # $2 = optional policy: "allow-keyboard-hwdb" permits the install
    #      without opt-in only when the DMI source is real and the
    #      vendor+product pair matches a shipped keyboard hwdb rule
    #      (see syscheck_keyboard_hwdb_applies); anything else is
    #      treated as exact-only. Unknown policies fail closed.
    # Returns 0 only for exact-tier hardware on the real DMI source,
    # the keyboard hwdb pair exception, DRY_RUN previews, or explicit
    # opt-in via CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified.
    # A simulated (fixture) DMI source never counts as verified
    # hardware here, regardless of tier; the tier itself stays pure.
    local component="${1:-component}"
    local policy="${2:-exact-only}"
    local tier
    tier="$(syscheck_dmi_tier)"

    # Values other than the canonical "0"/"1" are not recognised and
    # are treated as 0 (real run); unset/empty and "0" stay silent.
    if [ -n "${DRY_RUN:-}" ] && [ "${DRY_RUN:-}" != "0" ] && [ "${DRY_RUN:-}" != "1" ]; then
        log_warn "syscheck: DRY_RUN='${DRY_RUN:-}' is not recognised; treated as 0 (real run). Only DRY_RUN=1 enables preview mode."
    fi
    if [ -n "${CROS_ENABLEMENT_ALLOW_UNVERIFIED:-}" ] && [ "${CROS_ENABLEMENT_ALLOW_UNVERIFIED:-}" != "0" ] && [ "${CROS_ENABLEMENT_ALLOW_UNVERIFIED:-}" != "1" ]; then
        log_warn "syscheck: CROS_ENABLEMENT_ALLOW_UNVERIFIED='${CROS_ENABLEMENT_ALLOW_UNVERIFIED:-}' is not recognised; treated as 0 (real run). Only CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified opts in."
    fi

    local simulated=0
    if _syscheck_dmi_simulated; then
        simulated=1
        log_warn "syscheck: DMI source is SIMULATED (CROS_DMI_DIR=${CROS_DMI_DIR:-}); tier '$tier' is NOT verified hardware and cannot authorise a real mutation."
    fi

    if [ "$simulated" -eq 0 ] && [ "$tier" = "exact" ]; then
        log_success "syscheck: exact HP Chromebook 13 G1 / Chell DMI verified (tier: exact); $component mutation allowed."
        return 0
    fi

    if [ "$simulated" -eq 0 ] && [ "$policy" = "allow-keyboard-hwdb" ] && syscheck_keyboard_hwdb_applies; then
        log_warn "syscheck: vendor/product pair matches a shipped keyboard hwdb rule (tier: $tier); $component allowed by component policy (allow-keyboard-hwdb) without exact Chell verification."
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
    if [ "$simulated" -eq 1 ]; then
        log_error "Remedy: fixture/simulated DMI source (CROS_DMI_DIR) is not verified hardware; re-run with --allow-unverified (or CROS_ENABLEMENT_ALLOW_UNVERIFIED=1) for a real mutation, or run on an exact HP Chromebook 13 G1 (Chell) with the real DMI source."
    else
        log_error "Remedy: run on an exact HP Chromebook 13 G1 (Chell), or re-run with --allow-unverified (or CROS_ENABLEMENT_ALLOW_UNVERIFIED=1) if you intentionally want to proceed on this machine."
    fi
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
