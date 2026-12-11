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

# Test seams (production defaults are byte-identical when unset):
#   C640_BAT0_DIR, C640_AC_DIR, C640_KBLIGHT_DIR, C640_ECTOOL_BIN,
#   C640_DAEMON_INTERVAL_S
BAT0_DIR="${C640_BAT0_DIR:-/sys/class/power_supply/BAT0}"
AC_DIR="${C640_AC_DIR:-/sys/class/power_supply}"
KBLIGHT_DIR="${C640_KBLIGHT_DIR:-/sys/class/leds/chromeos::kbd_backlight}"
ECTOOL_BIN=""
_ECTOOL_PROBED=0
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

show_help() {
    echo "HP Chromebook 13 G1 ChromeOS Embedded Controller (EC) Control Utility"
    echo ""
    echo "Usage: $0 [COMMAND] [ARGS...]"
    echo ""
    echo "Commands:"
    echo "  status               Show comprehensive EC dashboard (Battery, Fan, Thermal, Backlight)"
    echo "  battery-limit [PCT]  Set and evaluate battery charge limit (default: 90, range: 20-95; one-shot only — restart the running c640-battery-limit service to change its enforced limit)"
    echo "  battery-eval [PCT]   One-shot evaluation of charge limit (used by sleep hooks)"
    echo "  battery-daemon [PCT] Run charge limit protection daemon loop (used by systemd)"
    echo "  battery-full         Restore 100% full charging mode"
    echo "  battery-idle         Bypass battery and run strictly on AC power"
    echo "  fan-silent           Set fan to zero-RPM silent mode for quiet typing"
    echo "  fan-auto             Restore automatic EC thermal fan control"
    echo "  fan-speed [RPM]      Set target fan speed in RPM (e.g. 3000)"
    echo "  kblight [PCT]        Set keyboard backlight brightness percentage (0-100)"
    echo "  help                 Show this help message"
}

check_ectool() {
    # Probe once per process and warn once: the daemon polls every interval
    # and must not spam "ectool not found" on every iteration.
    if [ "$_ECTOOL_PROBED" -eq 1 ]; then
        if [ -n "$ECTOOL_BIN" ]; then
            return 0
        fi
        return 1
    fi
    _ECTOOL_PROBED=1
    ECTOOL_BIN=""
    if [ -n "${C640_ECTOOL_BIN:-}" ]; then
        if [ -x "$C640_ECTOOL_BIN" ] || command -v "$C640_ECTOOL_BIN" > /dev/null 2>&1; then
            ECTOOL_BIN="$C640_ECTOOL_BIN"
            return 0
        fi
        log_warn "ectool binary not found (C640_ECTOOL_BIN=$C640_ECTOOL_BIN)."
        log_info "Basic sysfs readings will be used. To enable direct EC controls, run: ./ec/install-ec.sh"
        return 1
    fi
    if command -v ectool > /dev/null 2>&1; then
        ECTOOL_BIN="ectool"
        return 0
    fi
    if [ -x "/usr/local/bin/ectool" ]; then
        ECTOOL_BIN="/usr/local/bin/ectool"
        return 0
    fi
    if [ "$LIB_DIR" = "$ROOT_DIR/lib" ] && [ -x "$ROOT_DIR/ec/bin/ectool" ]; then
        ECTOOL_BIN="$ROOT_DIR/ec/bin/ectool"
        return 0
    fi
    log_warn "ectool binary not found in PATH."
    log_info "Basic sysfs readings will be used. To enable direct EC controls, run: ./ec/install-ec.sh"
    return 1
}

# Run ectool without sudo if /dev/cros_ec is writable via uaccess/plugdev
run_ec() {
    if [ -w "/dev/cros_ec" ]; then
        "$ECTOOL_BIN" "$@"
    else
        sudo "$ECTOOL_BIN" "$@"
    fi
}

# Run `ectool chargecontrol <state>` as a confirmation probe.
# Returns 0 on ectool rc 0, 1 when ectool is missing, 2 on ectool failure.
# No chargecontrol readback is used anywhere in this repo's docs/code, so
# per D5 an rc 0 counts as confirmation by the ectool backend.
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
    if [ "$CHARGE_SYSFS_RC" -eq 0 ] && [ "$CHARGE_ECTOOL_RC" -eq 0 ]; then
        CHARGE_CONFIRMED_BY="sysfs+ectool"
    elif [ "$CHARGE_SYSFS_RC" -eq 0 ]; then
        CHARGE_CONFIRMED_BY="sysfs"
        BATTERY_EVAL_DEGRADED_REASON="$(_charge_failure_reason)"
    elif [ "$CHARGE_ECTOOL_RC" -eq 0 ]; then
        CHARGE_CONFIRMED_BY="ectool"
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
        0) sysfs_reason="sysfs confirmed" ;;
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
        0) ectool_reason="ectool confirmed" ;;
        1) ectool_reason="ectool missing" ;;
        *) ectool_reason="ectool chargecontrol $CHARGE_ECTOOL_STATE failed" ;;
    esac
    printf 'sysfs: %s; ectool: %s' "$sysfs_reason" "$ectool_reason"
}

eval_battery_limit() {
    # $1 = pct, $2 = optional mode ("daemon" suppresses per-iteration
    # error/degraded logging; the daemon logs failures/degraded
    # transitions itself and reads BATTERY_EVAL_FAIL_REASON /
    # BATTERY_EVAL_DEGRADED_REASON). Returns 0 iff at least one
    # backend confirmed the requested state, else 1.
    local pct="${1:-90}"
    local mode="${2:-}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        BATTERY_EVAL_FAIL_REASON="invalid battery limit '$pct' (must be an integer 20-95)"
        BATTERY_EVAL_DEGRADED_REASON=""
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi

    local online="0"
    # Chell uses USB-PD via CROS_USBPD_CHARGER0/1 in addition to legacy AC
    local ac_name ac_path val
    for ac_name in AC ADP1 ACAD CROS_USBPD_CHARGER0 CROS_USBPD_CHARGER1; do
        ac_path="$AC_DIR/$ac_name"
        if [ -f "$ac_path/online" ]; then
            val=$(cat "$ac_path/online" 2> /dev/null | tr -d ' \r\n' || echo "0")
            if [ "$val" = "1" ]; then
                online="1"
                break
            fi
        fi
    done
    [[ "$online" =~ ^[0-9]+$ ]] || online=0

    local cap="" cap_known=0
    if [ -f "$BAT0_DIR/capacity" ]; then
        cap=$(cat "$BAT0_DIR/capacity" 2> /dev/null | tr -d ' \r\n' || true)
        if [[ "$cap" =~ ^[0-9]+$ ]]; then
            cap_known=1
        else
            cap=""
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

    if [ "$cap_known" -eq 0 ] && [ "$mode" != "daemon" ]; then
        log_warn "Battery capacity unavailable ($BAT0_DIR/capacity missing/unreadable); charge level unknown, evaluating as below limit (requested '$want')."
    fi

    if _apply_charge_state "$want" "$ectool_state"; then
        BATTERY_EVAL_FAIL_REASON=""
        if [ "$mode" != "daemon" ] && { [ "$CHARGE_SYSFS_RC" -ne 0 ] || [ "$CHARGE_ECTOOL_RC" -ne 0 ]; }; then
            log_warn "Battery charge state '$want' confirmed by $CHARGE_CONFIRMED_BY only (degraded): $(_charge_failure_reason)"
        fi
        return 0
    fi
    BATTERY_EVAL_FAIL_REASON="$(_charge_failure_reason)"
    BATTERY_EVAL_DEGRADED_REASON=""
    if [ "$mode" != "daemon" ]; then
        log_error "Failed to apply battery charge state '$want' for limit $pct% (cap=${cap:-unknown}, online=$online): no backend confirmed — $BATTERY_EVAL_FAIL_REASON"
    fi
    return 1
}

daemon_battery_limit() {
    local pct="${1:-90}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi

    local interval="${C640_DAEMON_INTERVAL_S:-30}"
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
        log_info "Stopping battery daemon; restoring normal charging..."
        if [ -n "$_DAEMON_SLEEP_PID" ]; then
            kill "$_DAEMON_SLEEP_PID" 2> /dev/null || true
            _DAEMON_SLEEP_PID=""
        fi
        # Best effort: ExecStop also runs battery-full, so a failure
        # here must not fail the stop/restart.
        set_battery_full || true
        exit 0
    }
    trap cleanup_daemon SIGTERM SIGINT

    log_info "Starting Chell battery protection daemon (Limit: $pct%, interval: ${interval}s)..."
    local failing=0
    local fail_streak=0
    local degraded=0
    while true; do
        if eval_battery_limit "$pct" daemon; then
            if [ -n "${BATTERY_EVAL_DEGRADED_REASON:-}" ]; then
                # Degraded success (one backend confirmed, the other
                # did not): log once on entry into the degraded state.
                if [ "$degraded" -eq 0 ]; then
                    log_warn "Battery charge control degraded: $BATTERY_EVAL_DEGRADED_REASON"
                fi
                degraded=1
            else
                if [ "$degraded" -eq 1 ]; then
                    log_info "Battery charge control fully confirmed again (both backends); degraded state cleared."
                fi
                degraded=0
            fi
            if [ "$failing" -eq 1 ]; then
                log_info "Battery charge control recovered; a backend is confirming again."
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
            degraded=0
        fi
        # Interruptible sleep: `wait` returns as soon as a trapped
        # SIGTERM/SIGINT arrives, so stop/restart restores normal
        # charging promptly instead of after a full interval.
        sleep "$interval" &
        _DAEMON_SLEEP_PID=$!
        wait "$_DAEMON_SLEEP_PID" || true
        _DAEMON_SLEEP_PID=""
    done
}

set_battery_limit() {
    local pct="${1:-90}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        return 1
    fi

    log_info "Evaluating and applying battery limit ($pct%)..."
    if ! eval_battery_limit "$pct"; then
        log_error "Battery limit $pct% was NOT confirmed by any backend; no charge limit applied."
        return 1
    fi
    if [ "$CHARGE_WANT" = "inhibit-charge" ]; then
        log_success "Battery limit set to $pct%. Requested inhibit-charge confirmed by $CHARGE_CONFIRMED_BY (AC bypass active)."
    else
        log_success "Battery limit set to $pct% (requested auto confirmed by $CHARGE_CONFIRMED_BY; inhibit-charge engages at >=$pct% on AC)."
    fi
    # One-shot only: a running daemon captured its limit at startup
    # and keeps enforcing it until restarted.
    if command -v systemctl > /dev/null 2>&1 && systemctl is-active --quiet c640-battery-limit.service; then
        log_warn "c640-battery-limit service is active and still enforces the previous limit captured at startup until it is restarted; restart it with: systemctl restart c640-battery-limit"
    fi
    return 0
}

set_battery_full() {
    log_info "Restoring standard 100% full charging mode..."
    if ! _apply_charge_state "auto" "normal"; then
        log_error "Failed to restore full charging: no backend confirmed requested auto — $(_charge_failure_reason)"
        return 1
    fi
    log_success "Battery charge control restored to 100% standard mode (requested auto confirmed by $CHARGE_CONFIRMED_BY)."
    return 0
}

set_battery_idle() {
    log_info "Switching to pure AC Bypass mode (battery idle)..."
    if ! _apply_charge_state "inhibit-charge" "idle"; then
        log_error "Failed to enter AC bypass: requested inhibit-charge not confirmed by any backend — $(_charge_failure_reason)"
        return 1
    fi
    log_success "Battery charging paused; requested inhibit-charge confirmed by $CHARGE_CONFIRMED_BY (AC bypass active)."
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
    local rpm="${1:-3000}"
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
    local pct="${1:-50}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 0 ] || [ "$pct" -gt 100 ]; then
        log_error "Keyboard backlight must be an integer between 0 and 100 (got: $pct)."
        return 1
    fi
    local brightness_file="$KBLIGHT_DIR/brightness"
    if [ -f "$brightness_file" ]; then
        local max val current
        max=$(cat "$KBLIGHT_DIR/max_brightness" 2> /dev/null | tr -d ' \r\n' || echo "100")
        if ! [[ "$max" =~ ^[0-9]+$ ]]; then
            max=100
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
        current=$(cat "$brightness_file" 2> /dev/null | tr -d ' \r\n' || echo "")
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
        show_status
        ;;
    battery-limit)
        set_battery_limit "${2:-90}"
        ;;
    battery-eval)
        eval_battery_limit "${2:-90}"
        ;;
    battery-daemon)
        daemon_battery_limit "${2:-90}"
        ;;
    battery-full)
        set_battery_full
        ;;
    battery-idle)
        set_battery_idle
        ;;
    fan-silent)
        set_fan_silent
        ;;
    fan-auto)
        set_fan_auto
        ;;
    fan-speed)
        set_fan_speed "${2:-3000}"
        ;;
    kblight)
        set_kblight "${2:-50}"
        ;;
    help | --help | -h)
        show_help
        ;;
    *)
        log_error "Unknown command: $1"
        show_help
        exit 1
        ;;
esac
