#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/c640-ec-control.sh - ChromeOS EC Control Utility for HP Chromebook 13 G1 (Chell)
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Resolve lib dir for both layouts:
#   repo/dev:   <repo>/lib
#   installed:  /usr/local/lib/c640-ec (deployed by ec/install-ec.sh, legacy c640 prefix kept for backward compat)
LIB_DIR=""
for cand in "$ROOT_DIR/lib" "/usr/local/lib/c640-ec"; do
    if [ -f "$cand/logger.sh" ] && [ -f "$cand/syscheck.sh" ]; then
        LIB_DIR="$cand"
        break
    fi
done
if [ -z "$LIB_DIR" ]; then
    echo "c640-ec-control: required libraries (lib/logger.sh, lib/syscheck.sh) not found; re-run ./ec/install-ec.sh" >&2
    exit 1
fi

# shellcheck source=lib/logger.sh
source "$LIB_DIR/logger.sh"
# shellcheck source=lib/syscheck.sh
source "$LIB_DIR/syscheck.sh"

# Test seams (honored only when C640_ALLOW_SEAMS=1; production
# defaults are byte-identical when seams are unset or not allowed).
# C640_ALLOW_SEAMS gates all of: C640_BAT0_DIR, C640_AC_DIR,
# C640_KBLIGHT_DIR, C640_ECTOOL_BIN, C640_DAEMON_INTERVAL_S.
# Production units/hook/installer never set C640_ALLOW_SEAMS.
_C640_SEAMS_ALLOWED=0
if [ "${C640_ALLOW_SEAMS:-}" = "1" ]; then
    _C640_SEAMS_ALLOWED=1
fi
BAT0_DIR="/sys/class/power_supply/BAT0"
AC_DIR="/sys/class/power_supply"
KBLIGHT_DIR="/sys/class/leds/chromeos::kbd_backlight"
if [ "$_C640_SEAMS_ALLOWED" -eq 1 ]; then
    BAT0_DIR="${C640_BAT0_DIR:-/sys/class/power_supply/BAT0}"
    AC_DIR="${C640_AC_DIR:-/sys/class/power_supply}"
    KBLIGHT_DIR="${C640_KBLIGHT_DIR:-/sys/class/leds/chromeos::kbd_backlight}"
fi
ECTOOL_BIN=""
_ECTOOL_STATE="unknown"
_ECTOOL_WARNED=0
_DAEMON_SLEEP_PID=""
# Outcome of the most recent _apply_charge_state call (read by callers to
# phrase success/failure messages only when a backend actually confirmed).
CHARGE_WANT=""
CHARGE_ECTOOL_STATE=""
CHARGE_SYSFS_RC=1
CHARGE_SYSFS_REASON=""
CHARGE_ECTOOL_RC=1
CHARGE_CONFIRMED_BY=""
BATTERY_EVAL_FAIL_REASON=""
BATTERY_EVAL_DEGRADED_REASON=""
AC_STATE="unknown"

# Bound every ectool invocation with timeout(1) when available (m5): a
# hung ectool (blocked on /dev/cros_ec) must fail the chargecontrol call
# instead of hanging the daemon, the sleep hook, or an interactive
# command. The production bound is generous; tests may shorten it via
# the C640_ECTOOL_TIMEOUT_S seam (honored only when seams are allowed,
# like the other C640_* seams).
ECTOOL_TIMEOUT_S=10
if [ "$_C640_SEAMS_ALLOWED" -eq 1 ] && [[ "${C640_ECTOOL_TIMEOUT_S:-}" =~ ^[0-9]{1,3}$ ]]; then
    _ectool_timeout_candidate=$((10#${C640_ECTOOL_TIMEOUT_S}))
    if [ "$_ectool_timeout_candidate" -ge 1 ] && [ "$_ectool_timeout_candidate" -le 600 ]; then
        ECTOOL_TIMEOUT_S="$_ectool_timeout_candidate"
    fi
    unset _ectool_timeout_candidate
fi
_HAVE_TIMEOUT=0
if command -v timeout > /dev/null 2>&1; then
    _HAVE_TIMEOUT=1
fi

show_help() {
    echo "HP Chromebook 13 G1 ChromeOS Embedded Controller (EC) Control Utility"
    echo ""
    echo "Usage: $0 [COMMAND] [ARGS...]"
    echo ""
    echo "Commands:"
    echo "  status               Show comprehensive EC dashboard (Battery, Fan, Thermal, Backlight)"
    echo "  battery-limit [PCT]  Set and evaluate battery charge limit (default: 90, range: 20-95; one-shot only — to persist, run ./ec/install-ec.sh --enable-battery-limit <pct> or set BATTERY_LIMIT=<pct> in /etc/default/c640-battery-limit and sudo systemctl restart c640-battery-limit)"
    echo "  battery-eval [PCT]   One-shot evaluation of charge limit (used by sleep hooks)"
    echo "  battery-daemon [PCT] Run charge limit protection daemon loop (used by systemd)"
    echo "  battery-full         Restore 100% full charging mode"
    echo "  battery-idle         Pause battery charging (requires AC power connected)"
    echo "  fan-silent           Set fan to zero-RPM silent mode for quiet typing"
    echo "  fan-auto             Restore automatic EC thermal fan control"
    echo "  fan-speed [RPM]      Set target fan speed in RPM (default: 3000)"
    echo "  kblight [PCT]        Set keyboard backlight brightness percentage (default: 50%, 0-100)"
    echo "  help                 Show this help message"
}

check_ectool() {
    # Re-probe existence on EVERY call (cheap at daemon cadence): an
    # ectool that appears mid-run (or disappears) must be picked up
    # without a process restart. Warn/info are emitted once per
    # missing episode (_ECTOOL_WARNED), and the transition back to
    # found is logged once; the absent-seam case keeps its message.
    local found_bin=""
    local seam_missing=0
    if [ "$_C640_SEAMS_ALLOWED" -eq 1 ] && [ -n "${C640_ECTOOL_BIN:-}" ]; then
        if [ -x "$C640_ECTOOL_BIN" ] || command -v "$C640_ECTOOL_BIN" > /dev/null 2>&1; then
            # Keep a seam-provided path as-is; canonicalize a bare
            # command name to the absolute PATH resolution so the
            # sudo branch of run_ec (which re-resolves under sudo's
            # secure_path, not this PATH) executes the same binary.
            case "$C640_ECTOOL_BIN" in
                */*) found_bin="$C640_ECTOOL_BIN" ;;
                *) found_bin="$(command -v "$C640_ECTOOL_BIN")" ;;
            esac
        else
            seam_missing=1
        fi
    elif command -v ectool > /dev/null 2>&1; then
        # Record the absolute PATH resolution, never the bare name:
        # run_ec's sudo branch runs under sudo's secure_path, which
        # may not contain the directory this PATH resolved from.
        found_bin="$(command -v ectool)"
    elif [ -x "/usr/local/bin/ectool" ]; then
        found_bin="/usr/local/bin/ectool"
    elif [ "$LIB_DIR" = "$ROOT_DIR/lib" ] && [ -x "$ROOT_DIR/ec/bin/ectool" ]; then
        found_bin="$ROOT_DIR/ec/bin/ectool"
    fi
    if [ -n "$found_bin" ]; then
        if [ "$_ECTOOL_STATE" = "missing" ] && [ "$_ECTOOL_WARNED" -eq 1 ]; then
            log_info "ectool found; direct EC controls available."
        fi
        _ECTOOL_STATE="found"
        _ECTOOL_WARNED=0
        ECTOOL_BIN="$found_bin"
        return 0
    fi
    if [ "$_ECTOOL_WARNED" -ne 1 ]; then
        if [ "$seam_missing" -eq 1 ]; then
            log_warn "ectool binary not found (C640_ECTOOL_BIN=$C640_ECTOOL_BIN)."
        else
            log_warn "ectool binary not found in PATH."
        fi
        log_info "Basic sysfs readings will be used. To enable direct EC controls, run: ./ec/install-ec.sh"
        _ECTOOL_WARNED=1
    fi
    _ECTOOL_STATE="missing"
    ECTOOL_BIN=""
    return 1
}

# Run ectool without sudo if /dev/cros_ec is writable via uaccess/plugdev.
# Bounded by timeout(1) (TERM at ECTOOL_TIMEOUT_S, KILL after a 2s grace)
# when available (m5); timeout expiry is an ordinary ectool failure for
# callers. Without timeout(1) the call is unbounded, as before.
# Sysfs charge_behaviour writes (set_sysfs_charge_behaviour) are NOT
# timeout-wrapped: they are synchronous kernel/driver writes through
# echo/sudo tee, and killing sudo tee mid-write (or a password prompt)
# could leave partial state; a hung driver write is a kernel problem
# no userspace timeout can safely recover from.
run_ec() {
    if [ "$_HAVE_TIMEOUT" -eq 1 ]; then
        if [ -w "/dev/cros_ec" ]; then
            timeout -k 2s "${ECTOOL_TIMEOUT_S}s" "$ECTOOL_BIN" "$@"
        else
            sudo timeout -k 2s "${ECTOOL_TIMEOUT_S}s" "$ECTOOL_BIN" "$@"
        fi
    elif [ -w "/dev/cros_ec" ]; then
        "$ECTOOL_BIN" "$@"
    else
        sudo "$ECTOOL_BIN" "$@"
    fi
}

# Run `ectool chargecontrol <state>` as a confirmation probe.
# Returns 0 on ectool rc 0, 1 when ectool is missing, 2 on ectool failure
# (including timeout expiry via run_ec's bound).
# No chargecontrol readback is used anywhere in this repo's docs/code, so
# per D5 an rc 0 counts as confirmation by the ectool backend — labelled
# "ectool(rc0, no readback)" in user-facing messages (m2).
run_ec_chargecontrol() {
    local state="$1"
    if ! check_ectool; then
        return 1
    fi
    if run_ec chargecontrol "$state" > /dev/null 2>&1; then
        return 0
    fi
    return 2
}

show_status() {
    log_section "HP Chromebook 13 G1 ChromeOS EC Health Dashboard"
    check_dmi_board || true

    log_info "=== Battery Status ($BAT0_DIR) ==="
    if [ -d "$BAT0_DIR" ]; then
        local status capacity health energy_full energy_design behaviour
        status=$(cat "$BAT0_DIR/status" 2> /dev/null || echo "Unknown")
        capacity=$(cat "$BAT0_DIR/capacity" 2> /dev/null || echo "Unknown")
        energy_full=$(cat "$BAT0_DIR/energy_full" 2> /dev/null || echo "0")
        energy_design=$(cat "$BAT0_DIR/energy_full_design" 2> /dev/null || echo "0")
        behaviour=$(cat "$BAT0_DIR/charge_behaviour" 2> /dev/null || echo "N/A")

        echo "  - Charge Status: $status ($capacity%)"
        echo "  - Charge Behaviour: $behaviour"
        [[ "$energy_design" =~ ^[0-9]+$ ]] || energy_design=0
        [[ "$energy_full" =~ ^[0-9]+$ ]] || energy_full=0
        if [ "$energy_design" -gt 0 ]; then
            health=$((energy_full * 100 / energy_design))
            echo "  - Battery Health: $health% ($((energy_full / 1000)) mWh / $((energy_design / 1000)) mWh design)"
        fi
    fi

    log_info "=== Thermal & Fan Status ==="
    if check_ectool; then
        local fan_rpm
        fan_rpm=$(run_ec pwmgetfanrpm 2> /dev/null || echo "N/A")
        echo "  - Fan Speed: $fan_rpm"
        echo "  - Thermal Sensors:"
        run_ec temps all 2> /dev/null | sed 's/^/    /' || true
    else
        echo "  - Direct EC Fan and thermal monitoring requires ectool."
    fi

    log_info "=== Keyboard Backlight Status ==="
    if [ -f "$KBLIGHT_DIR/brightness" ]; then
        local kbd_curr kbd_max
        kbd_curr=$(cat "$KBLIGHT_DIR/brightness" 2> /dev/null || echo "0")
        kbd_max=$(cat "$KBLIGHT_DIR/max_brightness" 2> /dev/null || echo "100")
        echo "  - Keyboard Backlight: $kbd_curr / $kbd_max"
    fi
}

_sysfs_charge_active() {
    # $1 = raw charge_behaviour value; prints the active token (the
    # bracketed value, or the first token when unbracketed).
    local cur="$1" active
    active=$(printf '%s\n' "$cur" | sed -n 's/.*\[\(.*\)\].*/\1/p')
    if [ -z "$active" ]; then
        active=$(printf '%s\n' "$cur" | awk '{print $1}')
    fi
    printf '%s' "$active"
}

set_sysfs_charge_behaviour() {
    # Request $1 via sysfs charge_behaviour, confirmed only by a
    # successful write followed by a readback == $1. A matching
    # readback alone never confirms: the driver may serve a cached
    # current_behaviour without calling the EC, so an already-active
    # cached value must still go through a fresh write attempt.
    # Returns 0 when the write succeeded AND readback == $1,
    # 1 when unsupported (file absent, unreadable, or empty, or $1 is
    # not in the supported list parsed from the bracketed values),
    # 2 when the write failed OR readback differs from $1 (or is
    # unreadable/empty after the write).
    # Sets CHARGE_SYSFS_REASON at every exit: absent, unreadable,
    # empty, unsupported, write-failed, readback-mismatch, or ok.
    local want="$1"
    local file="$BAT0_DIR/charge_behaviour"
    if [ ! -f "$file" ]; then
        CHARGE_SYSFS_REASON="absent"
        return 1
    fi
    local cur active supported token
    if ! cur=$(cat "$file" 2> /dev/null); then
        CHARGE_SYSFS_REASON="unreadable"
        return 1
    fi
    if [ -z "${cur//[[:space:]]/}" ]; then
        CHARGE_SYSFS_REASON="empty"
        return 1
    fi
    supported=0
    local -a tokens=()
    read -ra tokens <<< "$cur"
    for token in "${tokens[@]}"; do
        token="${token#[}"
        token="${token%]}"
        if [ "$token" = "$want" ]; then
            supported=1
            break
        fi
    done
    if [ "$supported" -ne 1 ]; then
        CHARGE_SYSFS_REASON="unsupported"
        return 1
    fi
    if [ -w "$file" ]; then
        if ! echo "$want" 2> /dev/null > "$file"; then
            CHARGE_SYSFS_REASON="write-failed"
            return 2
        fi
    else
        if ! echo "$want" | sudo tee "$file" > /dev/null 2>&1; then
            CHARGE_SYSFS_REASON="write-failed"
            return 2
        fi
    fi
    if ! cur=$(cat "$file" 2> /dev/null); then
        CHARGE_SYSFS_REASON="readback-mismatch"
        return 2
    fi
    if [ -z "$cur" ]; then
        CHARGE_SYSFS_REASON="readback-mismatch"
        return 2
    fi
    active=$(_sysfs_charge_active "$cur")
    if [ "$active" = "$want" ]; then
        CHARGE_SYSFS_REASON="ok"
        return 0
    fi
    CHARGE_SYSFS_REASON="readback-mismatch"
    return 2
}

_apply_charge_state() {
    # Try the sysfs backend, then ectool (preserving the historical
    # order). Sets CHARGE_SYSFS_RC / CHARGE_ECTOOL_RC /
    # CHARGE_CONFIRMED_BY. Returns 0 iff at least one backend confirmed
    # (sysfs readback == want, or ectool chargecontrol rc 0).
    CHARGE_WANT="$1"
    CHARGE_ECTOOL_STATE="$2"
    CHARGE_SYSFS_RC=0
    CHARGE_SYSFS_REASON=""
    set_sysfs_charge_behaviour "$CHARGE_WANT" || CHARGE_SYSFS_RC=$?
    CHARGE_ECTOOL_RC=0
    run_ec_chargecontrol "$CHARGE_ECTOOL_STATE" || CHARGE_ECTOOL_RC=$?
    CHARGE_CONFIRMED_BY=""
    BATTERY_EVAL_DEGRADED_REASON=""
    # Confirmation labels differentiate what each backend proved (m2):
    # sysfs confirms only via write+readback, ectool via rc 0 with no
    # readback available.
    if [ "$CHARGE_SYSFS_RC" -eq 0 ] && [ "$CHARGE_ECTOOL_RC" -eq 0 ]; then
        CHARGE_CONFIRMED_BY="sysfs(write+readback)+ectool(rc0, no readback)"
    elif [ "$CHARGE_SYSFS_RC" -eq 0 ]; then
        CHARGE_CONFIRMED_BY="sysfs(write+readback)"
        BATTERY_EVAL_DEGRADED_REASON="$(_charge_failure_reason)"
    elif [ "$CHARGE_ECTOOL_RC" -eq 0 ]; then
        CHARGE_CONFIRMED_BY="ectool(rc0, no readback)"
        BATTERY_EVAL_DEGRADED_REASON="$(_charge_failure_reason)"
    fi
    if [ -n "$CHARGE_CONFIRMED_BY" ]; then
        return 0
    fi
    return 1
}

_charge_failure_reason() {
    local sysfs_reason ectool_reason
    case "$CHARGE_SYSFS_RC" in
        0) sysfs_reason="sysfs confirmed (write+readback)" ;;
        1)
            case "$CHARGE_SYSFS_REASON" in
                absent) sysfs_reason="sysfs absent (charge_behaviour absent)" ;;
                unreadable) sysfs_reason="sysfs unreadable (charge_behaviour unreadable)" ;;
                empty) sysfs_reason="sysfs empty (charge_behaviour empty)" ;;
                unsupported) sysfs_reason="sysfs unsupported (charge_behaviour unsupported: '$CHARGE_WANT' not in supported list)" ;;
                *) sysfs_reason="sysfs unsupported (charge_behaviour absent or '$CHARGE_WANT' not in supported list; reason=${CHARGE_SYSFS_REASON:-unknown})" ;;
            esac
            ;;
        *)
            case "$CHARGE_SYSFS_REASON" in
                write-failed) sysfs_reason="sysfs write/readback failed (write-failed)" ;;
                readback-mismatch) sysfs_reason="sysfs write/readback failed (readback-mismatch)" ;;
                *) sysfs_reason="sysfs write/readback failed (${CHARGE_SYSFS_REASON:-unknown})" ;;
            esac
            ;;
    esac
    case "$CHARGE_ECTOOL_RC" in
        0) ectool_reason="ectool confirmed (rc0, no readback)" ;;
        1) ectool_reason="ectool missing" ;;
        *) ectool_reason="ectool chargecontrol $CHARGE_ECTOOL_STATE failed" ;;
    esac
    printf 'sysfs: %s; ectool: %s' "$sysfs_reason" "$ectool_reason"
}

_ac_online_state() {
    # Tri-state AC presence in AC_STATE: online iff any listed charger
    # file reads trimmed "1" (even if earlier files read "0" or are
    # unreadable); off iff no file reads "1" and at least one reads
    # trimmed "0"; otherwise unknown (no charger files, or all
    # unreadable/garbage). Each cat's result is captured first so a
    # read failure is real, never masked by a downstream pipe.
    AC_STATE="unknown"
    local ac_name ac_path raw val
    local seen_off=0
    for ac_name in AC ADP1 ACAD CROS_USBPD_CHARGER0 CROS_USBPD_CHARGER1; do
        ac_path="$AC_DIR/$ac_name/online"
        if [ ! -f "$ac_path" ]; then
            continue
        fi
        if ! raw=$(cat "$ac_path" 2> /dev/null); then
            continue
        fi
        val=$(printf '%s' "$raw" | tr -d ' \r\n\t')
        case "$val" in
            1)
                AC_STATE="online"
                return 0
                ;;
            0)
                seen_off=1
                ;;
            *) ;;
        esac
    done
    if [ "$seen_off" -eq 1 ]; then
        AC_STATE="off"
    fi
    return 0
}

_warn_charge_degraded() {
    # Degraded-success warning for one-shot paths (eval, full, idle):
    # a backend confirmed $1, but the other backend did not confirm.
    # Prefer BATTERY_EVAL_DEGRADED_REASON over a fresh
    # _charge_failure_reason: eval appends capacity/AC-unknown
    # suffixes to it after _apply_charge_state. No stale value is
    # possible: _apply_charge_state clears it on every call and
    # re-sets it (to the failure reason) on single-backend success.
    # For full/idle that reason equals _charge_failure_reason.
    local want="$1"
    if [ "$CHARGE_SYSFS_RC" -ne 0 ] || [ "$CHARGE_ECTOOL_RC" -ne 0 ]; then
        local reason="${BATTERY_EVAL_DEGRADED_REASON:-$(_charge_failure_reason)}"
        log_warn "Battery charge state '$want' confirmed by $CHARGE_CONFIRMED_BY only (degraded): $reason"
    fi
}

_resolve_systemctl() {
    # N5: prefer a fixed absolute systemctl so a PATH-injected binary
    # cannot answer the will-reapply probes for root invocations.
    # C640_SYSTEMCTL_BIN is a test seam (honored only when seams are
    # allowed, like the other C640_* seams); otherwise
    # /usr/bin/systemctl when executable, else PATH lookup.
    if [ "$_C640_SEAMS_ALLOWED" -eq 1 ] && [ -n "${C640_SYSTEMCTL_BIN:-}" ]; then
        printf '%s' "$C640_SYSTEMCTL_BIN"
    elif [ -x "/usr/bin/systemctl" ]; then
        printf '%s' "/usr/bin/systemctl"
    else
        printf '%s' "systemctl"
    fi
}

_daemon_will_reapply() {
    # True when a battery daemon is active OR activating (it is about
    # to enforce its startup-captured limit, undoing a one-shot
    # change). Deactivating does not count: the daemon is going away.
    local systemctl_bin show_out active_state=""
    systemctl_bin="$(_resolve_systemctl)"
    if "$systemctl_bin" is-active --quiet c640-battery-limit.service > /dev/null 2>&1; then
        return 0
    fi
    show_out="$("$systemctl_bin" show -p ActiveState --value c640-battery-limit.service 2> /dev/null || true)"
    if printf '%s\n' "$show_out" | grep -q '^ActiveState='; then
        active_state="$(printf '%s\n' "$show_out" | sed -n 's/^ActiveState=//p' | head -n 1)"
    else
        active_state="$(printf '%s\n' "$show_out" | tr -d '[:space:]')"
    fi
    [ "$active_state" = "activating" ]
}

_warn_daemon_will_reapply() {
    # One-shot full/idle changes are undone by a running daemon, which
    # re-applies its startup-captured limit within one interval.
    if _daemon_will_reapply; then
        log_warn "c640-battery-limit service is active and will re-apply its captured limit within one interval, undoing this one-shot change; stop the service FIRST (sudo systemctl stop c640-battery-limit), then re-run this command for it to persist. Stopping attempts best-effort auto restoration via ExecStop and ExecStopPost and the daemon TERM trap; successful stop does not confirm auto and may undo battery-idle. Stop first, then re-run this command and check its result."
    fi
}

_warn_eval_daemon_will_reapply() {
    # Direct-CLI battery-eval guidance (N4), mirroring battery-limit:
    # the evaluation is one-shot and a running daemon keeps enforcing
    # its startup-captured limit until restarted with a persisted
    # config. Internal callers (sleep hook, installer advisory) pass
    # C640_BATTERY_EVAL_INTERNAL=1 and stay quiet.
    local pct="$1"
    if [ "${C640_BATTERY_EVAL_INTERNAL:-}" = "1" ]; then
        return 0
    fi
    if _daemon_will_reapply; then
        log_warn "c640-battery-limit service is active and still enforces the startup-captured limit; this one-shot evaluation was not persisted. To persist limit $pct%, run ./ec/install-ec.sh --enable-battery-limit $pct or set BATTERY_LIMIT=$pct in /etc/default/c640-battery-limit and run: sudo systemctl restart c640-battery-limit"
    fi
}

eval_battery_limit() {
    # $1 = pct, $2 = optional mode ("daemon" suppresses per-iteration
    # error/degraded logging; the daemon logs failures/degraded
    # transitions itself and reads BATTERY_EVAL_FAIL_REASON /
    # BATTERY_EVAL_DEGRADED_REASON), $3 = optional guidance flag "1"
    # (direct CLI battery-eval: emit will-reapply/one-shot guidance on
    # success when a daemon is active, unless
    # C640_BATTERY_EVAL_INTERNAL=1).
    # Returns 0 iff at least one backend confirmed the requested
    # state, else 1.
    local pct="${1-90}"
    local mode="${2:-}"
    local guidance="${3:-}"
    # Strict percent parsing: the length-bounded regex runs BEFORE any
    # arithmetic test, so huge digit strings cannot overflow `[ -lt ]`;
    # 10# normalization then makes leading zeros decimal (085 == 85).
    if ! [[ "$pct" =~ ^[0-9]{1,3}$ ]]; then
        BATTERY_EVAL_FAIL_REASON="invalid battery limit '$pct' (must be an integer 20-95)"
        BATTERY_EVAL_DEGRADED_REASON=""
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi
    pct=$((10#$pct))
    if [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        BATTERY_EVAL_FAIL_REASON="invalid battery limit '$pct' (must be an integer 20-95)"
        BATTERY_EVAL_DEGRADED_REASON=""
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi

    # Chell uses USB-PD via CROS_USBPD_CHARGER0/1 in addition to legacy AC.
    _ac_online_state
    local online="0"
    if [ "$AC_STATE" = "online" ]; then
        online="1"
    fi

    local cap="" cap_known=0 cap_raw=""
    if [ -f "$BAT0_DIR/capacity" ]; then
        if cap_raw=$(cat "$BAT0_DIR/capacity" 2> /dev/null); then
            cap=$(printf '%s' "$cap_raw" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            if [[ "$cap" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$cap))" -le 100 ]; then
                cap=$((10#$cap))
                cap_known=1
            else
                cap=""
            fi
        fi
    fi

    local want ectool_state
    if [ "$online" = "1" ] && [ "$cap_known" -eq 1 ] && [ "$cap" -ge "$pct" ]; then
        # On AC at/above target: switch to AC bypass (stop charging)
        want="inhibit-charge"
        ectool_state="idle"
    else
        # Below target, unplugged (reset so it is ready when AC is
        # reconnected), or capacity unknown (no BAT0): charge normally.
        want="auto"
        ectool_state="normal"
    fi

    if _apply_charge_state "$want" "$ectool_state"; then
        BATTERY_EVAL_FAIL_REASON=""
        # Unknown capacity / AC presence degrade the evaluation: append
        # them to the degraded reason so the one-shot warning below and
        # the daemon's degraded transition both surface them instead of
        # silently evaluating as auto. (On failure the log line below
        # still reports cap=unknown.)
        if [ "$cap_known" -ne 1 ]; then
            if [ -n "$BATTERY_EVAL_DEGRADED_REASON" ]; then
                BATTERY_EVAL_DEGRADED_REASON="$BATTERY_EVAL_DEGRADED_REASON; capacity unknown"
            else
                BATTERY_EVAL_DEGRADED_REASON="capacity unknown"
            fi
        fi
        if [ "$AC_STATE" = "unknown" ]; then
            if [ -n "$BATTERY_EVAL_DEGRADED_REASON" ]; then
                BATTERY_EVAL_DEGRADED_REASON="$BATTERY_EVAL_DEGRADED_REASON; AC presence unknown"
            else
                BATTERY_EVAL_DEGRADED_REASON="AC presence unknown"
            fi
        fi
        if [ "$mode" != "daemon" ] && { [ "$CHARGE_SYSFS_RC" -ne 0 ] || [ "$CHARGE_ECTOOL_RC" -ne 0 ] || [ -n "$BATTERY_EVAL_DEGRADED_REASON" ]; }; then
            _warn_charge_degraded "$want"
            if [ "$CHARGE_SYSFS_RC" -eq 0 ] && [ "$CHARGE_ECTOOL_RC" -eq 0 ] && [ -n "$BATTERY_EVAL_DEGRADED_REASON" ]; then
                log_warn "Battery charge state '$want' confirmed by $CHARGE_CONFIRMED_BY (degraded): $BATTERY_EVAL_DEGRADED_REASON"
            fi
        fi
        if [ "$guidance" = "1" ]; then
            _warn_eval_daemon_will_reapply "$pct"
        fi
        return 0
    fi
    BATTERY_EVAL_FAIL_REASON="$(_charge_failure_reason)"
    BATTERY_EVAL_DEGRADED_REASON=""
    if [ "$mode" != "daemon" ]; then
        log_error "Failed to apply battery charge state '$want' for limit $pct% (cap=${cap:-unknown}, ac=$AC_STATE): no backend confirmed — $BATTERY_EVAL_FAIL_REASON"
    fi
    return 1
}

daemon_battery_limit() {
    local pct="${1-90}"
    if ! [[ "$pct" =~ ^[0-9]{1,3}$ ]]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi
    pct=$((10#$pct))
    if [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi

    local interval=30
    if [ "$_C640_SEAMS_ALLOWED" -eq 1 ]; then
        interval="${C640_DAEMON_INTERVAL_S:-30}"
    fi
    # Reject empty/non-digit/over-long values by pattern BEFORE any
    # arithmetic test, so huge digit strings cannot overflow `[ -lt ]`.
    case "$interval" in
        '' | *[!0-9]* | ?????*)
            interval=30
            ;;
    esac
    if [ "$interval" -lt 1 ] || [ "$interval" -gt 3600 ]; then
        interval=30
    fi

    _DAEMON_SLEEP_PID=""
    cleanup_daemon() {
        trap '' SIGTERM SIGINT SIGHUP
        log_info "Stopping battery daemon; attempting best-effort restore to auto..."
        local cleanup_sleep_pid="$_DAEMON_SLEEP_PID"
        _DAEMON_SLEEP_PID=""
        if [ -n "$cleanup_sleep_pid" ]; then
            kill "$cleanup_sleep_pid" 2> /dev/null || true
        fi
        # N2 fallback: a sleep just launched when the signal landed may
        # not be in _DAEMON_SLEEP_PID yet; kill any remaining jobs.
        local cleanup_job_pid
        for cleanup_job_pid in $(jobs -p 2> /dev/null); do
            kill "$cleanup_job_pid" 2> /dev/null || true
        done
        # Best effort: ExecStop also runs battery-full, so a failure
        # here must not fail the stop/restart.
        set_battery_full || true
        exit 0
    }
    trap cleanup_daemon SIGTERM SIGINT SIGHUP

    log_info "Starting Chell battery protection daemon (Limit: $pct%, interval: ${interval}s)..."
    # Publish only from this service's fixed systemd runtime directory.
    # The installer verifies both files against this invocation before
    # claiming that the requested limit is effective. Both files are
    # published atomically (mktemp in the runtime directory + rename),
    # limit first and invocation second as the commit marker, and
    # publication is retried at the top of the daemon loop until both
    # files succeed (m3). A mismatched RUNTIME_DIRECTORY refuses
    # publication permanently, without error spam.
    local runtime_published=0
    publish_runtime_snapshot() {
        if [ "${RUNTIME_DIRECTORY:-}" != "/run/c640-battery-limit" ]; then
            runtime_published=1
            return 0
        fi
        local limit_tmp="" invocation_tmp=""
        if ! limit_tmp="$(mktemp /run/c640-battery-limit/.limit.XXXXXX 2> /dev/null)" \
            || ! printf '%s\n' "$pct" > "$limit_tmp" \
            || ! mv -fT "$limit_tmp" /run/c640-battery-limit/limit; then
            [ -n "$limit_tmp" ] && rm -f "$limit_tmp" 2> /dev/null || true
            log_warn "Could not publish captured battery limit to /run/c640-battery-limit/limit; daemon will continue and retry publication."
            return 1
        fi
        local invocation_id="${INVOCATION_ID:-}"
        if ! [[ "$invocation_id" =~ ^[0-9a-f]{32}$ ]] || ! [[ "$invocation_id" =~ [1-9a-f] ]]; then
            log_warn "systemd INVOCATION_ID is missing or invalid; could not publish /run/c640-battery-limit/invocation; daemon will continue and retry publication."
            return 1
        fi
        if ! invocation_tmp="$(mktemp /run/c640-battery-limit/.invocation.XXXXXX 2> /dev/null)" \
            || ! printf '%s\n' "$invocation_id" > "$invocation_tmp" \
            || ! mv -fT "$invocation_tmp" /run/c640-battery-limit/invocation; then
            [ -n "$invocation_tmp" ] && rm -f "$invocation_tmp" 2> /dev/null || true
            log_warn "Could not publish this daemon invocation to /run/c640-battery-limit/invocation; daemon will continue and retry publication."
            return 1
        fi
        runtime_published=1
        return 0
    }
    publish_runtime_snapshot || true
    local failing=0
    local fail_streak=0
    local degraded_reason=""
    local degraded_streak=0
    local sleep_pid=""
    while true; do
        if [ "$runtime_published" -ne 1 ]; then
            publish_runtime_snapshot || true
        fi
        if eval_battery_limit "$pct" daemon; then
            if [ -n "${BATTERY_EVAL_DEGRADED_REASON:-}" ]; then
                # Degraded success (one backend confirmed, the other
                # did not): log on entry, on any reason change, and
                # at most every 10th consecutive degraded iteration.
                # degraded_reason/streak survive failing iterations
                # (below), so flipping degraded -> failing ->
                # degraded with the same reason does not re-log the
                # regular degraded line; only a FULL success clears
                # them. Coming back from FAILING to degraded instead
                # emits exactly one distinct transition line (m4)
                # without resetting the streak or repeating the
                # regular degraded line.
                degraded_streak=$((degraded_streak + 1))
                if [ "$failing" -eq 1 ]; then
                    log_warn "Battery charge control recovered from failing to degraded: $BATTERY_EVAL_DEGRADED_REASON"
                elif [ "$BATTERY_EVAL_DEGRADED_REASON" != "$degraded_reason" ] || [ $((degraded_streak % 10)) -eq 0 ]; then
                    log_warn "Battery charge control degraded: $BATTERY_EVAL_DEGRADED_REASON"
                fi
                degraded_reason="$BATTERY_EVAL_DEGRADED_REASON"
            else
                if [ "$failing" -eq 1 ]; then
                    log_info "Battery charge control recovered; a backend is confirming again."
                elif [ -n "$degraded_reason" ]; then
                    log_info "Battery charge control fully confirmed again (both backends); degraded state cleared."
                fi
                degraded_reason=""
                degraded_streak=0
            fi
            failing=0
            fail_streak=0
        else
            fail_streak=$((fail_streak + 1))
            # Rate-limit: log on transition into failing, then at
            # most every 10th consecutive failure.
            if [ "$failing" -eq 0 ] || [ $((fail_streak % 10)) -eq 0 ]; then
                log_error "Battery charge control failing (failure #$fail_streak): ${BATTERY_EVAL_FAIL_REASON:-no backend confirmed}"
            fi
            failing=1
            # degraded_reason/degraded_streak deliberately untouched:
            # they are preserved across failing iterations.
        fi
        # Interruptible sleep: `wait` returns as soon as a trapped
        # SIGTERM/SIGINT/SIGHUP arrives, so stop/restart restores
        # normal charging promptly instead of after a full interval.
        sleep "$interval" &
        sleep_pid=$!
        _DAEMON_SLEEP_PID="$sleep_pid"
        wait "$sleep_pid" || true
        if [ "$_DAEMON_SLEEP_PID" = "$sleep_pid" ]; then
            _DAEMON_SLEEP_PID=""
        fi
    done
}

set_battery_limit() {
    local pct="${1-90}"
    if ! [[ "$pct" =~ ^[0-9]{1,3}$ ]]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi
    pct=$((10#$pct))
    if [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi

    log_info "Evaluating and applying battery limit ($pct%)..."
    if ! eval_battery_limit "$pct"; then
        log_error "Battery limit $pct% was NOT confirmed by any backend; no charge limit applied."
        return 1
    fi
    if [ "$CHARGE_WANT" = "inhibit-charge" ]; then
        log_success "Battery limit set to $pct%. Requested inhibit-charge confirmed by $CHARGE_CONFIRMED_BY (AC bypass active). One-shot evaluation only; /etc/default/c640-battery-limit was not changed."
    else
        log_success "Battery limit set to $pct% (requested auto confirmed by $CHARGE_CONFIRMED_BY; inhibit-charge engages at >=$pct% on AC). One-shot evaluation only; /etc/default/c640-battery-limit was not changed."
    fi
    # One-shot only: a running daemon captured its limit at startup
    # and keeps enforcing it until restarted with a persisted config.
    if _daemon_will_reapply; then
        log_warn "c640-battery-limit service is active and still enforces the startup-captured limit; this one-shot evaluation was not persisted. To persist limit $pct%, run ./ec/install-ec.sh --enable-battery-limit $pct or set BATTERY_LIMIT=$pct in /etc/default/c640-battery-limit and run: sudo systemctl restart c640-battery-limit"
    fi
    return 0
}

set_battery_full() (
    # Serialize service stop restoration with the resume hook. RuntimeDirectory
    # is supplied by systemd, so ordinary interactive calls remain unchanged.
    if [ "${RUNTIME_DIRECTORY:-}" = "/run/c640-battery-limit" ]; then
        if ! exec 9< "$RUNTIME_DIRECTORY" || ! flock -x -w 15 9; then
            log_error "Cannot acquire battery resume lock; auto restoration is unconfirmed."
            return 1
        fi
    fi
    log_info "Restoring standard 100% full charging mode..."
    if ! _apply_charge_state "auto" "normal"; then
        log_error "Failed to restore full charging: no backend confirmed requested auto — $(_charge_failure_reason)"
        return 1
    fi
    _warn_charge_degraded "auto"
    log_success "Battery charge control restored to 100% standard mode (requested auto confirmed by $CHARGE_CONFIRMED_BY)."
    _warn_daemon_will_reapply
    return 0
)

set_battery_idle() {
    log_info "Pausing battery charging (battery idle)..."
    _ac_online_state
    if [ "$AC_STATE" = "off" ]; then
        log_error "Failed to enter AC bypass: AC not connected (known off); refusing battery-idle."
        return 1
    fi
    if ! _apply_charge_state "inhibit-charge" "idle"; then
        log_error "Failed to enter AC bypass: requested inhibit-charge not confirmed by any backend — $(_charge_failure_reason)"
        return 1
    fi
    _warn_charge_degraded "inhibit-charge"
    if [ "$AC_STATE" = "unknown" ]; then
        log_success "Battery charging paused; requested inhibit-charge confirmed by $CHARGE_CONFIRMED_BY (AC presence unconfirmed: not claiming AC bypass)."
    else
        log_success "Battery charging paused; requested inhibit-charge confirmed by $CHARGE_CONFIRMED_BY (AC bypass active)."
    fi
    _warn_daemon_will_reapply
    return 0
}

set_fan_silent() {
    log_info "Setting fan to zero-RPM silent mode..."
    if ! check_ectool; then
        log_error "Fan silent mode not applied: ectool not found."
        return 1
    fi
    if ! run_ec fanduty 0; then
        log_error "Fan silent mode not applied: ectool fanduty 0 failed."
        return 1
    fi
    log_success "Fan set to 0% duty (Silent Mode). EC thermal safeguards remain active."
    return 0
}

set_fan_auto() {
    log_info "Restoring automatic EC thermal fan control..."
    if ! check_ectool; then
        log_error "Automatic fan control not restored: ectool not found."
        return 1
    fi
    if ! run_ec autofanctrl; then
        log_error "Automatic fan control not restored: ectool autofanctrl failed."
        return 1
    fi
    log_success "Automatic EC fan control restored."
    return 0
}

set_fan_speed() {
    local rpm="${1-3000}"
    if ! [[ "$rpm" =~ ^[1-9][0-9]*$ ]]; then
        log_error "Fan speed must be a positive integer (got: $rpm)."
        return 1
    fi
    log_info "Setting fan target speed to $rpm RPM..."
    if ! check_ectool; then
        log_error "Fan target speed $rpm RPM not applied: ectool not found."
        return 1
    fi
    if ! run_ec pwmsetfanrpm "$rpm"; then
        log_error "Fan target speed $rpm RPM not applied: ectool pwmsetfanrpm failed."
        return 1
    fi
    log_success "Fan target speed set to $rpm RPM."
    return 0
}

set_kblight() {
    local pct="${1-50}"
    if ! [[ "$pct" =~ ^[0-9]{1,3}$ ]]; then
        log_error "Keyboard backlight must be an integer between 0 and 100 (got: $pct)."
        return 1
    fi
    # 10# normalization: leading zeros are decimal (010 == 10, 08 == 8)
    # and can never abort the arithmetic below as an invalid octal.
    pct=$((10#$pct))
    if [ "$pct" -lt 0 ] || [ "$pct" -gt 100 ]; then
        log_error "Keyboard backlight must be an integer between 0 and 100 (got: $pct)."
        return 1
    fi
    local brightness_file="$KBLIGHT_DIR/brightness"
    if [ -f "$brightness_file" ]; then
        local max val current max_raw current_raw
        max=""
        max_raw=""
        if max_raw=$(cat "$KBLIGHT_DIR/max_brightness" 2> /dev/null); then
            max=$(printf '%s' "$max_raw" | tr -d ' \r\n\t')
        fi
        if ! [[ "$max" =~ ^[0-9]+$ ]]; then
            max=100
        else
            max=$((10#$max))
        fi
        val=$((pct * max / 100))
        if [ -w "$brightness_file" ]; then
            if ! echo "$val" > "$brightness_file" 2> /dev/null; then
                log_error "Keyboard backlight $pct% not applied: sysfs write to $brightness_file failed."
                return 1
            fi
        elif ! echo "$val" | sudo tee "$brightness_file" > /dev/null 2>&1; then
            log_error "Keyboard backlight $pct% not applied: sysfs write to $brightness_file failed."
            return 1
        fi
        current=""
        current_raw=""
        if current_raw=$(cat "$brightness_file" 2> /dev/null); then
            current=$(printf '%s' "$current_raw" | tr -d ' \r\n\t')
        fi
        if [ "$current" != "$val" ]; then
            log_error "Keyboard backlight $pct% not confirmed: sysfs readback '$current' != '$val'."
            return 1
        fi
        log_success "Keyboard backlight set to $pct% ($val/$max)."
        return 0
    fi
    if ! check_ectool; then
        log_error "Keyboard backlight $pct% not applied: no sysfs brightness at $brightness_file and ectool not found."
        return 1
    fi
    if ! run_ec pwmsetkblight "$pct"; then
        log_error "Keyboard backlight $pct% not applied: ectool pwmsetkblight failed."
        return 1
    fi
    log_success "Keyboard backlight set to $pct% via ectool."
    return 0
}

case "${1:-status}" in
    status)
        if [ $# -gt 1 ]; then
            log_error "status takes no arguments (got: $2)."
            show_help >&2
            exit 1
        fi
        show_status
        ;;
    battery-limit)
        if [ $# -gt 2 ]; then
            log_error "battery-limit takes at most one argument (got extra: $3)."
            show_help >&2
            exit 1
        fi
        set_battery_limit "${2-90}"
        ;;
    battery-eval)
        if [ $# -gt 2 ]; then
            log_error "battery-eval takes at most one argument (got extra: $3)."
            show_help >&2
            exit 1
        fi
        eval_battery_limit "${2-90}" "" 1
        ;;
    battery-daemon)
        if [ $# -gt 2 ]; then
            log_error "battery-daemon takes at most one argument (got extra: $3)."
            show_help >&2
            exit 1
        fi
        daemon_battery_limit "${2-90}"
        ;;
    battery-full)
        if [ $# -gt 1 ]; then
            log_error "battery-full takes no arguments (got: $2)."
            show_help >&2
            exit 1
        fi
        set_battery_full
        ;;
    battery-idle)
        if [ $# -gt 1 ]; then
            log_error "battery-idle takes no arguments (got: $2)."
            show_help >&2
            exit 1
        fi
        set_battery_idle
        ;;
    fan-silent)
        if [ $# -gt 1 ]; then
            log_error "fan-silent takes no arguments (got: $2)."
            show_help >&2
            exit 1
        fi
        set_fan_silent
        ;;
    fan-auto)
        if [ $# -gt 1 ]; then
            log_error "fan-auto takes no arguments (got: $2)."
            show_help >&2
            exit 1
        fi
        set_fan_auto
        ;;
    fan-speed)
        if [ $# -gt 2 ]; then
            log_error "fan-speed takes at most one argument (got extra: $3)."
            show_help >&2
            exit 1
        fi
        set_fan_speed "${2-3000}"
        ;;
    kblight)
        if [ $# -gt 2 ]; then
            log_error "kblight takes at most one argument (got extra: $3)."
            show_help >&2
            exit 1
        fi
        set_kblight "${2-50}"
        ;;
    help | --help | -h)
        if [ $# -gt 1 ]; then
            log_error "help takes no arguments (got: $2)."
            show_help >&2
            exit 1
        fi
        show_help
        ;;
    *)
        log_error "Unknown command: $1"
        show_help >&2
        exit 1
        ;;
esac
