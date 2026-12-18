#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/ec-battery-test.sh - Hermetic tests for EC battery charge-control
# honesty (#43/#45/#51 + extras): success requires a backend confirmation
# (sysfs readback or ectool rc 0), changing the limit on a running daemon
# restarts it, and the daemon logs failures rate-limited over an
# interruptible sleep.
#
# Run as a regular user (NOT root/sudo): the fake charge_behaviour file
# is chmod 444 so writes must go through the fake sudo tee stub, which
# is meaningless for root (root writes read-only files directly).
#
#   bash tests/ec-battery-test.sh

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
umask 022

if [ "$(id -u)" -eq 0 ]; then
    echo "FAIL: ec-battery-test.sh must run as a regular user, not root (fake sysfs write-failure semantics rely on 444 permissions)" >&2
    exit 1
fi

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/ec-battery-test.XXXXXX")"
if [ -z "$SANDBOX" ] || [ ! -d "$SANDBOX" ]; then
    echo "FAIL: could not create sandbox directory (TMPDIR=${TMPDIR:-/tmp})" >&2
    exit 1
fi

DAEMON_PID=""
cleanup_sandbox() {
    if [ -n "${DAEMON_PID:-}" ]; then
        kill "$DAEMON_PID" 2> /dev/null || true
        wait_bounded "$DAEMON_PID" 10 || true
    fi
    rm -rf "$SANDBOX"
}
trap cleanup_sandbox EXIT

export LOG_FILE="$SANDBOX/ec-control.log"
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
mkdir -p "$CROS_ENABLEMENT_BACKUP_DIR" "$CROS_ENABLEMENT_MANIFEST_DIR"

STUB_BIN="$SANDBOX/bin"
export STUB_BIN
mkdir -p "$STUB_BIN"
export FAKE_SYSTEMCTL_STATE_DIR="$SANDBOX/systemctl-state"
export FAKE_SYSTEMCTL_LOG="$SANDBOX/systemctl-argv.log"
export FAKE_SYSTEMCTL_ROOT="$SANDBOX/fakeroot"
export FAKE_BACKUP_MODE_LOG="$SANDBOX/backup-parent-modes.log"
: > "$FAKE_BACKUP_MODE_LOG"
export FAKE_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
export FAKE_GPASSWD_FAIL=0
export FAKE_SYSTEMCTL_FAIL=""
export FAKE_SYSTEMCTL_SHOW_FAIL=0
export FAKE_SYSTEMCTL_DAEMON_RELOAD_FAIL_ON=""
export FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE=""
export FAKE_SYSTEMCTL_SHOW_OMIT_UNIT_FILE_STATE=0
export FAKE_SYSTEMCTL_CRASH_AFTER_START=0
export FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=0
export FAKE_SYSTEMCTL_EFFECTIVE_PCT=""
export FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE=normal
export FAKE_SYSTEMCTL_INVOCATION_CHANGE_AFTER=""
export FAKE_SYSTEMCTL_DELAYED_PUBLISH_DELAY_S=""
export FAKE_ADVISORY_CHANGE_INVOCATION=0
export FAKE_ADVISORY_STOP_SERVICE=0
export FAKE_RUNTIME_ROOT="$SANDBOX/runtime"
mkdir -p "$FAKE_RUNTIME_ROOT"
export FAKE_ECTOOL_LOG="$SANDBOX/ectool.log"
export FAKE_ECTOOL_MODE=ok
export FAKE_ECTOOL_MODE_FILE="$SANDBOX/ectool-mode"
export FAKE_EC_CONTROL_BIN="$REPO_ROOT/scripts/c640-ec-control.sh"
export FAKE_EC_CONTROL_LOG="$SANDBOX/ec-control-argv.log"
export FAKE_SUDO_TEE_FAIL=0
export FAKE_SUDO_TEE_FAIL_TMP=0
export FAKE_SUDO_RACE_MUTATE_ENVFILE=0
export FAKE_SUDO_PROBE_FAIL=0
export FAKE_SUDO_READ_FAIL=0
export FAKE_SUDO_READBACK_FAIL=0
export FAKE_SUDO_RESTORE_FAIL=0
export FAKE_SUDO_CHMOD_FAIL_TMP=0
export FAKE_SUDO_TEE_MODE=ok
export FAKE_SUDO_TEE_MODE_FILE="$SANDBOX/sudo-tee-mode"
export FAKE_SUDO_TEE_LOG="$SANDBOX/sudo-tee.log"
export FAKE_SUDO_LOG="$SANDBOX/sudo.log"
export C640_ECTOOL_BIN="$STUB_BIN/ectool"
# Stage5 seam gate: the harness opts into the C640_* test seams
# globally; run_control/start_daemon/run_installer also set it
# explicitly, and only the explicit no-allow variants unset it in
# their own subshells.
export C640_ALLOW_SEAMS=1
export FAKE_ECTOOL_DELAY=0

PASS=0
FAIL=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

assert_rc_eq() {
    # $1=expected $2=actual $3=label
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected rc $1, got $2)"
    fi
}

assert_eq() {
    # $1=expected $2=actual $3=label (string/value equality; use
    # assert_rc_eq for exit-status comparisons)
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected '$1', got '$2')"
    fi
}

assert_rc_nonzero() {
    # $1=actual $2=label
    if [ "$1" != "0" ]; then
        ok
    else
        fail "$2 (expected nonzero rc, got 0)"
    fi
}

assert_contains() {
    # $1=needle $2=haystack $3=label
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_not_contains() {
    # $1=needle $2=haystack $3=label
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpectedly contains: '$1')"
    else
        ok
    fi
}

assert_line_exact() {
    # $1=exact line $2=haystack $3=label
    if printf '%s\n' "$2" | grep -qxF -- "$1"; then
        ok
    else
        fail "$3 (no exact line: '$1')"
    fi
}

# ---------------------------------------------------------------------------
# Fakes: ectool, stateful systemctl, sudo
# ---------------------------------------------------------------------------

cat > "$STUB_BIN/ectool" << 'EOF'
#!/usr/bin/env bash
printf 'ectool %s\n' "$*" >> "${FAKE_ECTOOL_LOG:-/dev/null}"
# Argv validation (Tier2): only subcommands production actually uses
# (scripts/c640-ec-control.sh run_ec calls: chargecontrol *_state,
# pwmgetfanrpm, temps, fanduty, autofanctrl, pwmsetfanrpm,
# pwmsetkblight) are accepted; anything else is rc 1, like real ectool
# rejecting an unknown command.
case "${1:-}" in
    chargecontrol | pwmgetfanrpm | temps | fanduty | autofanctrl | pwmsetfanrpm | pwmsetkblight) ;;
    *)
        echo "fake ectool: unknown command: ${1:-}" >&2
        exit 1
        ;;
esac
if [ "${1:-}" = "chargecontrol" ]; then
    case "${2:-}" in
        normal | idle) ;;
        *)
            echo "fake ectool: unknown chargecontrol state: ${2:-}" >&2
            exit 1
            ;;
    esac
fi
if [ "${FAKE_ECTOOL_DELAY:-0}" != "0" ]; then
    sleep "${FAKE_ECTOOL_DELAY}"
fi
mode="${FAKE_ECTOOL_MODE:-ok}"
if [ -n "${FAKE_ECTOOL_MODE_FILE:-}" ] && [ -f "$FAKE_ECTOOL_MODE_FILE" ]; then
    mode=$(cat "$FAKE_ECTOOL_MODE_FILE" 2> /dev/null || echo "$mode")
fi
if [ "$mode" = "fail" ]; then
    echo "fake ectool failure: $*" >&2
    exit 1
fi
if [ "$mode" = "fail42" ]; then
    echo "fake ectool failure42: $*" >&2
    exit 42
fi
if [ "$mode" = "ok-noisy" ]; then
    echo "ECTOOL-NOISE-MARKER: fake ectool stderr noise" >&2
    exit 0
fi
exit 0
EOF
chmod +x "$STUB_BIN/ectool"

cat > "$STUB_BIN/systemctl" << 'EOF'
#!/usr/bin/env bash
# Stateful fake systemctl: tracks enabled/active files and a manager
# invocation generation bumped whenever the unit (re)starts. Runtime
# publication modes independently model immediate, missing, stale, and
# delayed daemon snapshots of BATTERY_LIMIT from the fake EnvironmentFile.
# All invocations are recorded in an argv log.
# `enable --now` on an already-active unit is a NO-OP (faithful systemd).
# Unit dispatch (M4): only c640-battery-limit[.service] (and unit-less
# daemon-reload) touch battery state; --user and any other unit get
# generic not-found/inactive semantics and never mutate battery files.
# Limitation (M2, smoke-only): this fake NEVER executes the unit's
# ExecStop on stop/disable --now; only the smoke fake in
# .github/workflows/install-smoke.yml parses and runs ExecStop.
state="${FAKE_SYSTEMCTL_STATE_DIR:-/tmp/c640-fake-systemctl-state}"
root="${FAKE_SYSTEMCTL_ROOT:-}"
mkdir -p "$state"
printf 'systemctl %s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG:-$state/argv.log}"
cmd=""
unit=""
now=0
quiet=0
runtime=0
user_manager=0
value_flag=0
show_props=""
prev_p=0
for a in "$@"; do
    if [ "$prev_p" -eq 1 ]; then
        show_props="$show_props $a"
        prev_p=0
        continue
    fi
    case "$a" in
        -p | --property) prev_p=1 ;;
        -p?*) show_props="$show_props ${a#-p}" ;;
        --property=*) show_props="$show_props ${a#--property=}" ;;
        --now) now=1 ;;
        --runtime) runtime=1 ;;
        --quiet) quiet=1 ;;
        --user) user_manager=1 ;;
        --value) value_flag=1 ;;
        -*) ;;
        *)
            if [ -z "$cmd" ]; then
                cmd="$a"
            elif [ -z "$unit" ]; then
                unit="$a"
            fi
            ;;
    esac
done
unit_base="$unit"
case "$unit_base" in
    *.service) unit_base="${unit_base%.service}" ;;
esac
is_battery_unit=0
if [ "$unit_base" = "c640-battery-limit" ]; then
    is_battery_unit=1
fi
snapshot_pct() {
    local f="$root/etc/default/c640-battery-limit" v="" line="" t="" key="" val="" vlen=0
    if [ -n "$root" ] && [ -f "$f" ]; then
        # Accepted-subset extractor (F2): subset-faithful, not a full
        # systemd EnvironmentFile parser. CR-strip, ltrim, skip
        # blank/# and ; comment lines, split on first '=', trim the
        # key and value (spaces/tabs), strip one whole-value quote
        # pair for BATTERY_LIMIT, last assignment wins.
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            t="$line"
            while [[ "$t" == [[:blank:]]* ]]; do
                t="${t:1}"
            done
            case "$t" in
                '' | '#'*) continue ;;
                ';'*) continue ;;
            esac
            case "$t" in
                *'='*) ;;
                *) continue ;;
            esac
            key="${t%%=*}"
            val="${t#*=}"
            while [[ "$key" == [[:blank:]]* ]]; do
                key="${key:1}"
            done
            while [[ "$key" == *[[:blank:]] ]]; do
                key="${key%?}"
            done
            [ "$key" = "BATTERY_LIMIT" ] || continue
            while [[ "$val" == [[:blank:]]* ]]; do
                val="${val:1}"
            done
            while [[ "$val" == *[[:blank:]] ]]; do
                val="${val%?}"
            done
            if [ "${#val}" -ge 2 ]; then
                case "${val:0:1}" in
                    '"' | "'")
                        if [ "${val: -1:1}" = "${val:0:1}" ]; then
                            vlen=$((${#val} - 2))
                            val="${val:1:vlen}"
                        fi
                        ;;
                esac
            fi
            v="$val"
        done < "$f"
    fi
    # Empty/missing EnvFile snapshots the default limit (90).
    # Keep the manager's effective argument independent from the
    # EnvironmentFile extractor so a systemd drop-in override is testable.
    printf '%s\n' "${FAKE_SYSTEMCTL_EFFECTIVE_PCT:-${v:-90}}" > "$state/pct"
}
invocation_id() {
    local g
    g=$(cat "$state/gen" 2> /dev/null || echo 0)
    printf '%032x' "$g"
}
bump_gen() {
    local g
    g=$(cat "$state/gen" 2> /dev/null || echo 0)
    case "$g" in
        '' | *[!0-9]*) g=0 ;;
    esac
    printf '%s\n' "$((g + 1))" > "$state/gen"
    snapshot_pct
    case "${FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE:-normal}" in
        missing)
            rm -f "${FAKE_RUNTIME_ROOT:?}/invocation" "$FAKE_RUNTIME_ROOT/limit"
            ;;
        stale)
            # Preserve the previous generation's runtime publication.
            ;;
        delayed)
            # Time-based delayed publication (decoupled from show
            # count): record when this generation's snapshot becomes
            # visible; the InvocationID show publishes it once due.
            rm -f "${FAKE_RUNTIME_ROOT:?}/invocation" "$FAKE_RUNTIME_ROOT/limit"
            delayed_delay_s="${FAKE_SYSTEMCTL_DELAYED_PUBLISH_DELAY_S:-3}"
            case "$delayed_delay_s" in
                '' | *[!0-9]*) delayed_delay_s=3 ;;
            esac
            printf '%s\n' "$(( $(date +%s) + delayed_delay_s ))" > "$state/delayed-publish-at"
            ;;
        *)
            mkdir -p "${FAKE_RUNTIME_ROOT:?}"
            printf '%s\n' "$(invocation_id)" > "$FAKE_RUNTIME_ROOT/invocation"
            printf '%s\n' "$(cat "$state/pct")" > "$FAKE_RUNTIME_ROOT/limit"
            ;;
    esac
    rm -f "$state/activating" "$state/deactivating"
    touch "$state/active"
    # Crash-after-start injection: the (re)start reports success
    # (gen bumped, snapshot taken) but the unit immediately dies.
    if [ "${FAKE_SYSTEMCTL_CRASH_AFTER_START:-0}" = "1" ]; then
        rm -f "$state/active"
    fi
}
if [ -n "${FAKE_SYSTEMCTL_FAIL:-}" ] && [ "$FAKE_SYSTEMCTL_FAIL" = "$cmd" ]; then
    echo "fake systemctl $cmd failure" >&2
    exit 1
fi
if [ "${FAKE_SYSTEMCTL_SHOW_FAIL:-0}" = "1" ] && [ "$cmd" = "show" ]; then
    echo "fake systemctl show failure" >&2
    exit 42
fi
# Unknown verbs fail like real systemctl (rc 1, stderr message);
# the smoke fake agrees (contract test pins both).
case "$cmd" in
    daemon-reload | reset-failed | show-environment | show | enable | restart | start | stop | disable | is-active | is-enabled | cat | is-system-running | is-failed) ;;
    *)
        echo "Unknown command verb '$cmd'." >&2
        exit 1
        ;;
esac
# Unit-blindness guard (M4, generalized): --user operations and any
# explicit non-battery unit get generic not-found/inactive semantics
# and must never touch battery state files (enabled/active/gen/pct/
# present/runtime publication). A unit file present in the fakeroot
# makes mutating verbs a no-op success (present but untracked here);
# otherwise they are rc 1 not-found, like real systemctl.
if [ "$user_manager" -eq 1 ] || { [ -n "$unit" ] && [ "$is_battery_unit" -ne 1 ]; }; then
    case "$cmd" in
        show)
            if [ -z "$show_props" ]; then
                printf 'LoadState=not-found\nActiveState=inactive\nUnitFileState=\n'
            else
                for prop in $show_props; do
                    case "$prop" in
                        LoadState) generic_val="not-found" ;;
                        ActiveState) generic_val="inactive" ;;
                        UnitFileState) generic_val="" ;;
                        SubState) generic_val="dead" ;;
                        InvocationID) generic_val="" ;;
                        *) continue ;;
                    esac
                    if [ "$value_flag" -eq 1 ]; then
                        printf '%s\n' "$generic_val"
                    else
                        printf '%s=%s\n' "$prop" "$generic_val"
                    fi
                done
            fi
            exit 0
            ;;
        is-active)
            if [ "$quiet" -eq 0 ]; then
                echo inactive
            fi
            exit 4
            ;;
        is-enabled)
            if [ "$quiet" -eq 0 ]; then
                echo not-found
            fi
            exit 4
            ;;
        cat)
            echo "No files found for $unit." >&2
            exit 1
            ;;
        enable | disable | start | stop | restart)
            generic_unit="$unit"
            case "$generic_unit" in
                *.service) ;;
                *) generic_unit="$generic_unit.service" ;;
            esac
            if [ -n "$root" ] && [ -f "$root/etc/systemd/system/$generic_unit" ]; then
                exit 0
            fi
            echo "Failed to $cmd unit $unit: Unit file $generic_unit does not exist." >&2
            exit 1
            ;;
        daemon-reload) exit 0 ;;
        is-system-running | is-failed) exit 1 ;;
    esac
fi
case "$cmd" in
    show-environment) exit 0 ;;
    daemon-reload)
        reload_count=$(cat "$state/daemon-reload-count" 2> /dev/null || echo 0)
        case "$reload_count" in
            '' | *[!0-9]*) reload_count=0 ;;
        esac
        reload_count=$((reload_count + 1))
        printf '%s\n' "$reload_count" > "$state/daemon-reload-count"
        if [ -n "${FAKE_SYSTEMCTL_DAEMON_RELOAD_FAIL_ON:-}" ] && [ "$reload_count" = "$FAKE_SYSTEMCTL_DAEMON_RELOAD_FAIL_ON" ]; then
            exit 1
        fi
        # Append the EnvFile pct visible at reload time, one line
        # per successful system reload (Tier2 reload-ordering
        # evidence): rollback restores the file before its internal
        # reload, so the FIRST appended line proves that segment
        # ordering even though uninstall's later post-rollback
        # reload appends further lines.
        snapshot_pct
        if [ -f "$state/pct" ]; then
            cat "$state/pct" >> "$state/reload-pct-lines"
        fi
        if [ -n "$root" ] && [ -f "$root/etc/systemd/system/c640-battery-limit.service" ]; then
            touch "$state/present"
        else
            rm -f "$state/present"
        fi
        exit 0
        ;;
    show)
        unit_file_state=""
        if [ -e "$state/enabled" ]; then
            unit_file_state=enabled
        elif [ -e "$state/runtime-enabled" ]; then
            unit_file_state=enabled-runtime
        fi
        shown_active_state="inactive"
        shown_sub_state="dead"
        if [ -e "$state/active" ]; then
            shown_active_state="active"
            shown_sub_state="running"
        elif [ -e "$state/activating" ]; then
            shown_active_state="activating"
            shown_sub_state="activating"
        elif [ -e "$state/deactivating" ]; then
            shown_active_state="deactivating"
            shown_sub_state="deactivating"
        fi
        if [ -e "$state/present" ]; then
            shown_load_state="loaded"
            unit_file_state="${unit_file_state:-disabled}"
            if [ -n "${FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE:-}" ]; then
                unit_file_state="$FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE"
            fi
        else
            shown_load_state="not-found"
        fi
        shown_invocation_id=""
        case " $show_props " in
            *" InvocationID "*)
                count=$(cat "$state/invocation-show-count" 2> /dev/null || echo 0)
                case "$count" in
                    '' | *[!0-9]*) count=0 ;;
                esac
                count=$((count + 1))
                printf '%s\n' "$count" > "$state/invocation-show-count"
                # Time-based delayed publication: publish once the
                # bump_gen-recorded deadline has passed.
                if [ "${FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE:-normal}" = "delayed" ] \
                    && [ -f "$state/delayed-publish-at" ]; then
                    publish_at=$(cat "$state/delayed-publish-at" 2> /dev/null || echo 0)
                    case "$publish_at" in
                        '' | *[!0-9]*) publish_at=0 ;;
                    esac
                    if [ "$(date +%s)" -ge "$publish_at" ]; then
                        mkdir -p "${FAKE_RUNTIME_ROOT:?}"
                        printf '%s\n' "$(invocation_id)" > "$FAKE_RUNTIME_ROOT/invocation"
                        printf '%s\n' "$(cat "$state/pct")" > "$FAKE_RUNTIME_ROOT/limit"
                        rm -f "$state/delayed-publish-at"
                    fi
                fi
                if [ -e "$state/active" ]; then
                    if [ "${FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE:-normal}" = "zero" ]; then
                        shown_invocation_id="00000000000000000000000000000000"
                    elif [ -n "${FAKE_SYSTEMCTL_INVOCATION_CHANGE_AFTER:-}" ] \
                        && [ "$count" -ge "${FAKE_SYSTEMCTL_INVOCATION_CHANGE_AFTER}" ]; then
                        shown_invocation_id="$(printf '%032x' 999)"
                    else
                        shown_invocation_id="$(invocation_id)"
                    fi
                fi
                ;;
        esac
        if [ "${FAKE_SYSTEMCTL_SHOW_OMIT_UNIT_FILE_STATE:-0}" = "1" ]; then
            printf 'ActiveState=inactive\nLoadState=not-found\nSubState=dead\n'
            exit 0
        fi
        if [ -z "$show_props" ]; then
            printf 'LoadState=%s\nActiveState=%s\nUnitFileState=%s\n' \
                "$shown_load_state" \
                "$shown_active_state" \
                "$unit_file_state"
        else
            for prop in $show_props; do
                case "$prop" in
                    LoadState) prop_val="$shown_load_state" ;;
                    ActiveState) prop_val="$shown_active_state" ;;
                    UnitFileState) prop_val="$unit_file_state" ;;
                    SubState) prop_val="$shown_sub_state" ;;
                    InvocationID) prop_val="$shown_invocation_id" ;;
                    *) continue ;;
                esac
                if [ "$value_flag" -eq 1 ]; then
                    printf '%s\n' "$prop_val"
                else
                    printf '%s=%s\n' "$prop" "$prop_val"
                fi
            done
        fi
        exit 0
        ;;
    enable)
        [ -e "$state/present" ] || exit 1
        if [ "$runtime" -eq 1 ] || [ "${FAKE_SYSTEMCTL_RUNTIME_ONLY:-0}" = 1 ]; then
            touch "$state/runtime-enabled"
        else
            touch "$state/enabled"
            rm -f "$state/runtime-enabled"
        fi
        if [ "$now" -eq 1 ] && [ ! -e "$state/active" ]; then
            bump_gen
        fi
        exit 0
        ;;
    restart)
        [ -e "$state/present" ] || exit 1
        bump_gen
        exit 0
        ;;
    start)
        [ -e "$state/present" ] || exit 1
        if [ ! -e "$state/active" ]; then
            bump_gen
            if [ "${FAKE_UNINSTALL_LIVE_POLICY:-0}" = "1" ]; then
                printf 'inhibit-charge\n' > "$C640_BAT0_DIR/charge_behaviour.truth"
                printf '[inhibit-charge] auto force-discharge\n' > "$C640_BAT0_DIR/charge_behaviour"
                printf 'policy-start\n' >> "${UNINSTALL_TIMELINE:?}"
            fi
        fi
        exit 0
        ;;
    stop)
        [ -e "$state/present" ] || exit 5
        rm -f "$state/active"
        exit 0
        ;;
    disable)
        [ -e "$state/present" ] || exit 5
        # Partial-failure knob: disable --now stops the unit but then
        # fails before clearing enablement (inactive-but-still-enabled
        # final state). Default off; other cases see faithful behavior.
        if [ "${FAKE_SYSTEMCTL_DISABLE_AFTER_STOP:-0}" = "1" ] && [ "$now" -eq 1 ]; then
            rm -f "$state/active"
            echo "fake systemctl disable failure after stop" >&2
            exit 1
        fi
        # Faithful systemd: disable always clears enabled, but
        # only stops (clears active) with --now.
        rm -f "$state/enabled" "$state/runtime-enabled"
        if [ "$now" -eq 1 ]; then
            if [ "${FAKE_UNINSTALL_LIVE_POLICY:-0}" = "1" ] && [ -e "$state/active" ]; then
                # Reassert policy at disable --now to undo any premature
                # restore, then model the best-effort ExecStop and TERM attempts.
                printf 'inhibit-charge\n' > "$C640_BAT0_DIR/charge_behaviour.truth"
                printf '[inhibit-charge] auto force-discharge\n' > "$C640_BAT0_DIR/charge_behaviour"
                printf 'systemctl-disable-now\npolicy-reassert\n' >> "${UNINSTALL_TIMELINE:?}"
                for attempt in 1 2; do
                    printf 'stop-battery-attempt\n' >> "${UNINSTALL_TIMELINE:?}"
                    if [ "${FAKE_UNINSTALL_STOP_BATTERY_FAIL:-1}" != "1" ]; then
                        printf 'auto\n' > "$C640_BAT0_DIR/charge_behaviour.truth"
                        printf '[auto] inhibit-charge force-discharge\n' > "$C640_BAT0_DIR/charge_behaviour"
                    fi
                done
            fi
            rm -f "$state/active"
        fi
        exit 0
        ;;
    reset-failed)
        rm -f "$state/failed"
        exit 0
        ;;
    is-active)
        if [ -e "$state/failed" ]; then
            echo failed
            exit 3
        fi
        if [ -e "$state/active" ]; then
            if [ "$quiet" -eq 0 ]; then
                echo active
            fi
            exit 0
        fi
        if [ -e "$state/activating" ]; then
            if [ "$quiet" -eq 0 ]; then
                echo activating
            fi
            exit 3
        fi
        if [ -e "$state/deactivating" ]; then
            if [ "$quiet" -eq 0 ]; then
                echo deactivating
            fi
            exit 3
        fi
        if [ "$quiet" -eq 0 ]; then
            echo inactive
        fi
        # Present-but-inactive is rc 3; a battery unit that is not
        # present at all (no present flag) is rc 4, like real
        # systemctl for a not-found unit. All production consumers
        # use --quiet as a boolean, where rc 3 and rc 4 both stand
        # down identically; the installer probe reads show, not rc.
        if [ -e "$state/present" ]; then
            exit 3
        fi
        exit 4
        ;;
    is-enabled)
        if [ -e "$state/enabled" ]; then
            if [ "$quiet" -eq 0 ]; then
                echo enabled
            fi
            exit 0
        fi
        if [ -e "$state/runtime-enabled" ]; then
            if [ "$quiet" -eq 0 ]; then
                echo enabled-runtime
            fi
            exit 0
        fi
        if [ -e "$state/present" ]; then
            if [ "$quiet" -eq 0 ]; then
                echo disabled
            fi
            exit 1
        fi
        if [ "$quiet" -eq 0 ]; then
            echo not-found
        fi
        exit 4
        ;;
    cat)
        u="$unit"
        case "$u" in
            *.service) ;;
            *) u="$u.service" ;;
        esac
        if [ -n "$root" ] && [ -f "$root/etc/systemd/system/$u" ]; then
            cat "$root/etc/systemd/system/$u"
            exit 0
        fi
        # The seeded unit can be available before an /etc override exists.
        if [ "$is_battery_unit" = 1 ] && [ -f "$state/present" ]; then
            printf '[Unit]\nDescription=Seeded battery service\n[Service]\nExecStart=/bin/true\n'
            exit 0
        fi
        echo "No files found for $u." >&2
        exit 1
        ;;
    is-system-running | is-failed)
        exit 1
        ;;
    *)
        echo "Unknown command verb '$cmd'." >&2
        exit 1
        ;;
esac
EOF
chmod +x "$STUB_BIN/systemctl"

cat > "$STUB_BIN/sudo" << 'EOF'
#!/usr/bin/env bash
# Fake sudo: leading `sudo -u user`/`-uuser` options are stripped,
# then dispatch is deny-by-default against an allowlist (exit 99,
# logged to $FAKE_SUDO_LOG, for anything not listed; see the
# default branch below for the final list). systemctl goes to the
# stateful fake; tee to a fake charge_behaviour simulates kernel
# sysfs semantics (writing a value moves the brackets, preserving
# the supported list) and tee to a fake brightness writes the raw
# value; FAKE_SUDO_TEE_MODE (or the FAKE_SUDO_TEE_MODE_FILE
# override) selects ok (display + .truth sidecar both move, exit 0),
# cache-fail (display moves, truth stays, exit 1 -- the
# cros_charge-control cached-current_behaviour trap; brightness
# only special-cases silent-ignore), or silent-ignore (exit 0,
# display + truth unchanged; brightness likewise consumes stdin
# and writes nothing). FAKE_SUDO_TEE_FAIL_TMP=1 instead makes only
# tee writes to an atomic `.c640-tmp.` installer temp file fail
# (stdin drained, exit 1, before any write). install/sed/cp/tee/mv/
# mkdir/grep/cat/test/rm targets under /etc, /usr/local or /usr/lib
# are remapped into $FAKE_SYSTEMCTL_ROOT (hermetic installer runs,
# incl. EnvFile readback via sudo grep; tee/mv remap every such arg,
# other tools only the last arg as before); chmod on such targets execs the
# real chmod on the remapped path (other targets stay no-ops for
# host safety); account/udev tools are no-ops; python3 and ectool
# exec for real (ectool resolves to the PATH stub).
while [ "$#" -gt 0 ]; do
    case "$1" in
        -u)
            if [ "$#" -ge 2 ]; then
                shift 2
            else
                shift
            fi
            ;;
        -u?*)
            shift
            ;;
        *)
            break
            ;;
    esac
done
cmd="${1:-}"
case "$cmd" in
    /usr/local/bin/c640-ec-control)
        # Advisory calls are routed through the same isolated PATH wrapper
        # used by uninstall. Never execute an installed host binary.
        shift
        if [ -x "${STUB_BIN:-}/c640-ec-control" ]; then
            exec "${STUB_BIN}/c640-ec-control" "$@"
        fi
        exit 99
        ;;
    systemctl)
        shift
        if [ -n "${FAKE_SYSTEMCTL_BIN:-}" ]; then
            exec "$FAKE_SYSTEMCTL_BIN" "$@"
        fi
        exec systemctl "$@"
        ;;
    cmp)
        args=()
        for a in "$@"; do
            case "$a" in
                /run/c640-battery-limit/*)
                    args+=("${FAKE_RUNTIME_ROOT:?}/${a##*/}")
                    ;;
                *)
                    args+=("$a")
                    ;;
            esac
        done
        exec "${args[@]}"
        ;;
    chmod)
        args=("$@")
        remapped=0
        idx=0
        while [ "$idx" -lt "${#args[@]}" ]; do
            case "${args[$idx]}" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args[$idx]="${FAKE_SYSTEMCTL_ROOT:-}${args[$idx]}"
                    remapped=1
                    ;;
            esac
            case "${args[$idx]}" in
                "${FAKE_SYSTEMCTL_ROOT:-/nonexistent}/"*)
                    remapped=1
                    ;;
            esac
            idx=$((idx + 1))
        done
        if [ "${FAKE_SUDO_CHMOD_FAIL_TMP:-0}" = "1" ] \
            && [[ "${args[*]}" == *".c640-tmp."* ]]; then
            exit 1
        fi
        if [ "$remapped" = "1" ]; then
            exec "${args[@]}"
        fi
        exit 0
        ;;
    groupadd | usermod | udevadm)
        exit 0
        ;;
    gpasswd)
        if [ "${FAKE_GPASSWD_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        exit 0
        ;;
    tee)
        target=""
        for a in "$@"; do
            target="$a"
        done
        case "$target" in
            *'.c640-tmp.'*)
                if [ "${FAKE_SUDO_TEE_FAIL_TMP:-0}" = "1" ]; then
                    cat > /dev/null 2> /dev/null || true
                    exit 1
                fi
                if [ "${FAKE_SUDO_RACE_MUTATE_ENVFILE:-0}" = "1" ]; then
                    # TOCTOU injection (m4): mutate the target EnvFile
                    # mid-rewrite (after the validated snapshot and the
                    # backup copy, before the rename-replace).
                    printf 'RACE_MUTATED=1\n' >> "${FAKE_SYSTEMCTL_ROOT:-}/etc/default/c640-battery-limit" 2> /dev/null || true
                fi
                ;;
        esac
        if [ "${FAKE_SUDO_TEE_FAIL:-0}" = "1" ]; then
            cat > /dev/null 2> /dev/null || true
            exit 1
        fi
        case "$target" in
            */charge_behaviour)
                IFS= read -r want || true
                if [ -z "${want:-}" ]; then
                    exit 1
                fi
                printf 'tee charge_behaviour %s\n' "$want" >> "${FAKE_SUDO_TEE_LOG:-/dev/null}" 2> /dev/null || true
                # Hermeticity guard: only sandbox targets (under
                # $C640_BAT0_DIR) are simulated. A host-installed
                # c640-ec-control predating the C640_* seams hardcodes
                # /sys/.../charge_behaviour; consume its write as a
                # no-op success without touching the real file.
                case "$target" in
                    "${C640_BAT0_DIR:-/nonexistent-c640-bat0}"/*) ;;
                    *)
                        printf '%s\n' "$want"
                        exit 0
                        ;;
                esac
                tee_mode="${FAKE_SUDO_TEE_MODE:-ok}"
                if [ -n "${FAKE_SUDO_TEE_MODE_FILE:-}" ] && [ -f "$FAKE_SUDO_TEE_MODE_FILE" ]; then
                    tee_mode=$(cat "$FAKE_SUDO_TEE_MODE_FILE" 2> /dev/null || echo "$tee_mode")
                fi
                truth="${target}.truth"
                if [ -f "$target" ]; then
                    chmod u+w "$target" 2> /dev/null || true
                    cur=$(cat "$target" 2> /dev/null || true)
                    new=""
                    sep=""
                    for tok in $cur; do
                        tok="${tok#[}"
                        tok="${tok%]}"
                        if [ "$tok" = "$want" ]; then
                            tok="[$tok]"
                        fi
                        new="${new}${sep}${tok}"
                        sep=" "
                    done
                    if [ -z "$new" ]; then
                        new="[$want]"
                    fi
                else
                    new="[$want]"
                fi
                case "$tee_mode" in
                    cache-fail)
                        # Display (driver cache) moves to the written
                        # value, ground truth does not, write fails.
                        if [ -f "$target" ]; then
                            chmod u+w "$target" 2> /dev/null || true
                        fi
                        printf '%s\n' "$new" > "$target"
                        chmod 444 "$target" 2> /dev/null || true
                        printf '%s\n' "$want"
                        exit 1
                        ;;
                    silent-ignore)
                        chmod 444 "$target" 2> /dev/null || true
                        printf '%s\n' "$want"
                        exit 0
                        ;;
                esac
                # ok (default): display and truth both move.
                if [ -f "$target" ]; then
                    chmod u+w "$target" 2> /dev/null || true
                fi
                printf '%s\n' "$new" > "$target"
                chmod 444 "$target" 2> /dev/null || true
                printf '%s\n' "$want" > "$truth"
                printf '%s\n' "$want"
                exit 0
                ;;
            */brightness)
                IFS= read -r want || true
                if [ -z "${want:-}" ]; then
                    exit 1
                fi
                printf 'tee brightness %s\n' "$want" >> "${FAKE_SUDO_TEE_LOG:-/dev/null}" 2> /dev/null || true
                # Hermeticity guard, as for charge_behaviour: only
                # sandbox targets (under $C640_KBLIGHT_DIR) are
                # simulated; anything else is consumed as a no-op
                # success without touching the real file.
                case "$target" in
                    "${C640_KBLIGHT_DIR:-/nonexistent-c640-kblight}"/*) ;;
                    *)
                        printf '%s\n' "$want"
                        exit 0
                        ;;
                esac
                tee_mode="${FAKE_SUDO_TEE_MODE:-ok}"
                if [ -n "${FAKE_SUDO_TEE_MODE_FILE:-}" ] && [ -f "$FAKE_SUDO_TEE_MODE_FILE" ]; then
                    tee_mode=$(cat "$FAKE_SUDO_TEE_MODE_FILE" 2> /dev/null || echo "$tee_mode")
                fi
                case "$tee_mode" in
                    silent-ignore)
                        printf '%s\n' "$want"
                        exit 0
                        ;;
                esac
                chmod u+w "$target" 2> /dev/null || true
                printf '%s\n' "$want" > "$target" || exit 1
                chmod 444 "$target" 2> /dev/null || true
                printf '%s\n' "$want"
                exit 0
                ;;
        esac
        # Generic tee: remap EVERY fakeroot-prefixed arg (options
        # such as -a pass through untouched), then exec real tee.
        args=()
        for a in "$@"; do
            case "$a" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args+=("${FAKE_SYSTEMCTL_ROOT:-}$a")
                    ;;
                *)
                    args+=("$a")
                    ;;
            esac
        done
        exec "${args[@]}"
        ;;
    mv)
        # Remap EVERY fakeroot-prefixed arg (atomic temp src and dst
        # alike), then exec the real mv on the remapped paths.
        args=()
        for a in "$@"; do
            case "$a" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args+=("${FAKE_SYSTEMCTL_ROOT:-}$a")
                    ;;
                *)
                    args+=("$a")
                    ;;
            esac
        done
        exec "${args[@]}"
        ;;
    cp)
        args=("$@")
        orig_args=("$@")
        src_idx=-1
        for idx in "${!args[@]}"; do
            if [ "$idx" -gt 0 ] && [ "$src_idx" -lt 0 ]; then
                case "${args[$idx]}" in
                    -*) ;;
                    *) src_idx=$idx ;;
                esac
            fi
            case "${args[$idx]}" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args[$idx]="${FAKE_SYSTEMCTL_ROOT:-}${args[$idx]}"
                    ;;
            esac
        done
        # backup_file's existence check runs unremapped on the host path;
        # on machines with a stale host install the remapped fakeroot
        # source may not exist even though the check saw a file. Mirror
        # that existence for the copy source (the copy lands only in
        # sandbox backups and is never executed).
        if [ "$src_idx" -gt 0 ] \
            && [ ! -e "${args[$src_idx]}" ] && [ ! -L "${args[$src_idx]}" ] \
            && { [ -e "${orig_args[$src_idx]}" ] || [ -L "${orig_args[$src_idx]}" ]; }; then
            args[$src_idx]="${orig_args[$src_idx]}"
        fi
        case "${args[${#args[@]}-1]}" in
            "${FAKE_SYSTEMCTL_ROOT:-}"/etc/default/*.c640-backup.*/original)
                backup_parent="$(dirname "${args[${#args[@]}-1]}")"
                stat -c '%a' "$backup_parent" >> "${FAKE_BACKUP_MODE_LOG:?}"
                ;;
        esac
        exec "${args[@]}"
        ;;
    install | sed | grep | cat | test | rm | rmdir)
        args=("$@")
        last_idx=$(( ${#args[@]} - 1 ))
        last="${args[$last_idx]}"
        case "$last" in
            /run/c640-battery-limit/*)
                args[$last_idx]="${FAKE_RUNTIME_ROOT:?}/${last##*/}"
                ;;
            /etc/* | /usr/local/* | /usr/lib/*)
                args[$last_idx]="${FAKE_SYSTEMCTL_ROOT:-}$last"
                ;;
        esac
        exec "${args[@]}"
        ;;
    mkdir)
        shift
        args=()
        for a in "$@"; do
            case "$a" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args+=("${FAKE_SYSTEMCTL_ROOT:-}$a")
                    ;;
                *)
                    args+=("$a")
                    ;;
            esac
        done
        exec mkdir "${args[@]}"
        ;;
    python3 | */python3)
        args=("$@")
        for idx in "${!args[@]}"; do
            case "${args[$idx]}" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args[$idx]="${FAKE_SYSTEMCTL_ROOT:-}${args[$idx]}"
                    ;;
            esac
        done
        case "${args[*]}" in
            *"os.replace(backup, path)"*)
                if [ "${FAKE_SUDO_RESTORE_FAIL:-0}" = "1" ]; then
                    exit 1
                fi
                ;;
            *"ERROR:read failed"*)
                if [ "${FAKE_SUDO_READ_FAIL:-0}" = "1" ]; then
                    echo "fake privileged file read failure" >&2
                    exit 43
                fi
                ;;
            *"ERROR:readback failed"*)
                if [ "${FAKE_SUDO_READBACK_FAIL:-0}" = "1" ]; then
                    echo "fake privileged readback failure" >&2
                    exit 42
                fi
                ;;
        esac
        # Target only the EnvFile presence-probe snapshot (its script
        # prints "ERROR:probe failed"): the shared #54 manifest helpers
        # also contain FileNotFoundError, and matching that would make
        # the injection fire on ordinary manifest writes instead.
        if [ "${FAKE_SUDO_PROBE_FAIL:-0}" = "1" ] && [[ "${args[*]}" == *"ERROR:probe failed"* ]]; then
            echo "fake privileged probe failure" >&2
            exit 41
        fi
        exec "${args[@]}"
        ;;
    mktemp)
        args=("$@")
        for idx in "${!args[@]}"; do
            case "${args[$idx]}" in
                /etc/* | /usr/local/* | /usr/lib/*)
                    args[$idx]="${FAKE_SYSTEMCTL_ROOT:-}${args[$idx]}"
                    ;;
            esac
        done
        exec "${args[@]}"
        ;;
    ectool | */ectool)
        exec "$@"
        ;;
    timeout)
        # Real timeout(1) bounds the wrapped command (resolves via PATH
        # to the host binary; there is no timeout stub in STUB_BIN).
        shift
        exec timeout "$@"
        ;;
    env)
        # Strip leading VAR=value assignments (exporting them for the
        # child), then re-dispatch the wrapped command through the same
        # interceptions as a direct sudo invocation.
        shift
        while [ "$#" -gt 0 ]; do
            case "$1" in
                *=*) export "$1"; shift ;;
                *) break ;;
            esac
        done
        case "${1:-}" in
            /usr/local/bin/c640-ec-control)
                shift
                if [ -x "${STUB_BIN:-}/c640-ec-control" ]; then
                    exec "${STUB_BIN}/c640-ec-control" "$@"
                fi
                exit 99
                ;;
            systemctl)
                shift
                if [ -n "${FAKE_SYSTEMCTL_BIN:-}" ]; then
                    exec "$FAKE_SYSTEMCTL_BIN" "$@"
                fi
                exec systemctl "$@"
                ;;
            *)
                exec "$@"
                ;;
        esac
        ;;
    *)
        # Deny-by-default allowlist (C-11): any sudo command not
        # dispatched above is refused loudly instead of exec'ing
        # for real on the host. Final allowlist: systemctl, tee,
        # sed, grep, cat, test, rm, mv, chmod, install, cp, mkdir,
        # groupadd, usermod, gpasswd, udevadm, python3, ectool
        # (bare or */ectool), cmp and runtime paths. The host control path above is intercepted
        # and routed to the hermetic PATH wrapper only.
        printf 'fake sudo denied: %s\n' "$*" >> "${FAKE_SUDO_LOG:-/dev/null}" 2> /dev/null || true
        echo "fake sudo: denied not-allowlisted command: $*" >&2
        exit 99
        ;;
esac
EOF
chmod +x "$STUB_BIN/sudo"

cat > "$STUB_BIN/c640-ec-control" << 'EOF'
#!/usr/bin/env bash
printf 'c640-ec-control %s\n' "$*" >> "${FAKE_EC_CONTROL_LOG:?}"
"${FAKE_EC_CONTROL_BIN:?}" "$@"
rc=$?
if [ "${1:-}" = "battery-eval" ]; then
    if [ "${FAKE_ADVISORY_EDIT_ENVFILE:-0}" = "1" ]; then
        printf 'BATTERY_LIMIT=79\n' > "${FAKE_SYSTEMCTL_ROOT:?}/etc/default/c640-battery-limit"
    fi
    if [ "${FAKE_ADVISORY_CHANGE_INVOCATION:-0}" = "1" ]; then
        g=$(cat "${FAKE_SYSTEMCTL_STATE_DIR:?}/gen" 2> /dev/null || echo 0)
        printf '%s\n' "$((g + 1))" > "$FAKE_SYSTEMCTL_STATE_DIR/gen"
        printf '%032x\n' 999 > "${FAKE_RUNTIME_ROOT:?}/invocation"
    fi
    if [ "${FAKE_ADVISORY_STOP_SERVICE:-0}" = "1" ]; then
        rm -f "${FAKE_SYSTEMCTL_STATE_DIR:?}/active"
        g=$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo 0)
        printf '%s\n' "$((g + 1))" > "$FAKE_SYSTEMCTL_STATE_DIR/gen"
    fi
fi
exit "$rc"
EOF
chmod +x "$STUB_BIN/c640-ec-control"

cat > "$STUB_BIN/getent" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "passwd" ] && [ "${2:-}" = "c640-sandbox-user" ]; then
    printf 'c640-sandbox-user:x:42424:42424::%s:\n' "${FAKE_TEST_HOME:?}"
    exit 0
fi
exec /usr/bin/getent "$@"
EOF
chmod +x "$STUB_BIN/getent"

# D6: generated stubs must at least parse; fail early and loudly
# here rather than as a cascade of confusing case failures.
for stub_path in "$STUB_BIN/ectool" "$STUB_BIN/systemctl" "$STUB_BIN/sudo" "$STUB_BIN/c640-ec-control" "$STUB_BIN/getent"; do
    if bash -n "$stub_path" 2> "$SANDBOX/stub-syntax.err"; then
        ok
    else
        fail "generated stub syntax check: $stub_path ($(cat "$SANDBOX/stub-syntax.err" 2> /dev/null || true))"
    fi
done

# ---------------------------------------------------------------------------
# Fixture helpers
# ---------------------------------------------------------------------------

BAT_DIR="$SANDBOX/bat0"
AC_DIR_FIX="$SANDBOX/ac"
KBLIGHT_DIR_FIX="$SANDBOX/kblight"

reset_bat() {
    chmod -R u+w "$BAT_DIR" "$AC_DIR_FIX" "$KBLIGHT_DIR_FIX" 2> /dev/null || true
    rm -rf "$BAT_DIR" "$AC_DIR_FIX" "$KBLIGHT_DIR_FIX"
    rm -f "$FAKE_ECTOOL_MODE_FILE"
    rm -f "$FAKE_SUDO_TEE_MODE_FILE"
    rm -f "$FAKE_SUDO_TEE_LOG"
    : > "$FAKE_ECTOOL_LOG"
    mkdir -p "$BAT_DIR" "$AC_DIR_FIX/AC"
    printf '1\n' > "$AC_DIR_FIX/AC/online"
    FAKE_ECTOOL_MODE=ok
    FAKE_ECTOOL_DELAY=0
    FAKE_SUDO_TEE_FAIL=0
    FAKE_SUDO_TEE_FAIL_TMP=0
    FAKE_SUDO_PROBE_FAIL=0
    FAKE_SUDO_READ_FAIL=0
    FAKE_SUDO_READBACK_FAIL=0
    FAKE_SUDO_TEE_MODE=ok
    C640_ECTOOL_BIN="$STUB_BIN/ectool"
    C640_ALLOW_SEAMS=1
    # Phase 4a seams must not leak between cases.
    unset C640_ECTOOL_TIMEOUT_S
    unset C640_BATTERY_EVAL_INTERNAL
    FAKE_SUDO_RACE_MUTATE_ENVFILE=0
}

set_cap() {
    printf '%s\n' "$1" > "$BAT_DIR/capacity"
}

set_behaviour() {
    printf '%s\n' "$1" > "$BAT_DIR/charge_behaviour"
    chmod 444 "$BAT_DIR/charge_behaviour"
    # Seed the ground-truth sidecar with the active token of the
    # seeded display, so fixtures start display == truth.
    local active_tok
    active_tok=$(printf '%s\n' "$1" | sed -n 's/.*\[\(.*\)\].*/\1/p')
    if [ -z "$active_tok" ]; then
        active_tok=$(printf '%s\n' "$1" | awk '{print $1}')
    fi
    printf '%s\n' "$active_tok" > "$BAT_DIR/charge_behaviour.truth"
}

set_ac() {
    printf '%s\n' "$1" > "$AC_DIR_FIX/AC/online"
}

set_ac_unknown() {
    # Remove every charger fixture so AC presence is unknown.
    rm -rf "$AC_DIR_FIX"
    mkdir -p "$AC_DIR_FIX"
}

unset_cap() {
    rm -f "$BAT_DIR/capacity"
}

RUN_OUT=""
RUN_RC=0

run_control() {
    RUN_RC=0
    (
        export PATH="$STUB_BIN:$PATH"
        export C640_BAT0_DIR="$BAT_DIR"
        export C640_AC_DIR="$AC_DIR_FIX"
        export C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        export C640_ALLOW_SEAMS=1
        export C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
        bash "$REPO_ROOT/scripts/c640-ec-control.sh" "$@"
    ) > "$SANDBOX/run.out" 2>&1 || RUN_RC=$?
    RUN_OUT="$(cat "$SANDBOX/run.out" 2> /dev/null || true)"
}

mkdir -p "$SANDBOX/noallow/scripts" "$SANDBOX/noallow/shadow"
printf '#!/bin/sh\nexit 99\n' > "$SANDBOX/noallow/shadow/ectool"
chmod +x "$SANDBOX/noallow/shadow/ectool"
ln -s "$REPO_ROOT/lib" "$SANDBOX/noallow/lib"
sed -e "s|/usr/local/bin/ectool|$STUB_BIN/ectool|g" -e "s|/usr/bin/ectool|$SANDBOX/missing|g" \
    "$REPO_ROOT/scripts/c640-ec-control.sh" > "$SANDBOX/noallow/scripts/control"
run_control_no_allow() {
    # Seam-gate variant: C640_ALLOW_SEAMS is unset in this subshell
    # only (the harness-global export in the parent is untouched).
    RUN_RC=0
    (
        export PATH="$SANDBOX/noallow/shadow:$STUB_BIN:$PATH"
        export C640_BAT0_DIR="$BAT_DIR"
        export C640_AC_DIR="$AC_DIR_FIX"
        export C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        unset C640_ALLOW_SEAMS
        bash "$SANDBOX/noallow/scripts/control" "$@"
    ) > "$SANDBOX/run.out" 2>&1 || RUN_RC=$?
    RUN_OUT="$(cat "$SANDBOX/run.out" 2> /dev/null || true)"
}

start_daemon() {
    # $1=pct $2=interval_s $3=output file
    DAEMON_PID=""
    (
        export PATH="$STUB_BIN:$PATH"
        export C640_BAT0_DIR="$BAT_DIR"
        export C640_AC_DIR="$AC_DIR_FIX"
        export C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        export C640_ALLOW_SEAMS=1
        export C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
        export C640_DAEMON_INTERVAL_S="$2"
        exec bash "$REPO_ROOT/scripts/c640-ec-control.sh" battery-daemon "$1"
    ) > "$3" 2>&1 &
    DAEMON_PID=$!
}

start_daemon_no_allow() {
    # $1=pct $2=interval_s $3=output file. The interval env is set
    # but must be ignored because C640_ALLOW_SEAMS is unset here.
    DAEMON_PID=""
    (
        export PATH="$STUB_BIN:$PATH"
        export C640_BAT0_DIR="$BAT_DIR"
        export C640_AC_DIR="$AC_DIR_FIX"
        export C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        export C640_DAEMON_INTERVAL_S="$2"
        unset C640_ALLOW_SEAMS
        exec bash "$SANDBOX/noallow/scripts/control" battery-daemon "$1"
    ) > "$3" 2>&1 &
    DAEMON_PID=$!
}

wait_for_grep() {
    # $1=pattern (fixed string) $2=file $3=deadline_s [$4=min_count]
    # Polls every 0.1s until the fixed-string match count in $2
    # reaches $4 (default 1) or the deadline passes. The optional
    # min_count lets Stage5 cases wait for a 2nd degraded line or
    # for >=N ectool invocations without fixed sleeps.
    local pattern="$1"
    local file="$2"
    local deadline_s="${3:-10}"
    local min_count="${4:-1}"
    local polls=0
    local max_polls=$((deadline_s * 10))
    local count=0
    while [ "$polls" -le "$max_polls" ]; do
        count="$(grep -c -F -- "$pattern" "$file" 2> /dev/null || true)"
        if [ "${count:-0}" -ge "$min_count" ]; then
            return 0
        fi
        polls=$((polls + 1))
        sleep 0.1
    done
    return 1
}

wait_bounded() {
    # $1=pid $2=secs. Polls every 0.1s for the process to exit,
    # KILLs it once the deadline passes, and returns the wait
    # status (137 after KILL) so callers keep their rc semantics.
    # Bounds stop_daemon and the EXIT-trap cleanup: a daemon that
    # ignored TERM can no longer hang the harness forever.
    local pid="$1"
    local secs="${2:-10}"
    local polls=0
    local max_polls=$((secs * 10))
    local rc=0
    while kill -0 "$pid" 2> /dev/null; do
        if [ "$polls" -ge "$max_polls" ]; then
            kill -KILL "$pid" 2> /dev/null || true
            break
        fi
        polls=$((polls + 1))
        sleep 0.1
    done
    wait "$pid" 2> /dev/null || rc=$?
    return "$rc"
}

stop_daemon() {
    RUN_RC=0
    if [ -n "$DAEMON_PID" ]; then
        kill -TERM "$DAEMON_PID" 2> /dev/null || true
        wait_bounded "$DAEMON_PID" 10 || RUN_RC=$?
        DAEMON_PID=""
    fi
}

reset_systemctl() {
    # Legacy: $1=1 => enabled+active, $1=0 => neither.
    # Explicit: $1=enabled(1/0) $2=active(1/0) seeds any combination
    # (e.g. "0 1" active-but-disabled, "1 0" enabled-but-inactive).
    # $3=unit-present (default 1), independent of enabled/active state.
    # Gen semantics: active-seeded => gen 1 with the snapshot taken
    # from the seeded EnvFile; otherwise gen 0. Manifest/backup
    # state is also cleared here (C-11) so installer cases cannot
    # leak records into each other; no case depends on manifest
    # persistence across a reset (each installer case resets,
    # then seeds/runs once; the corrupt-manifest case seeds its
    # manifest after this reset).
    local seeded_enabled=0 seeded_active=0 seeded_pct="" seeded_present="${3:-1}"
    if [ "$#" -ge 2 ]; then
        seeded_enabled="$1"
        seeded_active="$2"
    elif [ "$1" = "1" ]; then
        seeded_enabled=1
        seeded_active=1
    fi
    rm -rf "$FAKE_SYSTEMCTL_STATE_DIR" "$FAKE_SYSTEMCTL_ROOT" "$CROS_ENABLEMENT_MANIFEST_DIR" "$CROS_ENABLEMENT_BACKUP_DIR"
    mkdir -p "$FAKE_SYSTEMCTL_STATE_DIR" "$FAKE_SYSTEMCTL_ROOT/etc/default" "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system" "$CROS_ENABLEMENT_MANIFEST_DIR" "$CROS_ENABLEMENT_BACKUP_DIR"
    printf 'BATTERY_LIMIT=90\n' > "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
    if [ "$seeded_present" = "1" ]; then
        touch "$FAKE_SYSTEMCTL_STATE_DIR/present"
    fi
    seeded_pct=$(grep '^BATTERY_LIMIT=' "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit" 2> /dev/null | tail -n 1 | cut -d= -f2- || true)
    printf '%s\n' "${seeded_pct:-90}" > "$FAKE_SYSTEMCTL_STATE_DIR/pct"
    : > "$FAKE_SYSTEMCTL_LOG"
    FAKE_GPASSWD_FAIL=0
    FAKE_SYSTEMCTL_FAIL=""
    FAKE_SYSTEMCTL_SHOW_FAIL=0
    FAKE_SYSTEMCTL_DAEMON_RELOAD_FAIL_ON=""
    FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE=""
    FAKE_SYSTEMCTL_SHOW_OMIT_UNIT_FILE_STATE=0
    FAKE_SYSTEMCTL_CRASH_AFTER_START=0
    FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=0
    if [ "$seeded_active" = "1" ]; then
        printf '1\n' > "$FAKE_SYSTEMCTL_STATE_DIR/gen"
        touch "$FAKE_SYSTEMCTL_STATE_DIR/active"
    else
        printf '0\n' > "$FAKE_SYSTEMCTL_STATE_DIR/gen"
    fi
    if [ "$seeded_enabled" = "1" ]; then
        touch "$FAKE_SYSTEMCTL_STATE_DIR/enabled"
    fi
    : > "$FAKE_SYSTEMCTL_STATE_DIR/invocation-show-count"
    : > "$FAKE_SYSTEMCTL_STATE_DIR/reload-pct-lines"
    FAKE_SYSTEMCTL_EFFECTIVE_PCT=""
    FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE=normal
    FAKE_SYSTEMCTL_INVOCATION_CHANGE_AFTER=""
    FAKE_SYSTEMCTL_DELAYED_PUBLISH_DELAY_S=""
    FAKE_ADVISORY_CHANGE_INVOCATION=0
    FAKE_ADVISORY_STOP_SERVICE=0
    rm -f "$FAKE_RUNTIME_ROOT/invocation" "$FAKE_RUNTIME_ROOT/limit"
    if [ "$seeded_active" = "1" ]; then
        printf '%032x\n' 1 > "$FAKE_RUNTIME_ROOT/invocation"
        printf '%s\n' "$seeded_pct" > "$FAKE_RUNTIME_ROOT/limit"
    fi
}

restart_count() {
    local c
    c=$(grep -c '^systemctl restart ' "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)
    printf '%s' "${c:-0}"
}

assert_envfile_exact() {
    # $1=expected content (trailing newlines stripped by $()) $2=label
    assert_eq "$1" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit" 2> /dev/null || true)" "$2"
}

assert_no_envfile_leftovers() {
    # $1=label. No atomic temp or recovery-backup dirs may remain.
    local leftovers=""
    leftovers="$(find "$FAKE_SYSTEMCTL_ROOT/etc/default" -maxdepth 2 \( -name '*.c640-tmp.*' -o -name '*.c640-backup.*' \) -print 2> /dev/null || true)"
    if [ -z "$leftovers" ]; then
        ok
    else
        fail "$1: no EnvFile temp/backup leftovers (found: $leftovers)"
    fi
}

# ---------------------------------------------------------------------------
# 0b. Fake systemctl contract (M1): hermetic fake vs the smoke fake
# extracted from .github/workflows/install-smoke.yml (marker-delimited
# heredoc). Both fakes must agree on rc + output shapes for the
# matrix below; real-systemctl-derived values are also pinned
# explicitly (unknown verb rc 1, inactive rc 3 / missing rc 4,
# disabled rc 1 / not-found rc 4, runtime-only enable, daemon-reload
# counted). The smoke fake is path-substituted into a sandbox
# fakeroot (same technique as the hook/daemon/uninstall copies
# below) so this runs hermetically as a regular user. Transitional
# activating/deactivating states are hermetic-only (pinned in the
# fake-semantics cases) and excluded from the cross-fake matrix.
# ---------------------------------------------------------------------------

SMOKE_CONTRACT_DIR="$SANDBOX/smoke-contract"
SMOKE_CONTRACT_BIN="$SMOKE_CONTRACT_DIR/bin"
SMOKE_CONTRACT_STATE="$SMOKE_CONTRACT_DIR/state"
SMOKE_CONTRACT_RUNTIME="$SMOKE_CONTRACT_DIR/runtime"
SMOKE_CONTRACT_ROOT="$SMOKE_CONTRACT_DIR/root"
SMOKE_CONTRACT_EXTRACT="$SMOKE_CONTRACT_DIR/extracted.sh"
mkdir -p "$SMOKE_CONTRACT_BIN" "$SMOKE_CONTRACT_STATE" "$SMOKE_CONTRACT_ROOT/etc/default" "$SMOKE_CONTRACT_ROOT/etc/systemd/system" "$SMOKE_CONTRACT_ROOT/usr/local/bin"
printf 'BATTERY_LIMIT=90\n' > "$SMOKE_CONTRACT_ROOT/etc/default/c640-battery-limit"
cat > "$SMOKE_CONTRACT_DIR/unit-content" << 'EOF'
[Unit]
Description=contract fixture
[Service]
ExecStart=/bin/true
ExecStop=-/usr/local/bin/c640-ec-control battery-full
# CONTRACT-UNIT-MARKER
EOF
cat > "$SMOKE_CONTRACT_ROOT/usr/local/bin/c640-ec-control" << 'EOF'
#!/usr/bin/env bash
printf 'execstop-utility %s\n' "$*" >> "${SMOKE_CONTRACT_UTIL_LOG:?}"
exit 0
EOF
chmod +x "$SMOKE_CONTRACT_ROOT/usr/local/bin/c640-ec-control"
export SMOKE_CONTRACT_UTIL_LOG="$SMOKE_CONTRACT_DIR/execstop-utility.log"
: > "$SMOKE_CONTRACT_UTIL_LOG"

# Extract between the BEGIN/END markers with python3 stdlib only
# (dedent by the block's minimum indent; no yaml dependency).
if python3 - "$REPO_ROOT/.github/workflows/install-smoke.yml" "$SMOKE_CONTRACT_EXTRACT" << 'PY'; then
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src, encoding="utf-8").read().splitlines()
begin = None
end = None
for i, ln in enumerate(lines):
    if begin is None and "C640_SMOKE_SYSTEMCTL_FAKE_BEGIN" in ln:
        begin = i + 1
    elif begin is not None and "C640_SMOKE_SYSTEMCTL_FAKE_END" in ln:
        end = i
        break
if begin is None or end is None:
    sys.exit("smoke fake markers not found")
block = lines[begin:end]
indents = [len(ln) - len(ln.lstrip(" ")) for ln in block if ln.strip()]
cut = min(indents) if indents else 0
out = [(ln[cut:] if len(ln) >= cut else ln.lstrip(" ")) for ln in block]
open(dst, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
    ok
else
    fail "contract: extract smoke fake from install-smoke.yml markers"
fi
SMOKE_CONTRACT_SNIPPET="$SMOKE_CONTRACT_DIR/snippet.sh"
sed -e "s|/usr/local/bin/systemctl|$SMOKE_CONTRACT_BIN/systemctl|g" \
    -e "s|/tmp/c640-fake-systemctl-state|$SMOKE_CONTRACT_STATE|g" \
    -e "s|/run/c640-battery-limit|$SMOKE_CONTRACT_RUNTIME|g" \
    -e "s|/etc/systemd/system|$SMOKE_CONTRACT_ROOT/etc/systemd/system|g" \
    -e "s|/etc/default/c640-battery-limit|$SMOKE_CONTRACT_ROOT/etc/default/c640-battery-limit|g" \
    "$SMOKE_CONTRACT_EXTRACT" > "$SMOKE_CONTRACT_SNIPPET"
if bash "$SMOKE_CONTRACT_SNIPPET" && bash -n "$SMOKE_CONTRACT_BIN/systemctl"; then
    chmod +x "$SMOKE_CONTRACT_BIN/systemctl"
    ok
else
    fail "contract: materialize path-substituted smoke fake"
fi

contract_results=""
contract_step() {
    # $1=label $2=binary $3+=systemctl args; records rc/stdout/stderr
    # (newlines flattened to '~') into $contract_results.
    local label="$1"
    local bin="$2"
    local rc=0 out="" err=""
    shift 2
    out="$("$bin" "$@" 2> "$SANDBOX/contract-step.err")" || rc=$?
    err="$(cat "$SANDBOX/contract-step.err" 2> /dev/null || true)"
    out="$(printf '%s' "$out" | tr '\n' '~')"
    err="$(printf '%s' "$err" | tr '\n' '~')"
    contract_results="${contract_results}${label}|rc=${rc}|out=${out}|err=${err}
"
}

contract_run_matrix() {
    # $1=binary $2=state-dir (for the daemon-reload count file)
    local bin="$1"
    local cstate="$2"
    local reload_count=0
    contract_results=""
    contract_step "show-environment" "$bin" show-environment
    contract_step "is-active-inactive" "$bin" is-active c640-battery-limit.service
    contract_step "is-enabled-disabled" "$bin" is-enabled c640-battery-limit.service
    contract_step "show-props" "$bin" show c640-battery-limit.service -p LoadState -p ActiveState -p UnitFileState
    contract_step "show-active-value" "$bin" show -p ActiveState --value c640-battery-limit.service
    contract_step "show-invocation-inactive" "$bin" show c640-battery-limit.service -p InvocationID --value
    contract_step "cat-present" "$bin" cat -- c640-battery-limit.service
    contract_step "cat-missing" "$bin" cat no-such-unit.service
    contract_step "is-active-missing" "$bin" is-active no-such-unit.service
    contract_step "is-enabled-missing" "$bin" is-enabled no-such-unit.service
    contract_step "daemon-reload" "$bin" daemon-reload
    reload_count="$(cat "$cstate/daemon-reload-count" 2> /dev/null || echo 0)"
    contract_results="${contract_results}daemon-reload-count|count=${reload_count}
"
    contract_step "enable" "$bin" enable c640-battery-limit.service
    contract_step "is-enabled-enabled" "$bin" is-enabled c640-battery-limit.service
    contract_step "disable" "$bin" disable c640-battery-limit.service
    contract_step "enable-runtime" "$bin" enable --runtime c640-battery-limit.service
    contract_step "is-enabled-runtime" "$bin" is-enabled c640-battery-limit.service
    contract_step "show-unitfile-runtime" "$bin" show c640-battery-limit.service -p UnitFileState --value
    contract_step "enable-persistent" "$bin" enable c640-battery-limit.service
    contract_step "is-enabled-persistent" "$bin" is-enabled c640-battery-limit.service
    contract_step "start" "$bin" start c640-battery-limit.service
    contract_step "is-active-active" "$bin" is-active c640-battery-limit.service
    contract_step "show-invocation-1" "$bin" show c640-battery-limit.service -p InvocationID --value
    contract_step "restart" "$bin" restart c640-battery-limit.service
    contract_step "show-invocation-2" "$bin" show -p InvocationID --value c640-battery-limit.service
    contract_step "disable-plain" "$bin" disable c640-battery-limit.service
    contract_step "is-active-after-plain-disable" "$bin" is-active c640-battery-limit.service
    contract_step "disable-now" "$bin" disable --now c640-battery-limit.service
    contract_step "is-active-after-disable-now" "$bin" is-active c640-battery-limit.service
    contract_step "stop-inactive-present" "$bin" stop c640-battery-limit.service
    contract_step "unknown-verb" "$bin" frobnicate c640-battery-limit.service
}

contract_run_missing_matrix() {
    # $1=binary; the battery unit is not present in either sandbox
    # yet (no unit file, no present/enabled/active state): real
    # systemctl answers is-active/is-enabled rc 4, show not-found,
    # cat rc 1. This phase runs before the present-unit matrix.
    local bin="$1"
    contract_results=""
    contract_step "is-active-battery-missing" "$bin" is-active c640-battery-limit.service
    contract_step "is-enabled-battery-missing" "$bin" is-enabled c640-battery-limit.service
    contract_step "show-battery-missing" "$bin" show c640-battery-limit.service -p LoadState -p ActiveState -p UnitFileState
    local verb
    for verb in enable start restart; do
        contract_step "$verb-battery-missing" "$bin" "$verb" c640-battery-limit.service
    done
    contract_step "cat-battery-missing" "$bin" cat -- c640-battery-limit.service
    # Installer fixtures seed a loaded definition without an /etc copy.
    touch "$2/present"
    contract_step "show-seeded" "$bin" show --property=LoadState --value -- c640-battery-limit.service
    contract_step "cat-seeded" "$bin" cat -- c640-battery-limit.service
}

# Battery-missing phase first, in both sandboxes.
reset_systemctl 0 0 0
contract_run_missing_matrix "$STUB_BIN/systemctl" "$FAKE_SYSTEMCTL_STATE_DIR"
printf '%s' "$contract_results" > "$SANDBOX/contract-hermetic.txt"

reset_systemctl 0 0 1
mkdir -p "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system"
cp "$SMOKE_CONTRACT_DIR/unit-content" "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
contract_run_matrix "$STUB_BIN/systemctl" "$FAKE_SYSTEMCTL_STATE_DIR"
printf '%s' "$contract_results" >> "$SANDBOX/contract-hermetic.txt"
contract_hermetic_results="$(cat "$SANDBOX/contract-hermetic.txt")"
if [ ! -s "$SMOKE_CONTRACT_UTIL_LOG" ]; then
    ok
else
    fail "contract: hermetic fake must not execute ExecStop (M2 limitation; smoke-only)"
fi

saved_fake_root="$FAKE_SYSTEMCTL_ROOT"
export FAKE_SYSTEMCTL_ROOT="$SMOKE_CONTRACT_ROOT"
# Battery-missing phase: fresh smoke state, unit file not seeded yet.
rm -rf "$SMOKE_CONTRACT_STATE" "$SMOKE_CONTRACT_RUNTIME"
mkdir -p "$SMOKE_CONTRACT_STATE"
contract_run_missing_matrix "$SMOKE_CONTRACT_BIN/systemctl" "$SMOKE_CONTRACT_STATE"
printf '%s' "$contract_results" > "$SANDBOX/contract-smoke.txt"
# Present phase: seed the unit file and restart from fresh state so
# generation/daemon-reload counts match the hermetic main matrix.
cp "$SMOKE_CONTRACT_DIR/unit-content" "$SMOKE_CONTRACT_ROOT/etc/systemd/system/c640-battery-limit.service"
rm -rf "$SMOKE_CONTRACT_STATE" "$SMOKE_CONTRACT_RUNTIME"
mkdir -p "$SMOKE_CONTRACT_STATE"
contract_run_matrix "$SMOKE_CONTRACT_BIN/systemctl" "$SMOKE_CONTRACT_STATE"
export FAKE_SYSTEMCTL_ROOT="$saved_fake_root"
printf '%s' "$contract_results" >> "$SANDBOX/contract-smoke.txt"
if cmp -s "$SANDBOX/contract-hermetic.txt" "$SANDBOX/contract-smoke.txt"; then
    ok
else
    fail "contract: hermetic vs smoke fake matrix mismatch: $(diff -u "$SANDBOX/contract-hermetic.txt" "$SANDBOX/contract-smoke.txt" 2> /dev/null | sed -n '1,40p')"
fi
assert_contains "cat-battery-missing|rc=1|out=|err=No files found" "$contract_hermetic_results" "contract pin: absent definition is unreadable"
assert_contains "show-seeded|rc=0|out=loaded|err=" "$contract_hermetic_results" "contract pin: seeded unit is loaded"
assert_contains "cat-seeded|rc=0|out=[Unit]~Description=Seeded battery service" "$contract_hermetic_results" "contract pin: seeded definition is readable"
assert_contains "cat-present|rc=0|out=[Unit]~Description=contract fixture" "$contract_hermetic_results" "contract pin: installed definition takes precedence"
assert_contains "show-environment|rc=0|out=|err=" "$contract_hermetic_results" "contract pin: manager query succeeds"
assert_contains "is-active-inactive|rc=3|out=inactive" "$contract_hermetic_results" "contract pin: is-active inactive rc3 (real)"
assert_contains "is-enabled-disabled|rc=1|out=disabled" "$contract_hermetic_results" "contract pin: is-enabled disabled rc1 (real)"
assert_contains "is-active-missing|rc=4|out=inactive" "$contract_hermetic_results" "contract pin: is-active missing rc4 (real)"
assert_contains "is-enabled-missing|rc=4|out=not-found" "$contract_hermetic_results" "contract pin: is-enabled missing rc4 (real)"
assert_contains "is-active-battery-missing|rc=4|out=inactive" "$contract_hermetic_results" "contract pin: is-active battery-missing rc4 (real; present-inactive is rc3)"
assert_contains "is-enabled-battery-missing|rc=4|out=not-found" "$contract_hermetic_results" "contract pin: is-enabled battery-missing rc4 (real)"
for verb in enable start restart; do
    assert_contains "$verb-battery-missing|rc=1|" "$contract_hermetic_results" "contract missing $verb"
done
assert_contains "show-battery-missing|rc=0|out=LoadState=not-found~ActiveState=inactive~UnitFileState=" "$contract_hermetic_results" "contract pin: show battery-missing not-found/inactive/empty"
assert_contains "daemon-reload-count|count=1" "$contract_hermetic_results" "contract pin: daemon-reload recorded (count)"
assert_contains "is-enabled-runtime|rc=0|out=enabled-runtime" "$contract_hermetic_results" "contract pin: enable --runtime is runtime-only"
assert_contains "show-unitfile-runtime|rc=0|out=enabled-runtime" "$contract_hermetic_results" "contract pin: UnitFileState enabled-runtime after --runtime"
assert_contains "show-invocation-1|rc=0|out=00000000000000000000000000000001" "$contract_hermetic_results" "contract pin: InvocationID generation 1 after start"
assert_contains "show-invocation-2|rc=0|out=00000000000000000000000000000002" "$contract_hermetic_results" "contract pin: InvocationID -p in any position, generation 2 after restart"
assert_contains "unknown-verb|rc=1|out=|err=Unknown command verb 'frobnicate'." "$contract_hermetic_results" "contract pin: unknown verb rc1 with real message"
assert_contains "execstop-utility battery-full" "$(cat "$SMOKE_CONTRACT_UTIL_LOG" 2> /dev/null || true)" "contract pin: smoke ExecStop executed during disable --now (M2)"
reset_systemctl 0

# Exact-Chell DMI fixture for installer runs (#42 gate).
DMI_DIR="$SANDBOX/dmi-chell"
mkdir -p "$DMI_DIR"
printf 'Chell\n' > "$DMI_DIR/board_name"
printf 'HP Chromebook 13 G1\n' > "$DMI_DIR/product_name"
printf 'Hewlett-Packard\n' > "$DMI_DIR/sys_vendor"
printf 'Chell\n' > "$DMI_DIR/product_family"
export CROS_DMI_DIR="$DMI_DIR"

run_installer_battery() {
    # $1=pct. Every C640_* seam (plus the manifest dir) is set
    # explicitly inline here (C-11), so the installer and its
    # advisory battery-eval (via the fake-sudo intercept) run
    # against the sandbox fixtures without relying on any leaked
    # exports from reset_installer_bat_ok. The CROS_DMI_DIR fixture
    # above is a SIMULATED source, which the #42 mutation gate refuses
    # for real runs, so pin the explicit opt-in (DRY_RUN=0 +
    # CROS_ENABLEMENT_ALLOW_UNVERIFIED=1, as in syscheck-gating-test.sh
    # CLI cases) to reach the installer mechanics under test.
    RUN_RC=0
    RUN_OUT="$(DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl" CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" PATH="$STUB_BIN:$PATH" USER="${USER:-$(id -un)}" bash "$REPO_ROOT/ec/install-ec.sh" --enable-battery-limit "$1" 2>&1)" || RUN_RC=$?
}

run_installer_battery_dryrun() {
    # $1=pct. DRY_RUN=1 variant of run_installer_battery (F2 I9): the
    # installer must still validate the EnvFile (read-only via fake
    # sudo) and refuse exotic constructs, while never mutating it.
    RUN_RC=0
    RUN_OUT="$(DRY_RUN=1 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl" CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" PATH="$STUB_BIN:$PATH" USER="${USER:-$(id -un)}" bash "$REPO_ROOT/ec/install-ec.sh" --enable-battery-limit "$1" 2>&1)" || RUN_RC=$?
}

# ---------------------------------------------------------------------------
# 1. Static checks: unit hardening and sleep-hook parse-don't-source
# ---------------------------------------------------------------------------

UNIT_FILE="$REPO_ROOT/ec/systemd/c640-battery-limit.service"
UNIT_CONTENT="$(cat "$UNIT_FILE")"
# ExecStop is best-effort (`-` prefix: a battery-full failure must not
# fail stop/restart); the quoted ExecStart expansion under /bin/bash
# (not Type=exec) keeps a spaced BATTERY_LIMIT a single argv for the
# daemon to reject; StartLimit bounds crash-churn from an invalid
# hand-edited limit. Pinned directives match whole lines exactly, so
# e.g. StartLimitBurst=55 cannot pass for StartLimitBurst=5.
assert_contains "ExecStop=-/usr/local/bin/c640-ec-control battery-full" "$UNIT_CONTENT" "unit ExecStop is best-effort (- prefix)"
assert_line_exact "ExecStopPost=-/usr/local/bin/c640-ec-control battery-full" "$UNIT_CONTENT" "unit ExecStopPost is best-effort (- prefix) final restore (m1)"
assert_not_contains "ExecStop=/usr/local/bin/c640-ec-control battery-full" "$UNIT_CONTENT" "unit ExecStop has no bare (non-dash) form"
assert_not_contains "ExecStopPost=/usr/local/bin/c640-ec-control battery-full" "$UNIT_CONTENT" "unit ExecStopPost has no bare (non-dash) form"
assert_contains "final ExecStopPost after the main process exits" "$UNIT_CONTENT" "unit comment: ExecStopPost runs after main exit (m1)"
assert_contains "stop/restart success is not proof that auto" "$UNIT_CONTENT" "unit comment: stop success does not confirm auto (m1)"
assert_contains "failures are journalled" "$UNIT_CONTENT" "unit comment: stop-restore failures journalled (m1)"
assert_line_exact "Type=exec" "$UNIT_CONTENT" "unit Type=exec"
assert_line_exact "StartLimitIntervalSec=60" "$UNIT_CONTENT" "unit StartLimitIntervalSec=60 bounds crash-churn"
assert_line_exact "StartLimitBurst=5" "$UNIT_CONTENT" "unit StartLimitBurst=5 bounds crash-churn"
assert_line_exact "TimeoutStopSec=30s" "$UNIT_CONTENT" "unit TimeoutStopSec=30s backstop"
assert_line_exact "RuntimeDirectory=c640-battery-limit" "$UNIT_CONTENT" "unit provisions the battery-limit runtime directory"
assert_line_exact "RuntimeDirectoryMode=0700" "$UNIT_CONTENT" "runtime lock directory is root-only"
unit_section="$(sed -n '/^\[Unit\]/,/^\[Service\]/p' "$UNIT_FILE")"
service_section="$(sed -n '/^\[Service\]/,/^\[Install\]/p' "$UNIT_FILE")"
assert_line_exact "StartLimitIntervalSec=60" "$unit_section" "unit StartLimitIntervalSec=60 in [Unit] section"
assert_line_exact "StartLimitBurst=5" "$unit_section" "unit StartLimitBurst=5 in [Unit] section"
assert_line_exact "TimeoutStopSec=30s" "$service_section" "unit TimeoutStopSec=30s in [Service] section"
assert_contains 'battery-daemon "${BATTERY_LIMIT:-90}"' "$UNIT_CONTENT" "unit ExecStart quotes the limit expansion"
assert_contains "EnvironmentFile=-/etc/default/c640-battery-limit" "$UNIT_CONTENT" "unit keeps optional EnvironmentFile"
assert_contains "Restart=always" "$UNIT_CONTENT" "unit keeps Restart=always"
assert_line_exact "RestartSec=5" "$UNIT_CONTENT" "unit keeps RestartSec=5"
assert_contains "WantedBy=multi-user.target" "$UNIT_CONTENT" "unit keeps WantedBy=multi-user.target"
assert_not_contains "After=multi-user.target" "$UNIT_CONTENT" "unit has no reciprocal After=multi-user.target (#51)"
assert_contains "systemctl enable --now c640-battery-limit.service" "$UNIT_CONTENT" "unit comment names the unit for enable --now (D3)"
assert_contains "sudo systemctl restart c640-battery-limit" "$UNIT_CONTENT" "unit override comment requires restart for a running daemon (D3)"

HOOK_FILE="$REPO_ROOT/ec/systemd/c640-ec-sleep.sh"
HOOK_CONTENT="$(cat "$HOOK_FILE")"
assert_not_contains ". /etc/default" "$HOOK_CONTENT" "sleep hook does not source the default file"
assert_not_contains "source /etc" "$HOOK_CONTENT" "sleep hook has no source builtin for the default file"
assert_not_contains "set -a" "$HOOK_CONTENT" "sleep hook has no export-all sourcing block"
assert_contains "/usr/bin/systemctl is-active --quiet c640-battery-limit.service" "$HOOK_CONTENT" "sleep hook gates post on the battery-limit service being active"
assert_eq 2 "$(printf '%s\n' "$HOOK_CONTENT" | grep -c '/usr/bin/systemctl is-active --quiet c640-battery-limit.service' || true)" "sleep hook queries is-active twice (initial gate + pre-eval recheck, N1)"
assert_contains "command -v timeout" "$HOOK_CONTENT" "sleep hook guards timeout(1) availability (m5)"
assert_contains "timeout -k 2s 10s" "$HOOK_CONTENT" "sleep hook bounds battery-eval with timeout kill-after grace (m5)"
assert_contains "C640_BATTERY_EVAL_INTERNAL=1" "$HOOK_CONTENT" "sleep hook marks its eval internal (quiet guidance, N4)"
CONTROL_CONTENT_FOR_PINS="$(cat "$REPO_ROOT/scripts/c640-ec-control.sh")"
assert_contains "timeout -k 2s" "$CONTROL_CONTENT_FOR_PINS" "control bounds ectool invocations with timeout (m5)"
assert_contains "C640_ECTOOL_TIMEOUT_S" "$CONTROL_CONTENT_FOR_PINS" "control ectool timeout is seam-adjustable for tests (m5)"
assert_contains "jobs -p" "$CONTROL_CONTENT_FOR_PINS" "daemon cleanup kills remaining jobs as fallback (N2)"
assert_contains "_daemon_will_reapply" "$CONTROL_CONTENT_FOR_PINS" "control has shared will-reapply helper (N5)"
assert_not_contains "is-enabled" "$HOOK_CONTENT" "sleep hook never queries enabled state (active-only gate)"
hook_eval_line="$(printf '%s\n' "$HOOK_CONTENT" | grep '/usr/local/bin/c640-ec-control battery-eval' || true)"
assert_not_contains "> /dev/null" "$hook_eval_line" "sleep hook does not discard battery-eval output"
hook_fail_line="$(printf '%s\n' "$HOOK_CONTENT" | grep 'battery-eval failed' || true)"
assert_contains ">&2" "$hook_fail_line" "sleep hook surfaces battery-eval failure to stderr on the failure line"
if [ "$(printf '%s\n' "$HOOK_CONTENT" | tail -n 1)" = "exit 0" ]; then
    ok
else
    fail "sleep hook must end with exit 0 (always-exit-0 contract)"
fi

# ---------------------------------------------------------------------------
# 1b. Sleep hook execution: parse-don't-source fixtures
# ---------------------------------------------------------------------------
#
# A path-substituted copy of the hook runs under `sh` against a
# fake default file, captured-limit snapshot, recording fake control
# binary and fake systemctl (active by default). All absolute paths are
# substituted. The file content must be inert: command
# substitutions, syntax errors and `exit` lines in it are never
# executed, an invalid value warns on stderr and skips evaluation,
# and the hook always exits 0. While the service is not active the
# hook stands down without parsing the file or calling the control
# binary.

HOOK_FIX_DIR="$SANDBOX/hook-fix"
mkdir -p "$HOOK_FIX_DIR"
HOOK_FAKE_DEFAULT="$HOOK_FIX_DIR/fake-default"
HOOK_FAKE_RUNTIME="$HOOK_FIX_DIR/runtime"
HOOK_FAKE_LIMIT="$HOOK_FAKE_RUNTIME/limit"
mkdir -p "$HOOK_FAKE_RUNTIME"
HOOK_FAKE_LOG="$HOOK_FIX_DIR/fake-control.log"
HOOK_FAKE_RC_FILE="$HOOK_FIX_DIR/fake-control-rc"
HOOK_FAKE_SYSTEMCTL_LOG="$HOOK_FIX_DIR/fake-systemctl.log"
HOOK_FAKE_SYSTEMCTL_RC_FILE="$HOOK_FIX_DIR/fake-systemctl-rc"
HOOK_FAKE_SYSTEMCTL_RC2_FILE="$HOOK_FIX_DIR/fake-systemctl-rc2"
HOOK_COPY="$HOOK_FIX_DIR/c640-ec-sleep.sh"
HOOK_MARKER="$HOOK_FIX_DIR/marker"
printf '0\n' > "$HOOK_FAKE_RC_FILE"
printf '0\n' > "$HOOK_FAKE_SYSTEMCTL_RC_FILE"
printf '0\n' > "$HOOK_FAKE_SYSTEMCTL_RC2_FILE"
: > "$HOOK_FAKE_SYSTEMCTL_LOG"

cat > "$HOOK_FIX_DIR/c640-ec-control" << 'EOF'
#!/bin/sh
printf 'argc=%s %s\n' "$#" "$*" >> "${HOOK_FAKE_LOG:?}"
printf 'internal=%s\n' "${C640_BATTERY_EVAL_INTERNAL:-}" >> "${HOOK_FAKE_LOG:?}"
rc=0
if [ -r "${HOOK_FAKE_RC_FILE:?}" ]; then
    rc=$(cat "${HOOK_FAKE_RC_FILE}")
fi
exit "${rc}"
EOF
chmod +x "$HOOK_FIX_DIR/c640-ec-control"

cat > "$HOOK_FIX_DIR/systemctl" << 'EOF'
#!/bin/sh
printf 'systemctl %s\n' "$*" >> "${HOOK_FAKE_SYSTEMCTL_LOG:?}"
rc=0
if [ -r "${HOOK_FAKE_SYSTEMCTL_RC_FILE:?}" ]; then
    rc=$(cat "${HOOK_FAKE_SYSTEMCTL_RC_FILE}")
fi
# Second-and-later invocations may use a different rc (HOOK_FAKE_SYSTEMCTL_RC2_FILE),
# modeling a service that stops between the hook's initial gate and its
# pre-eval recheck (N1).
calls=$(wc -l < "${HOOK_FAKE_SYSTEMCTL_LOG:?}")
if [ "${calls:-0}" -ge 2 ] && [ -r "${HOOK_FAKE_SYSTEMCTL_RC2_FILE:-/nonexistent}" ]; then
    rc=$(cat "${HOOK_FAKE_SYSTEMCTL_RC2_FILE}")
fi
if [ "${rc}" = "1" ]; then
    printf '%s\n' "fake systemctl error" >&2
fi
exit "${rc}"
EOF
chmod +x "$HOOK_FIX_DIR/systemctl"

sed -e "s|/etc/default/c640-battery-limit|${HOOK_FAKE_DEFAULT}|g" -e "s|/run/c640-battery-limit/limit|${HOOK_FAKE_LIMIT}|g" -e "s|/run/c640-battery-limit|${HOOK_FAKE_RUNTIME}|g" -e "s|/usr/local/bin/c640-ec-control|${HOOK_FIX_DIR}/c640-ec-control|g" -e "s|/usr/bin/systemctl|${HOOK_FIX_DIR}/systemctl|g" "$HOOK_FILE" > "$HOOK_COPY"
HOOK_COPY_CONTENT="$(cat "$HOOK_COPY")"
assert_contains "${HOOK_FAKE_DEFAULT}" "$HOOK_COPY_CONTENT" "hook copy: default-file path substituted into sandbox"
assert_contains "${HOOK_FAKE_LIMIT}" "$HOOK_COPY_CONTENT" "hook copy: captured-limit path substituted into sandbox"
assert_contains "${HOOK_FIX_DIR}/c640-ec-control" "$HOOK_COPY_CONTENT" "hook copy: control binary path substituted into sandbox"
assert_contains "${HOOK_FIX_DIR}/systemctl" "$HOOK_COPY_CONTENT" "hook copy: systemctl path substituted into sandbox"
assert_not_contains "/etc/default/c640-battery-limit" "$HOOK_COPY_CONTENT" "hook copy: original default-file path absent"
assert_not_contains "/run/c640-battery-limit/limit" "$HOOK_COPY_CONTENT" "hook copy: original captured-limit path absent"
assert_not_contains "/usr/local/bin/c640-ec-control" "$HOOK_COPY_CONTENT" "hook copy: original control binary path absent"
assert_not_contains "/usr/bin/systemctl" "$HOOK_COPY_CONTENT" "hook copy: original systemctl path absent"

HOOK_RC=0
HOOK_OUT=""
HOOK_ERR=""

run_hook() {
    # $1 = hook argument (post/pre); $2 = fake control rc (default 0);
    # $3 = fake systemctl rc (default 0, i.e. service active);
    # $4 = hook copy to run (default $HOOK_COPY);
    # $5 = fake systemctl rc for 2nd+ invocations (default 0).
    # Resets the fake logs per case; captures stdout/stderr separately.
    : > "$HOOK_FAKE_LOG"
    : > "$HOOK_FAKE_SYSTEMCTL_LOG"
    printf '%s\n' "${2:-0}" > "$HOOK_FAKE_RC_FILE"
    printf '%s\n' "${3:-0}" > "$HOOK_FAKE_SYSTEMCTL_RC_FILE"
    printf '%s\n' "${5:-0}" > "$HOOK_FAKE_SYSTEMCTL_RC2_FILE"
    HOOK_RC=0
    (
        export HOOK_FAKE_LOG HOOK_FAKE_RC_FILE HOOK_FAKE_SYSTEMCTL_LOG HOOK_FAKE_SYSTEMCTL_RC_FILE HOOK_FAKE_SYSTEMCTL_RC2_FILE
        sh "${4:-$HOOK_COPY}" "$1"
    ) > "$HOOK_FIX_DIR/hook.out" 2> "$HOOK_FIX_DIR/hook.err" || HOOK_RC=$?
    HOOK_OUT="$(cat "$HOOK_FIX_DIR/hook.out" 2> /dev/null || true)"
    HOOK_ERR="$(cat "$HOOK_FIX_DIR/hook.err" 2> /dev/null || true)"
}

hook_log() {
    cat "$HOOK_FAKE_LOG" 2> /dev/null || true
}

hook_systemctl_log() {
    cat "$HOOK_FAKE_SYSTEMCTL_LOG" 2> /dev/null || true
}

printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook valid 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook valid 85: evaluates 85 as one argv"
assert_eq "" "$HOOK_ERR" "hook valid 85: no warning"
assert_eq "" "$HOOK_OUT" "hook valid 85: silent stdout"
assert_eq "systemctl is-active --quiet c640-battery-limit.service
systemctl is-active --quiet c640-battery-limit.service" "$(hook_systemctl_log)" "hook valid 85: is-active gate + pre-eval recheck queries (N1)"
assert_contains "internal=1" "$(hook_log)" "hook valid 85: eval marked internal (quiet CLI guidance, N4)"

# Supported single-line subset: space after `=`, indentation,
# surrounding quotes and CRLF all parse to the same value.
printf 'BATTERY_LIMIT= 85\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook space-after-= 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook space-after-= 85: evaluates 85"

printf '  BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook indented 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook indented 85: evaluates 85"

printf 'BATTERY_LIMIT="85"\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook double-quoted 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook double-quoted 85: evaluates 85"

printf "BATTERY_LIMIT='85'\n" > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook single-quoted 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook single-quoted 85: evaluates 85"

printf 'BATTERY_LIMIT=85\r\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook CRLF 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook CRLF 85: evaluates 85"

# Unsupported EnvironmentFile constructs must defer to the active daemon,
# rather than silently evaluating the hook's default 90.
assert_hook_unsupported() {
    label="$1"
    run_hook post
    assert_rc_eq 0 "$HOOK_RC" "hook ${label}: rc0"
    assert_eq "" "$(hook_log)" "hook ${label}: skips battery-eval"
    assert_contains "unsupported or unreadable" "$HOOK_ERR" "hook ${label}: warns on stderr"
}

printf 'BATTERY_LIMIT=8\\\n5\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "continuation"

printf 'BATTERY_LIMIT=85\nNOTE="line one\nBATTERY_LIMIT=90\nline three"\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "multiline quote hides assignment"

printf 'BATTERY_LIMIT=85\nNOTE="unterminated\nBATTERY_LIMIT=90\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "unterminated quote"

printf 'BATTERY_LIMIT="85"junk\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "malformed quote tail"

printf 'BATTERY_LIMIT=85"junk\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "double quote in unquoted limit"

printf "BATTERY_LIMIT=85'junk\n" > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "single quote in unquoted limit"

printf 'BATTERY_LIMIT=8\\5\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "BATTERY_LIMIT escape"

printf '%s\n' 'BATTERY_LIMIT=85' 'NOTE="foo\"' 'BATTERY_LIMIT=90' 'line three"' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "escaped double quote at EOL hides assignment"

printf '%s\n' 'NOTE="foo\"bar"' 'NOTE="even backslash pair\\"' 'BATTERY_LIMIT=85' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook escaped single-line NOTE: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook escaped single-line NOTE: evaluates 85"
assert_eq "" "$HOOK_ERR" "hook escaped single-line NOTE: no warning"

printf '\357\273\277BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "BOM"

printf 'BATTERY_LIMIT=85\rjunk\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "embedded CR"

printf 'BATTERY_LIMIT=85\000\n' > "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "NUL"

printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
chmod 000 "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "unreadable config"
chmod 600 "$HOOK_FAKE_DEFAULT"

rm -f "$HOOK_FAKE_DEFAULT"
mkdir "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "nonregular config"

rmdir "$HOOK_FAKE_DEFAULT"
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FIX_DIR/symlink-target"
ln -s "$HOOK_FIX_DIR/symlink-target" "$HOOK_FAKE_DEFAULT"
assert_hook_unsupported "symlink config"
rm -f "$HOOK_FAKE_DEFAULT" "$HOOK_FIX_DIR/symlink-target"

# Inactive service skips parsing entirely, including unsupported syntax.
printf 'BATTERY_LIMIT=8\\\n5\n' > "$HOOK_FAKE_DEFAULT"
run_hook post 0 3
assert_rc_eq 0 "$HOOK_RC" "hook inactive unsupported config: rc0"
assert_eq "" "$(hook_log)" "hook inactive unsupported config: no battery-eval"
assert_eq "" "$HOOK_ERR" "hook inactive unsupported config: silent"

# Optional real systemd parser comparison. This starts only transient
# printenv processes with private, test-generated EnvironmentFiles; it
# never invokes the EC control binary or changes a persistent unit.
if [ "${C640_SYSTEMD_ENVFILE_CROSSCHECK:-}" = "1" ]; then
    # Requested (=1): either the crosscheck cases really run below, or
    # an explicit SKIP line with the reason is printed AND recorded
    # as a failure -- a requested crosscheck must never silently pass
    # by not running. Unset/0: not requested, no line, no count.
    # Self-export the per-user runtime dir when XDG_RUNTIME_DIR is
    # unset (common in CI shells) so the --user bus is reachable;
    # the lint workflow does the same after starting user@.service.
    if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
        crosscheck_runtime_dir="/run/user/$(id -u)"
        export XDG_RUNTIME_DIR="$crosscheck_runtime_dir"
    fi
    if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -S "$XDG_RUNTIME_DIR/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    fi
    crosscheck_unavailable=""
    if ! command -v systemd-run > /dev/null 2>&1; then
        crosscheck_unavailable="systemd-run not found in PATH"
    elif ! systemctl --user show-environment > /dev/null 2>&1; then
        # Short readiness retry before declaring unavailable (a
        # just-started user manager may still be coming up); only
        # then does =1-unavailable become the SKIP+failure below.
        crosscheck_ready=0
        for _ in 1 2 3; do
            sleep 1
            if systemctl --user show-environment > /dev/null 2>&1; then
                crosscheck_ready=1
                break
            fi
        done
        if [ "$crosscheck_ready" -ne 1 ]; then
            crosscheck_unavailable="systemctl --user show-environment failed (user manager unavailable after readiness retries)"
        fi
    fi
    if [ -z "$crosscheck_unavailable" ]; then
        SYSTEMD_ENVFILE_FIX="$HOOK_FIX_DIR/systemd-envfile"
        printf 'BATTERY_LIMIT=8\\\n5\n' > "$SYSTEMD_ENVFILE_FIX"
        SYSTEMD_ENVFILE_OUT="$(systemd-run --user --quiet --wait --pipe --collect --property="EnvironmentFile=${SYSTEMD_ENVFILE_FIX}" /usr/bin/printenv BATTERY_LIMIT 2> /dev/null)" || SYSTEMD_ENVFILE_OUT=""
        assert_eq 85 "$SYSTEMD_ENVFILE_OUT" "systemd EnvironmentFile continuation parser cross-check"
        printf 'BATTERY_LIMIT=85\nNOTE="line one\nBATTERY_LIMIT=90\nline three"\n' > "$SYSTEMD_ENVFILE_FIX"
        SYSTEMD_ENVFILE_OUT="$(systemd-run --user --quiet --wait --pipe --collect --property="EnvironmentFile=${SYSTEMD_ENVFILE_FIX}" /usr/bin/printenv BATTERY_LIMIT 2> /dev/null)" || SYSTEMD_ENVFILE_OUT=""
        assert_eq 85 "$SYSTEMD_ENVFILE_OUT" "systemd EnvironmentFile multiline quote parser cross-check"
        printf '%s\n' 'BATTERY_LIMIT=85' 'NOTE="foo\"' 'BATTERY_LIMIT=90' 'line three"' > "$SYSTEMD_ENVFILE_FIX"
        SYSTEMD_ENVFILE_OUT="$(systemd-run --user --quiet --wait --pipe --collect --property="EnvironmentFile=${SYSTEMD_ENVFILE_FIX}" /usr/bin/printenv BATTERY_LIMIT 2> /dev/null)" || SYSTEMD_ENVFILE_OUT=""
        assert_eq 85 "$SYSTEMD_ENVFILE_OUT" "systemd EnvironmentFile escaped multiline quote parser cross-check"
    else
        printf '%s\n' "SKIP: systemd EnvironmentFile crosscheck requested (C640_SYSTEMD_ENVFILE_CROSSCHECK=1) but unavailable: $crosscheck_unavailable"
        fail "systemd EnvironmentFile crosscheck requested but unavailable: $crosscheck_unavailable (SKIP is not a pass)"
    fi
fi

assert_hook_invalid() {
    label="$1"
    value="$2"
    printf 'BATTERY_LIMIT=%s\n' "$value" > "$HOOK_FAKE_DEFAULT"
    run_hook post
    assert_rc_eq 0 "$HOOK_RC" "hook ${label}: rc0 despite invalid value"
    assert_eq "" "$(hook_log)" "hook ${label}: skips battery-eval"
    assert_contains "invalid BATTERY_LIMIT" "$HOOK_ERR" "hook ${label}: stderr warning"
}

assert_hook_invalid "garbage abc" "abc"

# Unrelated shell syntax in the file is inert (the old sourcing
# hook would have died here): a syntax-error line and an `exit`
# line before a valid assignment change nothing.
printf '%s\n' '!!!not shell(((' 'exit 9' 'BATTERY_LIMIT=85' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook syntax-error/exit lines: rc0 (file inert)"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook syntax-error/exit lines: valid 85 still parsed"

rm -f "$HOOK_MARKER"
printf 'BATTERY_LIMIT=$(touch %s)\n' "$HOOK_MARKER" > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook command-substitution value: rc0"
assert_eq "" "$(hook_log)" "hook command-substitution value: skips battery-eval"
assert_not_contains '$(touch' "$HOOK_ERR" "hook command-substitution value: warning omits untrusted syntax"
if [ ! -e "$HOOK_MARKER" ]; then
    ok
else
    fail "hook command-substitution value: marker must not be created (file never executed)"
fi

rm -f "$HOOK_FAKE_DEFAULT"
printf '90\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook missing default file: rc0"
assert_contains "argc=2 battery-eval 90" "$(hook_log)" "hook missing default file: defaults to 90"
assert_eq "" "$HOOK_ERR" "hook missing default file: no invalid-value warning"

assert_hook_invalid "out-of-range 999" "999"

assert_hook_invalid "out-of-range 10" "10"
assert_hook_invalid "zero" "0"

printf 'BATTERY_LIMIT=085\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook leading zeros 085: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook leading zeros 085: normalized to 85"
assert_not_contains "battery-eval 085" "$(hook_log)" "hook leading zeros 085: not passed through verbatim"

assert_hook_invalid "over-long 1000" "1000"

assert_hook_invalid "huge 20-digit" "12345678901234567890"

printf 'BATTERY_LIMIT=\n' > "$HOOK_FAKE_DEFAULT"
printf '90\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook empty value: rc0"
assert_contains "argc=2 battery-eval 90" "$(hook_log)" "hook empty value: falls back to 90"
assert_eq "" "$HOOK_ERR" "hook empty value: no invalid-value warning"

{
    printf 'BATTERY_LIMIT=85'
    head -c 1000 /dev/zero | tr '\0' ' '
    head -c 1000 /dev/zero | tr '\0' '\t'
    printf '\n'
} > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook trailing whitespace 85: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook trailing whitespace 85: evaluates 85"

assert_hook_invalid "all-zeros 000" "000"

rm -f "$HOOK_MARKER"
printf 'BATTERY_LIMIT=`touch %s`\n' "$HOOK_MARKER" > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook backtick value: rc0"
assert_eq "" "$(hook_log)" "hook backtick value: skips battery-eval"
assert_contains "invalid BATTERY_LIMIT" "$HOOK_ERR" "hook backtick value: warns on stderr"
if [ ! -e "$HOOK_MARKER" ]; then
    ok
else
    fail "hook backtick value: marker must not be created (file never executed)"
fi

# A live invalid edit while the daemon remains active must not replay the
# default 90 over its retained 85 limit. Both resumes query active state.
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook live-edit daemon limit: initial 85 rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook live-edit daemon limit: initial active evaluation uses 85"
printf 'BATTERY_LIMIT=100\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook live-edit invalid limit: rc0"
assert_eq "" "$(hook_log)" "hook live-edit invalid limit: no evaluation while daemon retains 85"
assert_contains "invalid BATTERY_LIMIT" "$HOOK_ERR" "hook live-edit invalid limit: warning"
assert_eq "systemctl is-active --quiet c640-battery-limit.service" "$(hook_systemctl_log)" "hook live-edit invalid limit: daemon still active, no stop/restart"

# A concurrently stopping service owns the lock and must win.
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
rm -f "$HOOK_FIX_DIR/lock-ready"
(
    flock -x 9
    touch "$HOOK_FIX_DIR/lock-ready"
    sleep 2
) 9< "$HOOK_FAKE_RUNTIME" &
hook_lock_pid=$!
for _hook_wait in 1 2 3 4 5 6 7 8 9 10; do
    [ -e "$HOOK_FIX_DIR/lock-ready" ] && break
    sleep 0.1
done
if [ ! -e "$HOOK_FIX_DIR/lock-ready" ]; then
    fail "hook lock test could not acquire the fixture lock"
fi
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook lock contention does not fail resume"
assert_eq "" "$(hook_log)" "hook skips while stop owns the lock"
assert_contains "resume lock unavailable" "$HOOK_ERR" "hook reports lock contention"
wait "$hook_lock_pid"

# The resume hook only evaluates when the active daemon's published
# normalized startup limit matches the current parsed setting.
rm -f "$HOOK_FAKE_DEFAULT"
run_hook post
assert_eq "" "$(hook_log)" "hook live remove: skips evaluation while daemon retains 85"
assert_contains "captured limit" "$HOOK_ERR" "hook live remove: warns about captured limit"

printf 'BATTERY_LIMIT=\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_eq "" "$(hook_log)" "hook live empty edit: skips default 90 while daemon retains 85"
assert_contains "captured limit" "$HOOK_ERR" "hook live empty edit: warns about captured limit"

printf 'BATTERY_LIMIT=90\n' > "$HOOK_FAKE_DEFAULT"
run_hook post
assert_eq "" "$(hook_log)" "hook live valid edit 90: skips while daemon retains 85"
assert_contains "captured limit" "$HOOK_ERR" "hook live valid edit 90: warns about captured limit"

printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
rm -f "$HOOK_FAKE_LIMIT"
run_hook post
assert_eq "" "$(hook_log)" "hook missing captured limit: skips evaluation"
assert_contains "captured limit" "$HOOK_ERR" "hook missing captured limit: warns"

printf '85\n' > "$HOOK_FAKE_LIMIT"
chmod 000 "$HOOK_FAKE_LIMIT"
run_hook post
assert_eq "" "$(hook_log)" "hook unreadable captured limit: skips evaluation"
assert_contains "captured limit" "$HOOK_ERR" "hook unreadable captured limit: warns"
chmod 600 "$HOOK_FAKE_LIMIT"

# Hook captured-limit garbage forms (#15): directory, symlink and
# FIFO captures and a non-normalized "085" capture all defer (skip
# evaluation, warn about the captured limit, hook rc 0). The hook's
# -f/-L checks short-circuit before any cmp, so a FIFO cannot block.
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
rm -rf "$HOOK_FAKE_LIMIT"
mkdir "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook captured directory: rc0"
assert_eq "" "$(hook_log)" "hook captured directory: skips battery-eval"
assert_contains "captured limit" "$HOOK_ERR" "hook captured directory: warns about captured limit"
rmdir "$HOOK_FAKE_LIMIT"

printf '85\n' > "$HOOK_FIX_DIR/captured-target"
ln -s "$HOOK_FIX_DIR/captured-target" "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook captured symlink: rc0"
assert_eq "" "$(hook_log)" "hook captured symlink: skips battery-eval"
assert_contains "captured limit" "$HOOK_ERR" "hook captured symlink: warns about captured limit"
rm -f "$HOOK_FAKE_LIMIT" "$HOOK_FIX_DIR/captured-target"

mkfifo "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook captured FIFO: rc0 (no block)"
assert_eq "" "$(hook_log)" "hook captured FIFO: skips battery-eval"
assert_contains "captured limit" "$HOOK_ERR" "hook captured FIFO: warns about captured limit"
rm -f "$HOOK_FAKE_LIMIT"

# Daemon publishes the normalized limit, so an "085" capture never
# byte-matches the configured 85: defer rather than evaluate.
printf '085\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook captured 085 non-normalized: rc0"
assert_eq "" "$(hook_log)" "hook captured 085 non-normalized: skips battery-eval"
assert_contains "captured limit" "$HOOK_ERR" "hook captured 085 non-normalized: warns about captured limit"
printf '85\n' > "$HOOK_FAKE_LIMIT"

printf 'abc\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook captured garbage abc: rc0"
assert_eq "" "$(hook_log)" "hook captured garbage abc: skips battery-eval"
assert_contains "captured limit" "$HOOK_ERR" "hook captured garbage abc: warns about captured limit"
printf '85\n' > "$HOOK_FAKE_LIMIT"

# A service restart publishes its newly captured 90; the same valid edit
# now matches and is evaluated.
printf 'BATTERY_LIMIT=90\n' > "$HOOK_FAKE_DEFAULT"
printf '90\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook restarted daemon snapshot 90: rc0"
assert_contains "argc=2 battery-eval 90" "$(hook_log)" "hook restarted daemon snapshot 90: evaluates matching limit"

printf 'BATTERY_LIMIT=90\nBATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post
assert_rc_eq 0 "$HOOK_RC" "hook duplicate last-wins: rc0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook duplicate last-wins: last assignment evaluated"

printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
run_hook post 1
assert_rc_eq 0 "$HOOK_RC" "hook fake-control rc1: hook still exits 0"
assert_contains "argc=2 battery-eval 85" "$(hook_log)" "hook fake-control rc1: eval was attempted"
assert_contains "battery-eval failed (limit 85%)" "$HOOK_ERR" "hook fake-control rc1: failure surfaced on stderr"

run_hook pre
assert_rc_eq 0 "$HOOK_RC" "hook pre argument: rc0"
assert_eq "" "$(hook_log)" "hook pre argument: control binary not called"

# Service-state gate: the hook re-evaluates only while
# c640-battery-limit is active. rc3 = stopped/inactive, rc4 = unit
# not found, rc1 = systemctl error (the fake prints to stderr).
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
run_hook post 0 3
assert_rc_eq 0 "$HOOK_RC" "hook stopped unit rc3: rc0"
assert_eq "" "$(hook_log)" "hook stopped unit rc3: control binary not called"
assert_eq "" "$HOOK_ERR" "hook stopped unit rc3: stderr empty"
assert_eq "systemctl is-active --quiet c640-battery-limit.service" "$(hook_systemctl_log)" "hook stopped unit rc3: single is-active query only"
assert_not_contains "is-enabled" "$(hook_systemctl_log)" "hook stopped unit rc3: no enabled-state query"

# Tier3 #6 (hook): an activating unit is not active (is-active rc 3),
# so the hook stands down with a single gate query and no eval --
# the hook checks active only, exactly as for inactive rc 3 above.
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post 0 3
assert_rc_eq 0 "$HOOK_RC" "hook activating (is-active rc3): rc0"
assert_eq "" "$(hook_log)" "hook activating (is-active rc3): control binary not called (stand-down)"
assert_eq "" "$HOOK_ERR" "hook activating (is-active rc3): silent stand-down"
assert_eq "systemctl is-active --quiet c640-battery-limit.service" "$(hook_systemctl_log)" "hook activating (is-active rc3): single is-active query only (active-only gate)"

printf 'BATTERY_LIMIT=abc\n' > "$HOOK_FAKE_DEFAULT"
run_hook post 0 3
assert_rc_eq 0 "$HOOK_RC" "hook stopped unit garbage limit: rc0"
assert_eq "" "$(hook_log)" "hook stopped unit garbage limit: control binary not called (gate before parse)"
assert_eq "" "$HOOK_ERR" "hook stopped unit garbage limit: no invalid-value warning (gate before parse)"

printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
run_hook post 0 4
assert_rc_eq 0 "$HOOK_RC" "hook nonexistent unit rc4: rc0"
assert_eq "" "$(hook_log)" "hook nonexistent unit rc4: control binary not called"

run_hook post 0 1
assert_rc_eq 0 "$HOOK_RC" "hook systemctl rc1 error: rc0"
assert_eq "" "$(hook_log)" "hook systemctl rc1 error: control binary not called"
assert_contains "fake systemctl error" "$HOOK_ERR" "hook systemctl rc1 error: systemctl stderr passes through"

# N1/m5: the service stops between the initial gate and the pre-eval
# recheck (2nd systemctl call rc3): the hook stands down silently and
# never calls the control binary, still exiting 0.
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
run_hook post 0 0 "$HOOK_COPY" 3
assert_rc_eq 0 "$HOOK_RC" "hook recheck-inactive: rc0"
assert_eq "" "$(hook_log)" "hook recheck-inactive: control binary not called"
assert_eq "" "$HOOK_ERR" "hook recheck-inactive: silent stand-down"
assert_eq "systemctl is-active --quiet c640-battery-limit.service
systemctl is-active --quiet c640-battery-limit.service" "$(hook_systemctl_log)" "hook recheck-inactive: gate + recheck queries"

# m5 hook bound: a sleeping control binary is killed by the hook's
# timeout(1) bound (shortened to 1s in this copy); the hook reports an
# eval failure on stderr and still exits 0 promptly.
HOOK_SLEEP_DIR="$HOOK_FIX_DIR/sleep-control"
mkdir -p "$HOOK_SLEEP_DIR"
cat > "$HOOK_SLEEP_DIR/c640-ec-control" << 'EOF'
#!/bin/sh
printf 'argc=%s %s\n' "$#" "$*" >> "${HOOK_FAKE_LOG:?}"
sleep 5
exit 0
EOF
chmod +x "$HOOK_SLEEP_DIR/c640-ec-control"
HOOK_SLEEP_COPY="$HOOK_FIX_DIR/c640-ec-sleep-sleep.sh"
sed -e "s|/etc/default/c640-battery-limit|${HOOK_FAKE_DEFAULT}|g" -e "s|/run/c640-battery-limit/limit|${HOOK_FAKE_LIMIT}|g" -e "s|${HOOK_FIX_DIR}/c640-ec-control|${HOOK_SLEEP_DIR}/c640-ec-control|g" -e "s|timeout -k 2s 10s|timeout -k 1s 1s|g" "$HOOK_COPY" > "$HOOK_SLEEP_COPY"
assert_contains "${HOOK_SLEEP_DIR}/c640-ec-control" "$(cat "$HOOK_SLEEP_COPY")" "hook sleep-control copy: control path substituted"
printf 'BATTERY_LIMIT=85\n' > "$HOOK_FAKE_DEFAULT"
printf '85\n' > "$HOOK_FAKE_LIMIT"
hook_t0="$(date +%s)"
run_hook post 0 0 "$HOOK_SLEEP_COPY"
hook_elapsed=$(($(date +%s) - hook_t0))
assert_rc_eq 0 "$HOOK_RC" "hook sleeping control: rc0 despite timeout (always-exit-0)"
assert_contains "battery-eval failed (limit 85%)" "$HOOK_ERR" "hook sleeping control: timeout treated as eval failure"
if [ "$hook_elapsed" -le 4 ]; then
    ok
else
    fail "hook sleeping control: eval must complete bounded (took ${hook_elapsed}s)"
fi

HOOK_COPY_MISSING="$HOOK_FIX_DIR/c640-ec-sleep-missing-systemctl.sh"
sed -e "s|/etc/default/c640-battery-limit|${HOOK_FAKE_DEFAULT}|g" -e "s|/run/c640-battery-limit/limit|${HOOK_FAKE_LIMIT}|g" -e "s|/usr/local/bin/c640-ec-control|${HOOK_FIX_DIR}/c640-ec-control|g" -e "s|/usr/bin/systemctl|${HOOK_FIX_DIR}/no-such-systemctl|g" "$HOOK_FILE" > "$HOOK_COPY_MISSING"
assert_contains "${HOOK_FIX_DIR}/no-such-systemctl" "$(cat "$HOOK_COPY_MISSING")" "hook missing-systemctl copy: systemctl path pointed at nonexistent file"
assert_not_contains "/etc/default/c640-battery-limit" "$(cat "$HOOK_COPY_MISSING")" "hook missing-systemctl copy: original default path absent"
assert_not_contains "/run/c640-battery-limit/limit" "$(cat "$HOOK_COPY_MISSING")" "hook missing-systemctl copy: original captured-limit path absent"
assert_not_contains "/usr/local/bin/c640-ec-control" "$(cat "$HOOK_COPY_MISSING")" "hook missing-systemctl copy: original control path absent"
assert_not_contains "/usr/bin/systemctl" "$(cat "$HOOK_COPY_MISSING")" "hook missing-systemctl copy: original systemctl path absent"
run_hook post 0 0 "$HOOK_COPY_MISSING"
assert_rc_eq 0 "$HOOK_RC" "hook missing systemctl binary: rc0"
assert_eq "" "$(hook_log)" "hook missing systemctl binary: control binary not called"
assert_contains "no-such-systemctl" "$HOOK_ERR" "hook missing systemctl binary: shell error passes through"

run_hook pre 0 0
assert_rc_eq 0 "$HOOK_RC" "hook pre active unit: rc0"
assert_eq "" "$(hook_log)" "hook pre active unit: control binary not called"
assert_eq "" "$(hook_systemctl_log)" "hook pre active unit: systemctl gate not queried (post-only)"

# ---------------------------------------------------------------------------
# 2. Battery backend-confirmation matrix (#45)
# ---------------------------------------------------------------------------

# absent BAT0 + failing ectool -> nonzero, no false success
reset_bat
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "absent BAT0 + ectool fail: battery-eval"
assert_contains "no backend confirmed" "$RUN_OUT" "absent BAT0 + ectool fail: distinct reason"
run_control battery-limit 85
assert_rc_nonzero "$RUN_RC" "absent BAT0 + ectool fail: battery-limit"
assert_not_contains "Battery limit set to" "$RUN_OUT" "absent BAT0 + ectool fail: no limit success claim"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "absent BAT0 + ectool fail: no AC bypass claim"

# absent BAT0 + ectool ok -> degraded success rc 0
reset_bat
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "absent BAT0 + ectool ok: battery-eval degraded success"

# sysfs absent + ectool ok -> rc 0 (degraded)
reset_bat
set_cap 50
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "sysfs absent + ectool ok: battery-eval"
assert_contains "degraded" "$RUN_OUT" "sysfs absent + ectool ok: degraded warning"
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "sysfs absent + ectool ok: battery-limit"
assert_contains "requested auto confirmed by ectool(rc0, no readback)" "$RUN_OUT" "sysfs absent + ectool ok: success names ectool(rc0, no readback) (m2)"

# unsupported want + failing ectool -> nonzero (inhibit not in supported list)
reset_bat
set_cap 95
set_behaviour "[auto] force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "unsupported inhibit + ectool fail: battery-eval"
assert_contains "unsupported" "$RUN_OUT" "unsupported inhibit: distinct reason"
run_control battery-idle
assert_rc_nonzero "$RUN_RC" "unsupported inhibit + ectool fail: battery-idle"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "unsupported inhibit: no AC bypass claim"
assert_not_contains "Battery charging paused" "$RUN_OUT" "unsupported inhibit: no paused claim"

# write failure (fake sudo tee fails) + failing ectool -> nonzero
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_SUDO_TEE_FAIL=1
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "sysfs write fail + ectool fail: battery-eval"
assert_contains "write/readback failed" "$RUN_OUT" "sysfs write fail: distinct reason"

# write failure + ectool ok -> degraded success rc 0
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_SUDO_TEE_FAIL=1
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "sysfs write fail + ectool ok: degraded success"
assert_contains "degraded" "$RUN_OUT" "sysfs write fail + ectool ok: degraded warning"

# already inhibit-charge + failing ectool + cap>=pct -> rc 0, AC bypass claim allowed
reset_bat
set_cap 95
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "already inhibit + ectool fail: battery-eval"
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "already inhibit + ectool fail: battery-limit"
assert_contains "Requested inhibit-charge confirmed by sysfs(write+readback)" "$RUN_OUT" "already inhibit: success names sysfs(write+readback) (m2)"
assert_contains "(AC bypass active)" "$RUN_OUT" "already inhibit: AC bypass claim allowed when confirmed"

# already auto + failing ectool + cap<pct -> rc 0
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "already auto + ectool fail + cap<pct: battery-eval"

# sysfs write success through fake sudo (kernel bracket semantics + readback)
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "sysfs write inhibit (ectool fail): battery-eval"
assert_contains "auto [inhibit-charge] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "sysfs write inhibit: brackets moved, list preserved"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "inhibit-charge" ]; then
    ok
else
    fail "sysfs write inhibit: truth sidecar expected 'inhibit-charge', got '$truth_val'"
fi

reset_bat
set_cap 50
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "sysfs write auto (ectool fail): battery-eval"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "sysfs write auto: brackets moved, list preserved"

# unplugged -> auto/normal even at/above pct
reset_bat
set_cap 95
set_ac 0
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "unplugged at cap>=pct: battery-eval requests auto"
assert_contains "inhibit-charge [auto]" "$(cat "$BAT_DIR/charge_behaviour")" "unplugged: auto applied"

# battery-limit success below pct must not claim AC bypass
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "battery-limit below pct: rc"
assert_contains "requested auto confirmed by sysfs(write+readback)+ectool(rc0, no readback)" "$RUN_OUT" "battery-limit below pct: success names both differentiated backends (m2)"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "battery-limit below pct: no AC bypass claim"

# battery-full: sysfs-only success, then total failure
reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=fail
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full sysfs-only: rc"
assert_contains "requested auto confirmed by sysfs(write+readback)" "$RUN_OUT" "battery-full sysfs-only: success names sysfs(write+readback) (m2)"

reset_bat
set_behaviour "[inhibit-charge] force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-full
assert_rc_nonzero "$RUN_RC" "battery-full unsupported+failing ectool: rc"
assert_not_contains "restored to 100% standard mode (requested" "$RUN_OUT" "battery-full failure: no success claim"

# battery-idle: ectool-only success, then missing-ectool failure
reset_bat
FAKE_ECTOOL_MODE=ok
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle ectool-only: rc"
assert_contains "requested inhibit-charge confirmed by ectool(rc0, no readback) (AC bypass active)" "$RUN_OUT" "battery-idle ectool-only: confirmed wording (m2)"

reset_bat
C640_ECTOOL_BIN="$SANDBOX/nope/ectool"
run_control battery-idle
assert_rc_nonzero "$RUN_RC" "battery-idle missing ectool + absent sysfs: rc"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "battery-idle missing ectool: no AC bypass claim"
assert_contains "ectool missing" "$RUN_OUT" "battery-idle missing ectool: distinct reason"

# invalid pct still rejected
reset_bat
run_control battery-limit 10
assert_rc_nonzero "$RUN_RC" "battery-limit 10 rejected"

# battery-limit is one-shot (#3): with an active daemon it warns
# that the daemon still enforces its startup-captured limit and
# gives the complete persistent steps; success always states the
# one-shot evaluation was not persisted.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 1
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "battery-limit with active daemon: rc"
assert_contains "still enforces the startup-captured limit" "$RUN_OUT" "battery-limit with active daemon: stale-limit warning"
assert_contains "install-ec.sh --enable-battery-limit 85" "$RUN_OUT" "battery-limit with active daemon: persistent install hint"
assert_contains "/etc/default/c640-battery-limit" "$RUN_OUT" "battery-limit with active daemon: config file hint"
assert_contains "sudo systemctl restart c640-battery-limit" "$RUN_OUT" "battery-limit with active daemon: restart hint"
assert_contains "One-shot evaluation only" "$RUN_OUT" "battery-limit with active daemon: success states one-shot"
assert_contains "was not changed" "$RUN_OUT" "battery-limit with active daemon: success states config untouched"
assert_not_contains "will re-apply its captured limit" "$RUN_OUT" "battery-limit with active daemon: no duplicate daemon-reapply warning"

reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "battery-limit with inactive daemon: rc"
assert_not_contains "still enforces" "$RUN_OUT" "battery-limit with inactive daemon: no stale-limit warning"
assert_contains "One-shot evaluation only" "$RUN_OUT" "battery-limit with inactive daemon: success states one-shot"
assert_contains "was not changed" "$RUN_OUT" "battery-limit with inactive daemon: success states config untouched"

# N4: direct CLI battery-eval mirrors battery-limit guidance when a
# daemon is active; the internal (hook/installer-advisory) form stays
# quiet via C640_BATTERY_EVAL_INTERNAL=1.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 1
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "battery-eval with active daemon: rc"
assert_contains "still enforces the startup-captured limit" "$RUN_OUT" "battery-eval with active daemon: stale-limit guidance (N4)"
assert_contains "this one-shot evaluation was not persisted" "$RUN_OUT" "battery-eval with active daemon: one-shot guidance (N4)"
assert_contains "install-ec.sh --enable-battery-limit 85" "$RUN_OUT" "battery-eval with active daemon: persistent install hint (N4)"
assert_contains "sudo systemctl restart c640-battery-limit" "$RUN_OUT" "battery-eval with active daemon: restart hint (N4)"

reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 1
export C640_BATTERY_EVAL_INTERNAL=1
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "battery-eval internal with active daemon: rc"
assert_not_contains "still enforces the startup-captured limit" "$RUN_OUT" "battery-eval internal: guidance suppressed (N4)"
unset C640_BATTERY_EVAL_INTERNAL

reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "battery-eval with inactive daemon: rc"
assert_not_contains "still enforces the startup-captured limit" "$RUN_OUT" "battery-eval with inactive daemon: no guidance (N4)"

# ---------------------------------------------------------------------------
# 2b. Cached charge_behaviour can no longer confirm (Stage 1)
# ---------------------------------------------------------------------------

# KEY: cache-fail moves the display brackets to inhibit-charge while the
# truth sidecar stays auto and the write fails. Eval 1 must fail, and
# eval 2 (display already reads inhibit-charge) must ALSO fail: under
# the old already-active shortcut eval 2 returned 0 from the cached
# readback alone without any write.
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_SUDO_TEE_MODE=cache-fail
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "cache-fail eval1: battery-eval"
assert_contains "write-failed" "$RUN_OUT" "cache-fail eval1: reason names sysfs write-failed"
assert_contains "[inhibit-charge]" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "cache-fail eval1: display brackets moved despite EC failure"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "auto" ]; then
    ok
else
    fail "cache-fail eval1: truth sidecar expected 'auto', got '$truth_val'"
fi
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "cache-fail eval2 (display already inhibit): battery-eval"
assert_contains "write-failed" "$RUN_OUT" "cache-fail eval2: reason names sysfs write-failed"
assert_not_contains "confirmed by sysfs(write+readback)" "$RUN_OUT" "cache-fail eval2: no sysfs success claim"
assert_not_contains "confirmed by ectool(rc0, no readback)" "$RUN_OUT" "cache-fail eval2: no ectool success claim"
assert_contains "[inhibit-charge]" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "cache-fail eval2: display shows [inhibit-charge]"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "auto" ]; then
    ok
else
    fail "cache-fail eval2: truth sidecar expected 'auto', got '$truth_val'"
fi

# already-active + mode ok + ectool fail -> rc 0 degraded, and the
# write is actually attempted through fake sudo tee (no shortcut).
reset_bat
set_cap 95
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_SUDO_TEE_MODE=ok
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "already inhibit + mode ok + ectool fail: battery-eval degraded rc0"
assert_contains "degraded" "$RUN_OUT" "already inhibit + mode ok: degraded warning"
tee_calls="$(grep -c 'tee charge_behaviour' "$FAKE_SUDO_TEE_LOG" 2> /dev/null || true)"
assert_eq 1 "${tee_calls:-0}" "already inhibit + mode ok: fake sudo tee invoked (write attempted)"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "inhibit-charge" ]; then
    ok
else
    fail "already inhibit + mode ok: truth sidecar expected 'inhibit-charge', got '$truth_val'"
fi

# silent-ignore: tee exits 0 but nothing moves, so readback differs.
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_SUDO_TEE_MODE=silent-ignore
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "silent-ignore + ectool fail: battery-eval"
assert_contains "readback-mismatch" "$RUN_OUT" "silent-ignore: reason names readback-mismatch"
assert_contains "[auto] inhibit-charge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "silent-ignore: display unchanged"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "auto" ]; then
    ok
else
    fail "silent-ignore: truth sidecar expected 'auto' (unchanged), got '$truth_val'"
fi

# cache-fail + ectool ok -> degraded rc 0 via ectool, reason names
# the sysfs write failure.
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_SUDO_TEE_MODE=cache-fail
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "cache-fail + ectool ok: battery-eval degraded rc0"
assert_contains "degraded" "$RUN_OUT" "cache-fail + ectool ok: degraded warning"
assert_contains "write-failed" "$RUN_OUT" "cache-fail + ectool ok: reason names sysfs write-failed"

# Reason distinctness (each with failing ectool): absent vs empty vs
# unsupported vs unreadable must be distinguishable in the message.
reset_bat
set_cap 50
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "sysfs absent + ectool fail: battery-eval"
assert_contains "sysfs absent" "$RUN_OUT" "sysfs absent: reason says absent"
assert_not_contains "sysfs unsupported" "$RUN_OUT" "sysfs absent: reason is not unsupported"

reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge"
chmod u+w "$BAT_DIR/charge_behaviour"
: > "$BAT_DIR/charge_behaviour"
chmod 444 "$BAT_DIR/charge_behaviour"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "sysfs empty + ectool fail: battery-eval"
assert_contains "sysfs empty" "$RUN_OUT" "sysfs empty: reason says empty"
assert_not_contains "sysfs unsupported" "$RUN_OUT" "sysfs empty: reason is not unsupported"

reset_bat
set_cap 95
set_behaviour "[auto] force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "sysfs unsupported + ectool fail: battery-eval"
assert_contains "sysfs unsupported" "$RUN_OUT" "sysfs unsupported: reason says unsupported"
assert_not_contains "sysfs absent" "$RUN_OUT" "sysfs unsupported: reason is not absent"

reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
chmod 000 "$BAT_DIR/charge_behaviour"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
chmod 644 "$BAT_DIR/charge_behaviour"
assert_rc_nonzero "$RUN_RC" "sysfs unreadable (chmod 000) + ectool fail: battery-eval"
assert_contains "sysfs unreadable" "$RUN_OUT" "sysfs unreadable: reason says unreadable"
assert_not_contains "sysfs unsupported" "$RUN_OUT" "sysfs unreadable: reason is not unsupported"

# ---------------------------------------------------------------------------
# 2c. Stage 2: strict percent parsing, AC tri-state, degraded
# surfacing on full/idle, daemon-undo warning, dispatch arity
# ---------------------------------------------------------------------------

# NEW-A: huge digit strings are rejected by the length-bounded regex
# before any arithmetic test (no rc2-in-||-chain bypass, no overflow).
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-limit 99999999999999999999
assert_rc_eq 1 "$RUN_RC" "huge pct battery-limit: rc1"
assert_contains "must be an integer between 20 and 95" "$RUN_OUT" "huge pct battery-limit: validator error"
assert_not_contains "Battery limit set to" "$RUN_OUT" "huge pct battery-limit: no success claim"
run_control battery-eval 99999999999999999999
assert_rc_eq 1 "$RUN_RC" "huge pct battery-eval: rc1"
assert_contains "must be an integer between 20 and 95" "$RUN_OUT" "huge pct battery-eval: validator error"
run_control battery-daemon 99999999999999999999
assert_rc_eq 1 "$RUN_RC" "huge pct battery-daemon: rc1 before loop"
assert_not_contains "Starting Chell battery protection daemon" "$RUN_OUT" "huge pct battery-daemon: loop never starts"
run_control kblight 99999999999999999999
assert_rc_eq 1 "$RUN_RC" "huge pct kblight: rc1"
assert_contains "Keyboard backlight must be an integer between 0 and 100" "$RUN_OUT" "huge pct kblight: validator error"

# N4: an explicit empty percent is rejected (${2-90} CLI forms), never
# silently defaulted to 90/50/3000. No-arg defaults above still apply.
run_control battery-limit ""
assert_rc_eq 1 "$RUN_RC" "empty pct battery-limit: rc1"
assert_contains "must be an integer between 20 and 95 (got: )" "$RUN_OUT" "empty pct battery-limit: validator error"
assert_not_contains "Battery limit set to" "$RUN_OUT" "empty pct battery-limit: no success claim"
run_control battery-eval ""
assert_rc_eq 1 "$RUN_RC" "empty pct battery-eval: rc1"
assert_not_contains "Battery charge state" "$RUN_OUT" "empty pct battery-eval: no apply claim"
run_control battery-daemon ""
assert_rc_eq 1 "$RUN_RC" "empty pct battery-daemon: rc1 before loop"
assert_not_contains "Starting Chell battery protection daemon" "$RUN_OUT" "empty pct battery-daemon: loop never starts"
run_control kblight ""
assert_rc_eq 1 "$RUN_RC" "empty pct kblight: rc1"
assert_contains "Keyboard backlight must be an integer between 0 and 100 (got: )" "$RUN_OUT" "empty pct kblight: validator error"
run_control fan-speed ""
assert_rc_eq 1 "$RUN_RC" "empty fan-speed: rc1"
assert_contains "Fan speed must be a positive integer (got: )" "$RUN_OUT" "empty fan-speed: validator error"
# No-arg forms keep their documented defaults.
run_control battery-eval
assert_rc_eq 0 "$RUN_RC" "no-arg battery-eval: documented 90 default applies"

# NEW-A: leading zeros are decimal, never octal (010 == 10, 08 == 8).
reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '0\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '255\n' > "$KBLIGHT_DIR_FIX/max_brightness"
run_control kblight 010
assert_rc_eq 0 "$RUN_RC" "kblight 010: rc0 (no octal abort)"
assert_contains "Keyboard backlight set to 10% (25/255)" "$RUN_OUT" "kblight 010: normalized to 10 percent"
if [ "$(cat "$KBLIGHT_DIR_FIX/brightness")" = "25" ]; then
    ok
else
    fail "kblight 010: brightness file expected 25, got '$(cat "$KBLIGHT_DIR_FIX/brightness")'"
fi
run_control kblight 08
assert_rc_eq 0 "$RUN_RC" "kblight 08: rc0 (no octal abort)"
assert_contains "Keyboard backlight set to 8% (20/255)" "$RUN_OUT" "kblight 08: normalized to 8 percent"
if [ "$(cat "$KBLIGHT_DIR_FIX/brightness")" = "20" ]; then
    ok
else
    fail "kblight 08: brightness file expected 20, got '$(cat "$KBLIGHT_DIR_FIX/brightness")'"
fi

reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 085
assert_rc_eq 0 "$RUN_RC" "battery-eval 085: accepted rc0 (normalized)"
assert_contains "auto [inhibit-charge] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "battery-eval 085: inhibit-charge applied at >=85"

# #4: battery-full degraded success warns like eval, naming ectool.
reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=fail
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full sysfs-only degraded: rc"
assert_contains "(degraded)" "$RUN_OUT" "battery-full sysfs-only: degraded warning"
assert_contains "ectool chargecontrol normal failed" "$RUN_OUT" "battery-full sysfs-only: degraded reason names ectool"
# N3: the degraded warning precedes the success line.
warn_line="$(printf '%s\n' "$RUN_OUT" | grep -n '(degraded)' | head -n 1 | cut -d: -f1)"
success_line="$(printf '%s\n' "$RUN_OUT" | grep -n 'restored to 100% standard mode' | head -n 1 | cut -d: -f1)"
if [ -n "$warn_line" ] && [ -n "$success_line" ] && [ "$warn_line" -lt "$success_line" ]; then
    ok
else
    fail "battery-full degraded ordering: warning (line ${warn_line:-none}) must precede success (line ${success_line:-none})"
fi

# #4: battery-idle degraded successes warn, naming the failing backend.
reset_bat
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=fail
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle sysfs-only degraded: rc"
assert_contains "(degraded)" "$RUN_OUT" "battery-idle sysfs-only: degraded warning"
assert_contains "ectool chargecontrol idle failed" "$RUN_OUT" "battery-idle sysfs-only: degraded reason names ectool"
# N3: the degraded warning precedes the success line.
warn_line="$(printf '%s\n' "$RUN_OUT" | grep -n '(degraded)' | head -n 1 | cut -d: -f1)"
success_line="$(printf '%s\n' "$RUN_OUT" | grep -n 'Battery charging paused' | head -n 1 | cut -d: -f1)"
if [ -n "$warn_line" ] && [ -n "$success_line" ] && [ "$warn_line" -lt "$success_line" ]; then
    ok
else
    fail "battery-idle degraded ordering: warning (line ${warn_line:-none}) must precede success (line ${success_line:-none})"
fi

reset_bat
FAKE_ECTOOL_MODE=ok
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle ectool-only degraded: rc"
assert_contains "(degraded)" "$RUN_OUT" "battery-idle ectool-only: degraded warning"
assert_contains "sysfs absent" "$RUN_OUT" "battery-idle ectool-only: degraded reason names sysfs"

# AC tri-state: battery-idle refuses when AC is KNOWN off (before apply).
reset_bat
set_ac 0
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-idle
assert_rc_eq 1 "$RUN_RC" "battery-idle AC known-off: rc1 refused"
assert_contains "AC not connected (known off); refusing battery-idle" "$RUN_OUT" "battery-idle AC known-off: refusal reason"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "battery-idle AC known-off: no AC bypass claim"
assert_not_contains "Battery charging paused" "$RUN_OUT" "battery-idle AC known-off: no paused claim"
assert_contains "[auto] inhibit-charge" "$(cat "$BAT_DIR/charge_behaviour")" "battery-idle AC known-off: display unchanged (no apply)"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "auto" ]; then
    ok
else
    fail "battery-idle AC known-off: truth sidecar expected 'auto' (unchanged), got '$truth_val'"
fi

# AC tri-state: battery-idle proceeds with caveat wording when AC unknown.
reset_bat
set_ac_unknown
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle AC unknown: rc0 proceeds"
assert_contains "AC presence unconfirmed" "$RUN_OUT" "battery-idle AC unknown: caveat wording"
assert_contains "not claiming AC bypass" "$RUN_OUT" "battery-idle AC unknown: no bypass claim wording"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "battery-idle AC unknown: no AC bypass claim"

# Eval AC matrix: only CROS_USBPD_CHARGER1 online (others absent).
reset_bat
rm -rf "$AC_DIR_FIX/AC"
mkdir -p "$AC_DIR_FIX/CROS_USBPD_CHARGER1"
printf '1\n' > "$AC_DIR_FIX/CROS_USBPD_CHARGER1/online"
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "eval only USBPD1 online cap>=pct: rc"
assert_contains "auto [inhibit-charge] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "eval only USBPD1 online: inhibit-charge applied"

# Eval AC matrix: earlier charger unreadable (chmod 000), USBPD1 = 1.
reset_bat
set_ac 0
chmod 000 "$AC_DIR_FIX/AC/online"
mkdir -p "$AC_DIR_FIX/CROS_USBPD_CHARGER1"
printf '1\n' > "$AC_DIR_FIX/CROS_USBPD_CHARGER1/online"
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
chmod 644 "$AC_DIR_FIX/AC/online"
assert_rc_eq 0 "$RUN_RC" "eval AC unreadable + USBPD1 online cap>=pct: rc"
assert_contains "auto [inhibit-charge] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "eval AC unreadable + USBPD1 online: inhibit-charge applied"

# Eval AC matrix: all AC absent, cap known -> auto + degraded AC reason.
reset_bat
set_ac_unknown
set_cap 95
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "eval AC absent cap>=pct: rc0 degraded success"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "eval AC absent: auto applied (unknown is not online)"
assert_contains "AC presence unknown" "$RUN_OUT" "eval AC absent: degraded reason surfaces AC unknown"
assert_contains "(degraded)" "$RUN_OUT" "eval AC absent: one-shot degraded warning"

# NEW-G: capacity missing (charge_behaviour present, ectool ok) ->
# rc0 degraded warning naming capacity unknown, evaluating as auto.
reset_bat
set_behaviour "[inhibit-charge] auto force-discharge"
unset_cap
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "eval capacity missing: rc0 degraded success"
assert_contains "capacity unknown" "$RUN_OUT" "eval capacity missing: degraded reason surfaces capacity unknown"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "eval capacity missing: auto applied"

# NEW-G failure path: log line still mentions cap=unknown.
reset_bat
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "eval absent BAT0 + ectool fail: rc"
assert_contains "cap=unknown" "$RUN_OUT" "eval failure path: mentions cap=unknown"
assert_contains "ac=online" "$RUN_OUT" "eval failure path: logs tri-state ac= value, not conflated online=0/1 (N3)"

# N3: AC-unknown failure logs ac=unknown (distinct from ac=off).
reset_bat
set_ac_unknown
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "eval AC unknown + no backend: rc"
assert_contains "ac=unknown" "$RUN_OUT" "eval failure path: ac=unknown tri-state"
assert_not_contains "online=0" "$RUN_OUT" "eval failure path: no conflated online=0"

# N3: AC-known-off failure logs ac=off.
reset_bat
set_ac 0
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_nonzero "$RUN_RC" "eval AC off + no backend: rc"
assert_contains "ac=off" "$RUN_OUT" "eval failure path: ac=off tri-state"

# Mixed degraded one-shot (B1): sysfs-only success (ectool fail) +
# capacity missing + all AC absent. The degraded warning must keep
# the ectool failure AND both eval suffixes (pre-fix the helper
# recomputed the failure reason and dropped the suffixes).
reset_bat
set_ac_unknown
set_behaviour "[inhibit-charge] auto force-discharge"
unset_cap
FAKE_ECTOOL_MODE=fail
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "eval mixed sysfs-only + capacity/AC unknown: rc0 degraded success"
assert_contains "ectool chargecontrol normal failed" "$RUN_OUT" "eval mixed sysfs-only: degraded reason names ectool failure"
assert_contains "capacity unknown" "$RUN_OUT" "eval mixed sysfs-only: degraded reason surfaces capacity unknown"
assert_contains "AC presence unknown" "$RUN_OUT" "eval mixed sysfs-only: degraded reason surfaces AC presence unknown"

# Mixed degraded one-shot (B1): ectool-only success (sysfs absent) +
# capacity missing + all AC absent. The degraded warning must keep
# the sysfs-absent reason AND both eval suffixes.
reset_bat
set_ac_unknown
unset_cap
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "eval mixed ectool-only + capacity/AC unknown: rc0 degraded success"
assert_contains "sysfs absent" "$RUN_OUT" "eval mixed ectool-only: degraded reason names sysfs absent"
assert_contains "capacity unknown" "$RUN_OUT" "eval mixed ectool-only: degraded reason surfaces capacity unknown"
assert_contains "AC presence unknown" "$RUN_OUT" "eval mixed ectool-only: degraded reason surfaces AC presence unknown"

# Tier3 #1/#2/#3/#5: capacity garbage, AC garbage, ectool rc42/noise,
# AC-known-off above pct. Production truth pins: non-numeric/empty
# capacity is unknown (auto + degraded, never a bypass claim);
# numeric values outside 0–100 and embedded whitespace are unknown;
# surrounding whitespace is allowed. Garbage/empty/
# directory AC online is unknown; ectool rc42 is an ordinary ectool
# failure (reason names chargecontrol failed; the numeric rc is
# NOT surfaced -- neither the fake's `failure42` stderr marker nor
# any `rc=42`/`rc 42` form appears in output, pinned below);
# ectool rc0 with stderr noise still confirms (the
# chargecontrol probe redirects ectool output to /dev/null).
for cap_garbage in abc "" -1; do
    reset_bat
    set_behaviour "[inhibit-charge] auto force-discharge"
    printf '%s\n' "$cap_garbage" > "$BAT_DIR/capacity"
    FAKE_ECTOOL_MODE=ok
    run_control battery-eval 85
    cap_label="capacity garbage '${cap_garbage:-empty}'"
    assert_rc_eq 0 "$RUN_RC" "$cap_label: eval rc0 degraded success"
    assert_contains "capacity unknown" "$RUN_OUT" "$cap_label: degraded reason surfaces capacity unknown"
    assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "$cap_label: evaluates as auto (no bypass)"
done

# Capacity garbage with both backends failing: honest failure, no
# bypass claim, failure log reports cap=unknown.
reset_bat
set_behaviour "[inhibit-charge] auto force-discharge"
printf 'abc\n' > "$BAT_DIR/capacity"
printf 'cache-fail\n' > "$FAKE_SUDO_TEE_MODE_FILE"
FAKE_ECTOOL_MODE=fail
run_control battery-limit 85
assert_rc_nonzero "$RUN_RC" "capacity garbage + both backends fail: battery-limit rc nonzero"
assert_contains "cap=unknown" "$RUN_OUT" "capacity garbage + both backends fail: failure log cap=unknown"
assert_not_contains "Battery limit set to" "$RUN_OUT" "capacity garbage + both backends fail: no limit success claim"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "capacity garbage + both backends fail: no AC bypass claim"

# Values outside 0–100 and embedded whitespace are unknown.
for cap_invalid in 105 '9 5'; do
    reset_bat
    printf '%s\n' "$cap_invalid" > "$BAT_DIR/capacity"
    set_behaviour "[inhibit-charge] auto force-discharge"
    FAKE_ECTOOL_MODE=ok
    run_control battery-eval 85
    assert_rc_eq 0 "$RUN_RC" "invalid capacity returns degraded success"
    assert_contains "capacity unknown" "$RUN_OUT" "invalid capacity reported unknown"
    assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "invalid capacity requests auto"
done

# #2 AC online garbage: unknown tri-state, eval falls back to auto
# with AC-presence-unknown degraded reason (never online/bypass).
reset_bat
printf 'abc\n' > "$AC_DIR_FIX/AC/online"
set_cap 95
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "AC online garbage abc: eval rc0 degraded success"
assert_contains "AC presence unknown" "$RUN_OUT" "AC online garbage abc: degraded reason surfaces AC unknown"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "AC online garbage abc: auto applied (unknown is not online)"

# #2 AC online empty: same unknown semantics; battery-idle proceeds
# with the unconfirmed caveat and no AC bypass claim.
reset_bat
printf '\n' > "$AC_DIR_FIX/AC/online"
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "AC online empty: battery-idle rc0 proceeds (unknown)"
assert_contains "AC presence unconfirmed" "$RUN_OUT" "AC online empty: caveat wording (no bypass claim)"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "AC online empty: no AC bypass claim"

# #2 AC online is a directory: not a regular file, so unknown; eval
# applies auto with the AC-unknown degraded reason and does not hang.
reset_bat
rm -f "$AC_DIR_FIX/AC/online"
mkdir "$AC_DIR_FIX/AC/online"
set_cap 95
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=ok
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "AC online directory: eval rc0 degraded success"
assert_contains "AC presence unknown" "$RUN_OUT" "AC online directory: degraded reason surfaces AC unknown"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "AC online directory: auto applied"
rmdir "$AC_DIR_FIX/AC/online"

# #3 ectool rc 42: ordinary ectool failure. Sysfs-only success is
# degraded rc0 naming the chargecontrol failure; with no sysfs it
# is an honest nonzero failure with no success/bypass claim.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=fail42
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "ectool rc42 + sysfs ok: degraded rc0"
assert_contains "ectool chargecontrol normal failed" "$RUN_OUT" "ectool rc42 + sysfs ok: degraded reason names ectool failure"
assert_not_contains "failure42" "$RUN_OUT" "ectool rc42 + sysfs ok: numeric rc not surfaced (no failure42 marker)"
assert_not_contains "rc=42" "$RUN_OUT" "ectool rc42 + sysfs ok: numeric rc not surfaced (no rc=42 form)"
assert_not_contains "rc 42" "$RUN_OUT" "ectool rc42 + sysfs ok: numeric rc not surfaced (no 'rc 42' form)"

reset_bat
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail42
run_control battery-limit 85
assert_rc_nonzero "$RUN_RC" "ectool rc42 + no sysfs: battery-limit nonzero (honest failure)"
assert_contains "no backend confirmed" "$RUN_OUT" "ectool rc42 + no sysfs: distinct no-backend reason"
assert_not_contains "Battery limit set to" "$RUN_OUT" "ectool rc42 + no sysfs: no success claim"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "ectool rc42 + no sysfs: no AC bypass claim"
assert_not_contains "failure42" "$RUN_OUT" "ectool rc42 + no sysfs: numeric rc not surfaced (no failure42 marker)"
assert_not_contains "rc=42" "$RUN_OUT" "ectool rc42 + no sysfs: numeric rc not surfaced (no rc=42 form)"
assert_not_contains "rc 42" "$RUN_OUT" "ectool rc42 + no sysfs: numeric rc not surfaced (no 'rc 42' form)"

# #3 ectool rc0 with stderr noise: the chargecontrol probe confirms
# (rc0) and its stderr is redirected away (noise marker absent);
# a direct fan call is not redirected, so the same noise passes
# through while the success claim still prints (pinned actual).
reset_bat
FAKE_ECTOOL_MODE=ok-noisy
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "ectool rc0 noisy + sysfs absent: degraded rc0 via ectool"
assert_contains "confirmed by ectool(rc0, no readback)" "$RUN_OUT" "ectool rc0 noisy: ectool confirmation wording"
assert_not_contains "ECTOOL-NOISE-MARKER" "$RUN_OUT" "ectool rc0 noisy: probe stderr redirected (noise absent from eval output)"

reset_bat
FAKE_ECTOOL_MODE=ok-noisy
run_control fan-silent
assert_rc_eq 0 "$RUN_RC" "ectool rc0 noisy fan-silent: rc0"
assert_contains "Fan set to 0% duty" "$RUN_OUT" "ectool rc0 noisy fan-silent: success claim"
assert_contains "ECTOOL-NOISE-MARKER" "$RUN_OUT" "ectool rc0 noisy fan-silent: ectool stderr passes through (direct call not redirected, pinned distinction from probe)"
assert_contains "fanduty 0" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "ectool rc0 noisy fan-silent: fanduty 0 argv"

# Negative ectool argv (Tier2): the fake validates subcommands
# against those production actually uses; unknown verbs rc 1.
reset_bat
FAKE_ECTOOL_MODE=ok
RUN_RC=0
neg_out="$("$STUB_BIN/ectool" frobnicate-chargecontrol 2>&1)" || RUN_RC=$?
assert_rc_eq 1 "$RUN_RC" "fake ectool unknown subcommand: rc1"
assert_contains "unknown command" "$neg_out" "fake ectool unknown subcommand: diagnostic"
RUN_RC=0
neg_out="$("$STUB_BIN/ectool" chargecontrol sideways 2>&1)" || RUN_RC=$?
assert_rc_eq 1 "$RUN_RC" "fake ectool unknown chargecontrol state: rc1"
assert_contains "unknown chargecontrol state" "$neg_out" "fake ectool unknown chargecontrol state: diagnostic"

# #5 AC known-off above pct (eval/limit): want is auto (charging),
# never inhibit/bypass wording, even though cap >= pct.
reset_bat
set_ac 0
set_cap 95
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "AC known-off cap>=pct: battery-limit rc0"
assert_contains "requested auto confirmed by sysfs(write+readback)+ectool(rc0, no readback); inhibit-charge engages at >=85% on AC" "$RUN_OUT" "AC known-off cap>=pct: auto wording (no bypass claim)"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "AC known-off cap>=pct: no AC bypass claim"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour")" "AC known-off cap>=pct: auto applied"
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "AC known-off cap>=pct: battery-eval rc0"
assert_not_contains "(AC bypass active)" "$RUN_OUT" "AC known-off cap>=pct eval: no AC bypass claim"

# m5: a sleeping ectool is bounded by timeout(1) (seam-shortened to 1s):
# sysfs confirms, ectool times out -> degraded rc0 naming the ectool
# failure, completing promptly instead of after the 5s fake delay.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
export FAKE_ECTOOL_DELAY=5
export C640_ECTOOL_TIMEOUT_S=1
eval_t0="$(date +%s)"
run_control battery-eval 85
eval_elapsed=$(($(date +%s) - eval_t0))
export FAKE_ECTOOL_DELAY=0
unset C640_ECTOOL_TIMEOUT_S
assert_rc_eq 0 "$RUN_RC" "sleeping ectool + sysfs ok: degraded rc0 (timeout = ectool failure, m5)"
assert_contains "ectool chargecontrol normal failed" "$RUN_OUT" "sleeping ectool: degraded reason names timed-out ectool (m5)"
if [ "$eval_elapsed" -le 4 ]; then
    ok
else
    fail "sleeping ectool: eval must complete bounded (took ${eval_elapsed}s)"
fi

# NEW-B: a running daemon will undo one-shot battery-full/idle.
reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=ok
reset_systemctl 1
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full with active daemon: rc"
assert_contains "will re-apply its captured limit within one interval" "$RUN_OUT" "battery-full with active daemon: re-apply warning"
assert_contains "stop the service" "$RUN_OUT" "battery-full with active daemon: stop-service hint"
assert_contains "FIRST" "$RUN_OUT" "battery-full with active daemon: stop-first ordering"
assert_contains "then re-run this command" "$RUN_OUT" "battery-full with active daemon: re-run after stop"
assert_contains "ExecStop" "$RUN_OUT" "battery-full with active daemon: stop restore warning"
assert_contains "best-effort auto restoration" "$RUN_OUT" "battery-full with active daemon: stop restoration is best-effort"
assert_contains "successful stop does not confirm auto" "$RUN_OUT" "battery-full with active daemon: stop success does not confirm auto"

reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full with inactive daemon: rc"
assert_not_contains "will re-apply its captured limit" "$RUN_OUT" "battery-full with inactive daemon: no re-apply warning"

reset_bat
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 1
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle with active daemon: rc"
assert_contains "will re-apply its captured limit within one interval" "$RUN_OUT" "battery-idle with active daemon: re-apply warning"
assert_contains "stop the service" "$RUN_OUT" "battery-idle with active daemon: stop-service hint"
assert_contains "FIRST" "$RUN_OUT" "battery-idle with active daemon: stop-first ordering"
assert_contains "then re-run this command" "$RUN_OUT" "battery-idle with active daemon: re-run after stop"
assert_contains "ExecStop" "$RUN_OUT" "battery-idle with active daemon: stop restore warning"
assert_contains "best-effort auto restoration" "$RUN_OUT" "battery-idle with active daemon: stop restoration is best-effort"
assert_contains "successful stop does not confirm auto" "$RUN_OUT" "battery-idle with active daemon: stop success does not confirm auto"
assert_contains "may undo battery-idle" "$RUN_OUT" "battery-idle with active daemon: stop may undo idle"

reset_bat
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle with inactive daemon: rc"
assert_not_contains "will re-apply its captured limit" "$RUN_OUT" "battery-idle with inactive daemon: no re-apply warning"

# N5: an activating daemon counts as will-reapply (it is about to
# enforce its captured limit); deactivating does not. The fake reports
# ActiveState via show and is-active rc3 for both transitional states.
reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
touch "$FAKE_SYSTEMCTL_STATE_DIR/activating"
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full with activating daemon: rc"
assert_contains "will re-apply its captured limit within one interval" "$RUN_OUT" "battery-full with activating daemon: re-apply warning (N5)"
run_control battery-eval 85
assert_rc_eq 0 "$RUN_RC" "battery-eval with activating daemon: rc"
assert_contains "still enforces the startup-captured limit" "$RUN_OUT" "battery-eval with activating daemon: guidance (N5)"

reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=ok
reset_systemctl 0
touch "$FAKE_SYSTEMCTL_STATE_DIR/deactivating"
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full with deactivating daemon: rc"
assert_not_contains "will re-apply its captured limit" "$RUN_OUT" "battery-full with deactivating daemon: no re-apply warning (N5)"
run_control battery-limit 85
assert_rc_eq 0 "$RUN_RC" "battery-limit with deactivating daemon: rc"
assert_not_contains "still enforces the startup-captured limit" "$RUN_OUT" "battery-limit with deactivating daemon: no stale-limit warning (N5)"

# NEW-I: dispatch arity (no-arg commands reject $2, one-arg reject $3+).
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-limit 85 EXTRA
assert_rc_eq 1 "$RUN_RC" "battery-limit extra arg: rc1"
assert_contains "takes at most one argument" "$RUN_OUT" "battery-limit extra arg: arity error"
assert_not_contains "Battery limit set to" "$RUN_OUT" "battery-limit extra arg: no apply/success claim"
run_control battery-eval 85 EXTRA
assert_rc_eq 1 "$RUN_RC" "battery-eval extra arg: rc1"
assert_not_contains "Battery charge state" "$RUN_OUT" "battery-eval extra arg: no apply claim"
run_control battery-full EXTRA
assert_rc_eq 1 "$RUN_RC" "battery-full extra arg: rc1"
assert_contains "takes no arguments" "$RUN_OUT" "battery-full extra arg: arity error"
assert_not_contains "restored to 100% standard mode (requested" "$RUN_OUT" "battery-full extra arg: no success claim"
assert_contains "[auto] inhibit-charge" "$(cat "$BAT_DIR/charge_behaviour")" "battery-full extra arg: display unchanged (no apply)"
run_control status EXTRA
assert_rc_eq 1 "$RUN_RC" "status extra arg: rc1"
run_control kblight 50 EXTRA
assert_rc_eq 1 "$RUN_RC" "kblight extra arg: rc1"
run_control help EXTRA
assert_rc_eq 1 "$RUN_RC" "help extra arg: rc1"

# NEW-I: help documents the fan-speed and kblight defaults.
reset_bat
run_control help
assert_rc_eq 0 "$RUN_RC" "help: rc0"
assert_contains "default: 3000" "$RUN_OUT" "help: fan-speed default documented"
assert_contains "default: 50%" "$RUN_OUT" "help: kblight default documented"
assert_contains "Pause battery charging (requires AC power connected)" "$RUN_OUT" "help: battery-idle AC requirement documented"

# Ectool argv: battery-idle/full reach ectool with the right state.
reset_bat
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
run_control battery-idle
assert_rc_eq 0 "$RUN_RC" "battery-idle ectool argv: rc"
assert_contains "chargecontrol idle" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "battery-idle ectool argv: chargecontrol idle invoked"

reset_bat
set_behaviour "[inhibit-charge] auto"
FAKE_ECTOOL_MODE=ok
run_control battery-full
assert_rc_eq 0 "$RUN_RC" "battery-full ectool argv: rc"
assert_contains "chargecontrol normal" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "battery-full ectool argv: chargecontrol normal invoked"

# ---------------------------------------------------------------------------
# 3. Fan / keyboard-backlight honesty (E2)
# ---------------------------------------------------------------------------

reset_bat
C640_ECTOOL_BIN="$SANDBOX/nope/ectool"
run_control fan-silent
assert_rc_nonzero "$RUN_RC" "fan-silent missing ectool: rc"
assert_not_contains "Fan set to 0% duty" "$RUN_OUT" "fan-silent missing ectool: no success claim"

reset_bat
FAKE_ECTOOL_MODE=fail
run_control fan-silent
assert_rc_nonzero "$RUN_RC" "fan-silent ectool fail: rc"
assert_not_contains "Fan set to 0% duty" "$RUN_OUT" "fan-silent ectool fail: no success claim"

reset_bat
FAKE_ECTOOL_MODE=ok
run_control fan-silent
assert_rc_eq 0 "$RUN_RC" "fan-silent ectool ok: rc"
assert_contains "Fan set to 0% duty" "$RUN_OUT" "fan-silent ectool ok: success claim"
assert_contains "fanduty 0" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "fan-silent ectool ok: fanduty 0 argv"

reset_bat
C640_ECTOOL_BIN="$SANDBOX/nope/ectool"
run_control fan-auto
assert_rc_nonzero "$RUN_RC" "fan-auto missing ectool: rc"
assert_contains "Automatic fan control not restored: ectool not found." "$RUN_OUT" "fan-auto missing ectool: exact diagnostic"
assert_not_contains "Automatic EC fan control restored" "$RUN_OUT" "fan-auto missing ectool: no success claim"

reset_bat
FAKE_ECTOOL_MODE=fail
run_control fan-auto
assert_rc_eq 1 "$RUN_RC" "fan-auto ectool fail: rc1"
assert_contains "Automatic fan control not restored: ectool autofanctrl failed" "$RUN_OUT" "fan-auto ectool fail: error text"
assert_not_contains "Automatic EC fan control restored." "$RUN_OUT" "fan-auto ectool fail: no success claim"
assert_contains "autofanctrl" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "fan-auto ectool fail: autofanctrl argv attempted"

reset_bat
FAKE_ECTOOL_MODE=fail
run_control fan-speed 3000
assert_rc_nonzero "$RUN_RC" "fan-speed ectool fail: rc"
assert_not_contains "Fan target speed set to" "$RUN_OUT" "fan-speed ectool fail: no success claim"

reset_bat
FAKE_ECTOOL_MODE=ok
run_control fan-speed 3000
assert_rc_eq 0 "$RUN_RC" "fan-speed ectool ok: rc"
assert_contains "Fan target speed set to 3000 RPM." "$RUN_OUT" "fan-speed ectool ok: success text"

reset_bat
run_control fan-speed 0
assert_rc_nonzero "$RUN_RC" "fan-speed 0 rejected"

reset_bat
C640_ECTOOL_BIN="$SANDBOX/nope/ectool"
run_control kblight 50
assert_rc_nonzero "$RUN_RC" "kblight missing ectool + no sysfs: rc"
assert_not_contains "Keyboard backlight set to" "$RUN_OUT" "kblight missing ectool: no success claim"

reset_bat
FAKE_ECTOOL_MODE=fail
run_control kblight 50
assert_rc_nonzero "$RUN_RC" "kblight ectool fail: rc"

reset_bat
FAKE_ECTOOL_MODE=ok
run_control kblight 50
assert_rc_eq 0 "$RUN_RC" "kblight ectool ok: rc"
assert_contains "via ectool" "$RUN_OUT" "kblight ectool ok: success claim"
assert_contains "pwmsetkblight 50" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "kblight ectool ok: pwmsetkblight 50 argv"

reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '0\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '255\n' > "$KBLIGHT_DIR_FIX/max_brightness"
run_control kblight 50
assert_rc_eq 0 "$RUN_RC" "kblight sysfs: rc"
assert_contains "Keyboard backlight set to 50% (127/255)" "$RUN_OUT" "kblight sysfs: success claim with readback value"
if [ "$(cat "$KBLIGHT_DIR_FIX/brightness")" = "127" ]; then
    ok
else
    fail "kblight sysfs: brightness file expected 127, got '$(cat "$KBLIGHT_DIR_FIX/brightness")'"
fi

reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '0\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '255\n' > "$KBLIGHT_DIR_FIX/max_brightness"
run_control kblight 0
assert_rc_eq 0 "$RUN_RC" "kblight 0 sysfs accepted (CI regression)"

reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '0\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '255\n' > "$KBLIGHT_DIR_FIX/max_brightness"
chmod 444 "$KBLIGHT_DIR_FIX/brightness"
FAKE_SUDO_TEE_FAIL=1
run_control kblight 50
assert_rc_nonzero "$RUN_RC" "kblight sysfs write fail: rc"
assert_not_contains "Keyboard backlight set to" "$RUN_OUT" "kblight sysfs write fail: no success claim"

# kblight sysfs write through fake sudo tee (ok): brightness is
# chmod 444 so the control must go through sudo tee; 50% of 255
# is 127 and the readback must confirm it.
reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '0\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '255\n' > "$KBLIGHT_DIR_FIX/max_brightness"
chmod 444 "$KBLIGHT_DIR_FIX/brightness"
FAKE_SUDO_TEE_MODE=ok
run_control kblight 50
assert_rc_eq 0 "$RUN_RC" "kblight sudo-tee ok: rc"
assert_contains "Keyboard backlight set to 50% (127/255)" "$RUN_OUT" "kblight sudo-tee ok: success claim with readback value"
if [ "$(cat "$KBLIGHT_DIR_FIX/brightness")" = "127" ]; then
    ok
else
    fail "kblight sudo-tee ok: brightness file expected 127, got '$(cat "$KBLIGHT_DIR_FIX/brightness")'"
fi

# kblight sudo-tee silent-ignore: tee exits 0 but writes nothing,
# so the readback (0) differs from the written value (127).
reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '0\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '255\n' > "$KBLIGHT_DIR_FIX/max_brightness"
chmod 444 "$KBLIGHT_DIR_FIX/brightness"
FAKE_SUDO_TEE_MODE=silent-ignore
run_control kblight 50
assert_rc_eq 1 "$RUN_RC" "kblight sudo-tee silent-ignore: rc1 readback mismatch"
assert_contains "not confirmed: sysfs readback '0' != '127'" "$RUN_OUT" "kblight sudo-tee silent-ignore: readback error"
assert_not_contains "Keyboard backlight set to" "$RUN_OUT" "kblight sudo-tee silent-ignore: no success claim"
if [ "$(cat "$KBLIGHT_DIR_FIX/brightness")" = "0" ]; then
    ok
else
    fail "kblight sudo-tee silent-ignore: brightness file expected 0 (unchanged), got '$(cat "$KBLIGHT_DIR_FIX/brightness")'"
fi

reset_bat
run_control kblight 101
assert_rc_nonzero "$RUN_RC" "kblight 101 rejected"

# ---------------------------------------------------------------------------
# 4. Daemon behavior: immediate eval, rate-limited errors, TERM trap (E1/E5)
# ---------------------------------------------------------------------------

# daemon 85, cap 87, AC on -> inhibit-charge while running; TERM -> auto, rc 0
reset_bat
set_cap 87
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
start_daemon 85 1 "$SANDBOX/daemon-a.out"
wait_for_grep "auto [inhibit-charge] force-discharge" "$BAT_DIR/charge_behaviour" 10 || fail "timeout waiting for daemon 85 inhibit-charge application"
assert_contains "auto [inhibit-charge] force-discharge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "daemon 85 cap87: inhibit-charge applied while running"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "daemon 85: TERM trap exits 0"
assert_contains "[auto] inhibit-charge force-discharge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "daemon 85: TERM trap restored auto"

# daemon 90, cap 87 -> auto (below the higher limit)
reset_bat
set_cap 87
set_behaviour "[inhibit-charge] auto force-discharge"
FAKE_ECTOOL_MODE=fail
start_daemon 90 1 "$SANDBOX/daemon-b.out"
wait_for_grep "inhibit-charge [auto] force-discharge" "$BAT_DIR/charge_behaviour" 10 || fail "timeout waiting for daemon 90 auto application"
assert_contains "inhibit-charge [auto] force-discharge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "daemon 90 cap87: auto applied while running"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "daemon 90: TERM trap exits 0"

# failing backends: daemon stays alive, failure logged rate-limited,
# missing-ectool warning emitted once per missing episode (the probe
# is re-evaluated every iteration since Stage5, but must not re-warn)
reset_bat
rm -rf "$BAT_DIR"
C640_ECTOOL_BIN="$SANDBOX/nope/ectool"
start_daemon 85 1 "$SANDBOX/daemon-c.out"
wait_for_grep "Battery charge control failing" "$SANDBOX/daemon-c.out" 10 || fail "timeout waiting for failing-daemon failure line"
if kill -0 "$DAEMON_PID" 2> /dev/null; then
    ok
else
    fail "failing daemon: process should still be alive once failing iterations begin"
fi
fail_lines="$(grep -c 'Battery charge control failing' "$SANDBOX/daemon-c.out" 2> /dev/null || true)"
if [ "${fail_lines:-0}" -ge 1 ] && [ "${fail_lines:-0}" -le 2 ]; then
    ok
else
    fail "failing daemon: expected 1-2 rate-limited failure lines, got '${fail_lines:-0}'"
fi
warn_lines="$(grep -c 'ectool binary not found' "$SANDBOX/daemon-c.out" 2> /dev/null || true)"
assert_eq 1 "${warn_lines:-0}" "failing daemon: missing-ectool warning emitted exactly once per missing episode"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "failing daemon: TERM trap exits 0 despite backend failure"

# degraded success (sysfs confirms, ectool fails): exactly one degraded
# line on entry; flipping ectool to ok mid-run logs exactly one recovery
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
printf 'fail\n' > "$FAKE_ECTOOL_MODE_FILE"
start_daemon 85 1 "$SANDBOX/daemon-degraded.out"
wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-degraded.out" 10 || fail "timeout waiting for degraded-daemon degraded line"
wait_for_grep "chargecontrol normal" "$FAKE_ECTOOL_LOG" 10 3 || fail "timeout waiting for degraded-daemon 3 ectool iterations"
degraded_lines="$(grep -c 'Battery charge control degraded' "$SANDBOX/daemon-degraded.out" 2> /dev/null || true)"
assert_eq 1 "${degraded_lines:-0}" "degraded daemon: exactly 1 degraded line over >=3 iterations"
assert_contains "ectool chargecontrol normal failed" "$(cat "$SANDBOX/daemon-degraded.out" 2> /dev/null || true)" "degraded daemon: degraded reason names the failing backend"
printf 'ok\n' > "$FAKE_ECTOOL_MODE_FILE"
ectool_calls_before="$(grep -c -F 'chargecontrol normal' "$FAKE_ECTOOL_LOG" 2> /dev/null || true)"
wait_for_grep "fully confirmed again" "$SANDBOX/daemon-degraded.out" 10 || fail "timeout waiting for degraded-daemon recovery line"
wait_for_grep "chargecontrol normal" "$FAKE_ECTOOL_LOG" 10 $((${ectool_calls_before:-0} + 2)) || fail "timeout waiting for degraded-daemon post-recovery ectool iterations"
recovery_lines="$(grep -c 'fully confirmed again' "$SANDBOX/daemon-degraded.out" 2> /dev/null || true)"
assert_eq 1 "${recovery_lines:-0}" "degraded daemon: exactly 1 recovery line after ectool recovers"
degraded_lines="$(grep -c 'Battery charge control degraded' "$SANDBOX/daemon-degraded.out" 2> /dev/null || true)"
assert_eq 1 "${degraded_lines:-0}" "degraded daemon: still exactly 1 degraded line after recovery"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "degraded daemon: TERM trap exits 0"

# interruptible sleep: TERM during a 30s interval exits promptly
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
start_daemon 85 30 "$SANDBOX/daemon-d.out"
# Immediate-eval pin: the first evaluation must land well before
# the first 30s sleep elapses (ectool log within ~2s of start).
if wait_for_grep "chargecontrol normal" "$FAKE_ECTOOL_LOG" 2; then
    ok
else
    fail "daemon 30s interval: first eval applied immediately (before first sleep)"
fi
t0="$(date +%s)"
stop_daemon
elapsed=$(($(date +%s) - t0))
assert_rc_eq 0 "$RUN_RC" "daemon 30s interval: TERM exits 0"
if [ "$elapsed" -le 5 ]; then
    ok
else
    fail "daemon 30s interval: TERM took ${elapsed}s (trap deferred behind foreground sleep?)"
fi

# interval seam validation: invalid values fall back to 30s (checked via
# the startup log line); the 3600 boundary itself is accepted
for bad_interval in 0 -1 abc 999999999999999999999 3601; do
    reset_bat
    set_cap 50
    set_behaviour "[auto] inhibit-charge"
    FAKE_ECTOOL_MODE=ok
    start_daemon 85 "$bad_interval" "$SANDBOX/daemon-interval.out"
    wait_for_grep "interval: 30s" "$SANDBOX/daemon-interval.out" 10 || fail "timeout waiting for daemon interval fallback log (bad_interval=$bad_interval)"
    stop_daemon
    assert_contains "interval: 30s" "$(cat "$SANDBOX/daemon-interval.out" 2> /dev/null || true)" "daemon interval '$bad_interval' rejected -> default 30s"
done

reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
start_daemon 85 3600 "$SANDBOX/daemon-interval-ok.out"
wait_for_grep "interval: 3600s" "$SANDBOX/daemon-interval-ok.out" 10 || fail "timeout waiting for daemon interval 3600s log"
stop_daemon
assert_contains "interval: 3600s" "$(cat "$SANDBOX/daemon-interval-ok.out" 2> /dev/null || true)" "daemon interval 3600 accepted"

# RuntimeDirectory publication: execute a path-substituted source copy so
# the real daemon code runs without touching /run. The copy retains the
# fixed-directory equality guard, substituted to this isolated fixture.
DAEMON_RUNTIME_REPO="$SANDBOX/runtime-repo"
DAEMON_RUNTIME_COPY="$DAEMON_RUNTIME_REPO/scripts/c640-ec-control.sh"
DAEMON_RUNTIME_DIR="$SANDBOX/daemon-runtime"
mkdir -p "$DAEMON_RUNTIME_REPO/scripts" "$DAEMON_RUNTIME_DIR"
ln -s "$REPO_ROOT/lib" "$DAEMON_RUNTIME_REPO/lib"
sed \
    -e "s|/run/c640-battery-limit|${DAEMON_RUNTIME_DIR}|g" \
    -e "s|/usr/local/lib/c640-ec|${DAEMON_RUNTIME_REPO}/lib|g" \
    "$REPO_ROOT/scripts/c640-ec-control.sh" > "$DAEMON_RUNTIME_COPY"
assert_not_contains "/run/c640-battery-limit" "$(cat "$DAEMON_RUNTIME_COPY")" "daemon runtime copy: no host runtime path remains"
assert_not_contains "/usr/local/lib/c640-ec" "$(cat "$DAEMON_RUNTIME_COPY")" "daemon runtime copy: no host library fallback remains"
if bash -n "$DAEMON_RUNTIME_COPY" 2> "$SANDBOX/daemon-runtime-syntax.err"; then
    ok
else
    fail "daemon runtime copy syntax check: $(cat "$SANDBOX/daemon-runtime-syntax.err" 2> /dev/null || true)"
fi

start_runtime_copy_daemon() {
    # $1=RUNTIME_DIRECTORY value $2=limit $3=output file $4=interval (default 30)
    DAEMON_PID=""
    (
        export PATH="$STUB_BIN:$PATH"
        export C640_BAT0_DIR="$BAT_DIR"
        export C640_AC_DIR="$AC_DIR_FIX"
        export C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        export C640_ECTOOL_BIN="$STUB_BIN/ectool"
        export C640_ALLOW_SEAMS=1
        export C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
        export C640_DAEMON_INTERVAL_S="${4:-30}"
        export RUNTIME_DIRECTORY="$1"
        if [ "$#" -ge 5 ]; then
            export INVOCATION_ID="$5"
        else
            export INVOCATION_ID=00000000000000000000000000000002
        fi
        exec bash "$DAEMON_RUNTIME_COPY" battery-daemon "$2"
    ) > "$3" 2>&1 &
    DAEMON_PID=$!
}

reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
start_runtime_copy_daemon "$DAEMON_RUNTIME_DIR" 085 "$SANDBOX/daemon-runtime-publish.out"
if wait_for_grep "00000000000000000000000000000002" "$DAEMON_RUNTIME_DIR/invocation" 10; then
    ok
else
    fail "daemon runtime publish: normalized 085 snapshot appears in isolated runtime directory"
fi
assert_eq 85 "$(cat "$DAEMON_RUNTIME_DIR/limit" 2> /dev/null || true)" "daemon runtime publish: writes normalized 85"
if grep -Eq '^[0-9a-f]{32}$' "$DAEMON_RUNTIME_DIR/invocation"; then
    ok
else
    fail "daemon runtime publish: writes a 32-character lowercase hexadecimal invocation ID"
fi
if [ "$(cat "$DAEMON_RUNTIME_DIR/invocation" 2> /dev/null || true)" != "00000000000000000000000000000000" ]; then
    ok
else
    fail "daemon runtime publish: invocation ID is nonzero"
fi
stop_daemon
assert_rc_eq 0 "$RUN_RC" "daemon runtime publish: TERM exits 0"

printf 'sentinel\n' > "$DAEMON_RUNTIME_DIR/limit"
: > "$FAKE_ECTOOL_LOG"
start_runtime_copy_daemon "$SANDBOX/not-the-runtime-directory" 90 "$SANDBOX/daemon-runtime-mismatch.out"
if wait_for_grep "chargecontrol normal" "$FAKE_ECTOOL_LOG" 10; then
    ok
else
    fail "daemon runtime mismatch: first evaluation runs with isolated ectool stub"
fi
assert_eq sentinel "$(cat "$DAEMON_RUNTIME_DIR/limit" 2> /dev/null || true)" "daemon runtime publish: refuses mismatched RUNTIME_DIRECTORY"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "daemon runtime mismatch: TERM exits 0"

# m3: transient publication failure (runtime dir unwritable) is retried
# at the top of the daemon loop and succeeds once writable again, with
# limit published atomically before the invocation commit marker and
# no temp leftovers either way.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
rm -f "$DAEMON_RUNTIME_DIR/limit" "$DAEMON_RUNTIME_DIR/invocation"
chmod 500 "$DAEMON_RUNTIME_DIR"
start_runtime_copy_daemon "$DAEMON_RUNTIME_DIR" 85 "$SANDBOX/daemon-runtime-retry.out" 1
if wait_for_grep "retry publication" "$SANDBOX/daemon-runtime-retry.out" 10; then
    ok
else
    fail "daemon runtime retry: initial publication failure warned (unwritable runtime dir)"
fi
if [ ! -e "$DAEMON_RUNTIME_DIR/invocation" ]; then
    ok
else
    fail "daemon runtime retry: invocation must not appear before publication succeeds"
fi
chmod 700 "$DAEMON_RUNTIME_DIR"
if wait_for_grep "00000000000000000000000000000002" "$DAEMON_RUNTIME_DIR/invocation" 10; then
    ok
else
    fail "daemon runtime retry: publication succeeds on a later loop iteration once writable (m3)"
fi
assert_eq 85 "$(cat "$DAEMON_RUNTIME_DIR/limit" 2> /dev/null || true)" "daemon runtime retry: limit published atomically before invocation"
runtime_tmp_leftovers="$(find "$DAEMON_RUNTIME_DIR" -maxdepth 1 \( -name '.limit.*' -o -name '.invocation.*' \) -print 2> /dev/null || true)"
if [ -z "$runtime_tmp_leftovers" ]; then
    ok
else
    fail "daemon runtime retry: no publication temp leftovers (found: $runtime_tmp_leftovers)"
fi
stop_daemon
assert_rc_eq 0 "$RUN_RC" "daemon runtime retry: TERM exits 0"
chmod 700 "$DAEMON_RUNTIME_DIR"

# m3: a missing/invalid INVOCATION_ID publishes limit first, never the
# invocation marker, warns about retrying, and the daemon keeps running.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
rm -f "$DAEMON_RUNTIME_DIR/limit" "$DAEMON_RUNTIME_DIR/invocation"
start_runtime_copy_daemon "$DAEMON_RUNTIME_DIR" 85 "$SANDBOX/daemon-runtime-noid.out" 1 ""
if wait_for_grep "INVOCATION_ID is missing or invalid" "$SANDBOX/daemon-runtime-noid.out" 10; then
    ok
else
    fail "daemon runtime invalid-ID: retry warning appears"
fi
assert_eq 85 "$(cat "$DAEMON_RUNTIME_DIR/limit" 2> /dev/null || true)" "daemon runtime invalid-ID: limit published before invocation step"
if [ ! -e "$DAEMON_RUNTIME_DIR/invocation" ]; then
    ok
else
    fail "daemon runtime invalid-ID: invocation must not be published"
fi
stop_daemon
assert_rc_eq 0 "$RUN_RC" "daemon runtime invalid-ID: TERM exits 0"

# ---------------------------------------------------------------------------
# 4b. Stage5: daemon degraded reason/streak logging, ectool re-probe,
# trap hardening (SIGHUP, disarm, double-TERM), seam gate
# ---------------------------------------------------------------------------

# Reason change: sysfs-ok + ectool-fail is degraded R1 (ectool);
# flipping ectool ok + tee cache-fail is degraded R2 (sysfs
# write-failed) and must log a second degraded line; flipping both
# ok is FULL and logs exactly one fully-confirmed line.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
printf 'fail\n' > "$FAKE_ECTOOL_MODE_FILE"
start_daemon 85 1 "$SANDBOX/daemon-stage5-reason.out"
if wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-stage5-reason.out" 10; then
    ok
else
    fail "stage5 reason-change: first degraded line appears"
fi
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-reason.out" 2> /dev/null || true)"
assert_eq 1 "${degraded_count:-0}" "stage5 reason-change: degraded count 1 on ectool-fail entry"
assert_contains "ectool chargecontrol normal failed" "$(cat "$SANDBOX/daemon-stage5-reason.out" 2> /dev/null || true)" "stage5 reason-change: R1 names ectool failure"
printf 'ok\n' > "$SANDBOX/ectool-mode.reason-stage"
printf 'cache-fail\n' > "$SANDBOX/sudo-tee-mode.reason-stage"
mv "$SANDBOX/ectool-mode.reason-stage" "$FAKE_ECTOOL_MODE_FILE"
mv "$SANDBOX/sudo-tee-mode.reason-stage" "$FAKE_SUDO_TEE_MODE_FILE"
if wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-stage5-reason.out" 10 2; then
    ok
else
    fail "stage5 reason-change: second degraded line appears on reason change"
fi
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-reason.out" 2> /dev/null || true)"
assert_eq 2 "${degraded_count:-0}" "stage5 reason-change: degraded count 2 after reason change"
assert_contains "sysfs write/readback failed (write-failed)" "$(cat "$SANDBOX/daemon-stage5-reason.out" 2> /dev/null || true)" "stage5 reason-change: R2 names sysfs write-failed"
printf 'ok\n' > "$SANDBOX/sudo-tee-mode.reason-recover"
mv "$SANDBOX/sudo-tee-mode.reason-recover" "$FAKE_SUDO_TEE_MODE_FILE"
if wait_for_grep "fully confirmed again" "$SANDBOX/daemon-stage5-reason.out" 10; then
    ok
else
    fail "stage5 reason-change: fully-confirmed line after both backends ok"
fi
fully_count="$(grep -c -F 'fully confirmed again' "$SANDBOX/daemon-stage5-reason.out" 2> /dev/null || true)"
assert_eq 1 "${fully_count:-0}" "stage5 reason-change: exactly 1 fully-confirmed line"
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-reason.out" 2> /dev/null || true)"
assert_eq 2 "${degraded_count:-0}" "stage5 reason-change: degraded count still 2 after FULL recovery"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "stage5 reason-change: TERM exits 0"

# Flip suppression: ectool-only degraded (sysfs absent) -> failing
# (ectool fails) -> degraded with the SAME reason must not re-log
# the degraded line. Then an atomically staged BAT0 fixture (mv of
# a complete directory, so no intermediate differing degraded
# reason is ever visible) restores FULL confirmation.
reset_bat
rm -rf "$BAT_DIR"
printf 'ok\n' > "$FAKE_ECTOOL_MODE_FILE"
start_daemon 85 1 "$SANDBOX/daemon-stage5-flip.out"
if wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-stage5-flip.out" 10; then
    ok
else
    fail "stage5 flip-suppress: degraded line appears (ectool-only)"
fi
assert_contains "sysfs absent" "$(cat "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)" "stage5 flip-suppress: degraded reason names sysfs absent"
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)"
assert_eq 1 "${degraded_count:-0}" "stage5 flip-suppress: degraded count 1 on entry"
printf 'fail\n' > "$FAKE_ECTOOL_MODE_FILE"
if wait_for_grep "Battery charge control failing" "$SANDBOX/daemon-stage5-flip.out" 10; then
    ok
else
    fail "stage5 flip-suppress: failing line appears after ectool flip to fail"
fi
printf 'ok\n' > "$FAKE_ECTOOL_MODE_FILE"
ectool_calls_before="$(grep -c -F 'chargecontrol' "$FAKE_ECTOOL_LOG" 2> /dev/null || true)"
if wait_for_grep "chargecontrol" "$FAKE_ECTOOL_LOG" 10 $((${ectool_calls_before:-0} + 2)); then
    ok
else
    fail "stage5 flip-suppress: ectool re-evaluated at least twice after flip back"
fi
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)"
assert_eq 1 "${degraded_count:-0}" "stage5 flip-suppress: same-reason degraded return suppressed (count still 1)"
# m4: failing -> degraded (same reason) emits exactly one distinct
# transition line instead of the regular degraded line, without
# resetting the degraded streak.
transition_count="$(grep -c -F 'recovered from failing to degraded' "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)"
assert_eq 1 "${transition_count:-0}" "stage5 flip-suppress: exactly one failing->degraded transition line (m4)"
assert_contains "recovered from failing to degraded: sysfs: sysfs absent" "$(cat "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)" "stage5 flip-suppress: transition line names the reason (m4)"
failing_count="$(grep -c -F 'Battery charge control failing' "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)"
if [ "${failing_count:-0}" -ge 1 ] && [ "${failing_count:-0}" -le 2 ]; then
    ok
else
    fail "stage5 flip-suppress: failing count expected 1-2, got '${failing_count:-0}'"
fi
stage_bat="$SANDBOX/bat-stage5-flip"
mkdir -p "$stage_bat"
printf '50\n' > "$stage_bat/capacity"
printf '[auto] inhibit-charge\n' > "$stage_bat/charge_behaviour"
chmod 444 "$stage_bat/charge_behaviour"
printf 'auto\n' > "$stage_bat/charge_behaviour.truth"
mv "$stage_bat" "$BAT_DIR"
if wait_for_grep "fully confirmed again" "$SANDBOX/daemon-stage5-flip.out" 10; then
    ok
else
    fail "stage5 flip-suppress: fully-confirmed line after staged BAT0 appears"
fi
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)"
assert_eq 1 "${degraded_count:-0}" "stage5 flip-suppress: degraded count still 1 after FULL recovery"
transition_count="$(grep -c -F 'recovered from failing to degraded' "$SANDBOX/daemon-stage5-flip.out" 2> /dev/null || true)"
assert_eq 1 "${transition_count:-0}" "stage5 flip-suppress: transition line still exactly 1 after FULL recovery (m4)"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "stage5 flip-suppress: TERM exits 0"

# Stable degraded: the same reason re-logs at streak 10 (and only
# then). Interval 1s puts the 10th degraded iteration ~10s in;
# the wait deadline is 25s and the next re-log is ~10s later
# still, so stopping promptly after count 2 is deterministic.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
printf 'fail\n' > "$FAKE_ECTOOL_MODE_FILE"
start_daemon 85 1 "$SANDBOX/daemon-stage5-stable.out"
if wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-stage5-stable.out" 25 2; then
    ok
else
    fail "stage5 stable-degraded: second degraded line by streak 10"
fi
stop_daemon
assert_rc_eq 0 "$RUN_RC" "stage5 stable-degraded: TERM exits 0"
degraded_count="$(grep -c -F 'Battery charge control degraded' "$SANDBOX/daemon-stage5-stable.out" 2> /dev/null || true)"
assert_eq 2 "${degraded_count:-0}" "stage5 stable-degraded: exactly 2 degraded lines (entry + streak 10)"

# Every-10th failing re-log (C-13): both backends fail (sysfs
# absent + ectool rc fail) at a 1s interval. The transition line
# is failure #1; the next line is failure #10 (~10s in, deadline
# 25s), after which the daemon is stopped promptly so no third
# line (failure #20) can appear.
reset_bat
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail
start_daemon 85 1 "$SANDBOX/daemon-stage6-fail10.out"
if wait_for_grep "Battery charge control failing" "$SANDBOX/daemon-stage6-fail10.out" 25 2; then
    ok
else
    fail "stage6 fail10: second failing line by failure #10"
fi
second_failing_line="$(grep -F 'Battery charge control failing' "$SANDBOX/daemon-stage6-fail10.out" 2> /dev/null | sed -n '2p')"
assert_contains "failure #10" "$second_failing_line" "stage6 fail10: second failing line is failure #10"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "stage6 fail10: TERM exits 0"
failing_count="$(grep -c -F 'Battery charge control failing' "$SANDBOX/daemon-stage6-fail10.out" 2> /dev/null || true)"
assert_eq 2 "${failing_count:-0}" "stage6 fail10: exactly 2 failing lines (entry + failure #10)"

# Late ectool: a missing seam ectool is re-probed every iteration,
# so creating the stub mid-run is picked up (found line + FULL
# confirmation) while the missing-episode warning stays at 1.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
rm -f "$SANDBOX/ectool"
C640_ECTOOL_BIN="$SANDBOX/ectool"
start_daemon 85 1 "$SANDBOX/daemon-stage5-late.out"
if wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-stage5-late.out" 10; then
    ok
else
    fail "stage5 late-ectool: degraded line appears with ectool missing"
fi
warn_count="$(grep -c -F 'ectool binary not found' "$SANDBOX/daemon-stage5-late.out" 2> /dev/null || true)"
assert_eq 1 "${warn_count:-0}" "stage5 late-ectool: missing warning once before stub appears"
cp "$STUB_BIN/ectool" "$SANDBOX/ectool"
chmod +x "$SANDBOX/ectool"
if wait_for_grep "ectool found; direct EC controls available." "$SANDBOX/daemon-stage5-late.out" 10; then
    ok
else
    fail "stage5 late-ectool: ectool-found line after stub appears mid-run"
fi
if wait_for_grep "fully confirmed again" "$SANDBOX/daemon-stage5-late.out" 10; then
    ok
else
    fail "stage5 late-ectool: fully-confirmed line once late ectool confirms"
fi
assert_contains "chargecontrol normal" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "stage5 late-ectool: late stub invoked via seam path"
warn_count="$(grep -c -F 'ectool binary not found' "$SANDBOX/daemon-stage5-late.out" 2> /dev/null || true)"
assert_eq 1 "${warn_count:-0}" "stage5 late-ectool: missing warning still exactly 1 (one episode)"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "stage5 late-ectool: TERM exits 0"
C640_ECTOOL_BIN="$STUB_BIN/ectool"

# Tier3 #4: ectool disappear -> reappear -> disappear. The missing
# warning is once per episode, so the second disappearance warns
# again (count 2), while the found transition logs once.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
rm -f "$SANDBOX/ectool"
C640_ECTOOL_BIN="$SANDBOX/ectool"
start_daemon 85 1 "$SANDBOX/daemon-ectool-episodes.out"
if wait_for_grep "Battery charge control degraded" "$SANDBOX/daemon-ectool-episodes.out" 10; then
    ok
else
    fail "ectool episodes: degraded line appears with ectool missing (episode 1)"
fi
warn_count="$(grep -c -F 'ectool binary not found' "$SANDBOX/daemon-ectool-episodes.out" 2> /dev/null || true)"
assert_eq 1 "${warn_count:-0}" "ectool episodes: missing warning once in episode 1"
cp "$STUB_BIN/ectool" "$SANDBOX/ectool"
chmod +x "$SANDBOX/ectool"
if wait_for_grep "ectool found; direct EC controls available." "$SANDBOX/daemon-ectool-episodes.out" 10; then
    ok
else
    fail "ectool episodes: found line after stub appears"
fi
if wait_for_grep "fully confirmed again" "$SANDBOX/daemon-ectool-episodes.out" 10; then
    ok
else
    fail "ectool episodes: fully-confirmed line once reappeared ectool confirms"
fi
rm -f "$SANDBOX/ectool"
if wait_for_grep "ectool binary not found" "$SANDBOX/daemon-ectool-episodes.out" 10 2; then
    ok
else
    fail "timeout waiting for second missing-episode warning (ectool episodes)"
fi
warn_count="$(grep -c -F 'ectool binary not found' "$SANDBOX/daemon-ectool-episodes.out" 2> /dev/null || true)"
assert_eq 2 "${warn_count:-0}" "ectool episodes: second disappearance re-warns (count 2)"
found_count="$(grep -c -F 'ectool found; direct EC controls available.' "$SANDBOX/daemon-ectool-episodes.out" 2> /dev/null || true)"
assert_eq 1 "${found_count:-0}" "ectool episodes: found transition logged exactly once"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "ectool episodes: TERM exits 0"
C640_ECTOOL_BIN="$STUB_BIN/ectool"

# SIGHUP: same trap as TERM/INT (restore + exit 0), exercised
# during a 30s interval after inhibit-charge was applied.
reset_bat
set_cap 87
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
start_daemon 85 30 "$SANDBOX/daemon-stage5-hup.out"
if wait_for_grep "auto [inhibit-charge] force-discharge" "$BAT_DIR/charge_behaviour" 10; then
    ok
else
    fail "stage5 SIGHUP: inhibit-charge applied while running"
fi
stopping_before="$(grep -c -F 'Stopping battery daemon' "$LOG_FILE" 2> /dev/null || true)"
kill -HUP "$DAEMON_PID"
RUN_RC=0
wait_bounded "$DAEMON_PID" 10 || RUN_RC=$?
DAEMON_PID=""
assert_rc_eq 0 "$RUN_RC" "stage5 SIGHUP: daemon exits 0 on HUP"
stopping_after="$(grep -c -F 'Stopping battery daemon' "$LOG_FILE" 2> /dev/null || true)"
assert_eq $((${stopping_before:-0} + 1)) "${stopping_after:-0}" "stage5 SIGHUP: stopping log emitted exactly once"
assert_contains "[auto] inhibit-charge force-discharge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "stage5 SIGHUP: TERM-style restore to auto"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "auto" ]; then
    ok
else
    fail "stage5 SIGHUP: truth sidecar expected 'auto', got '$truth_val'"
fi

# Tier3 #16: SIGINT trap mirrors TERM (restore auto + exit 0),
# exercised during a 30s interval after inhibit-charge was applied.
reset_bat
set_cap 87
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=fail
# Background jobs in a non-interactive shell inherit SIGINT as
# ignored (job control off), which a trapped handler cannot undo;
# reset SIGINT to default via python3 before exec so the daemon's
# SIGINT trap is observable exactly as under systemd.
DAEMON_PID=""
(
    export PATH="$STUB_BIN:$PATH"
    export C640_BAT0_DIR="$BAT_DIR"
    export C640_AC_DIR="$AC_DIR_FIX"
    export C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
    export C640_ALLOW_SEAMS=1
    export C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
    export C640_DAEMON_INTERVAL_S=30
    exec python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp("bash", ["bash", sys.argv[1], "battery-daemon", sys.argv[2]])' "$REPO_ROOT/scripts/c640-ec-control.sh" 85
) > "$SANDBOX/daemon-stage5-int.out" 2>&1 &
DAEMON_PID=$!
if wait_for_grep "auto [inhibit-charge] force-discharge" "$BAT_DIR/charge_behaviour" 10; then
    ok
else
    fail "stage5 SIGINT: inhibit-charge applied while running"
fi
stopping_before="$(grep -c -F 'Stopping battery daemon' "$LOG_FILE" 2> /dev/null || true)"
kill -INT "$DAEMON_PID"
RUN_RC=0
wait_bounded "$DAEMON_PID" 10 || RUN_RC=$?
DAEMON_PID=""
assert_rc_eq 0 "$RUN_RC" "stage5 SIGINT: daemon exits 0 on INT"
stopping_after="$(grep -c -F 'Stopping battery daemon' "$LOG_FILE" 2> /dev/null || true)"
assert_eq $((${stopping_before:-0} + 1)) "${stopping_after:-0}" "stage5 SIGINT: stopping log emitted exactly once"
assert_contains "[auto] inhibit-charge force-discharge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "stage5 SIGINT: restore to auto"
truth_val="$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)"
if [ "$truth_val" = "auto" ]; then
    ok
else
    fail "stage5 SIGINT: truth sidecar expected 'auto', got '$truth_val'"
fi

# Double TERM: FAKE_ECTOOL_DELAY makes the cleanup restore call
# (chargecontrol normal, distinct from daemon idle iterations at
# cap>=pct) log-then-sleep, giving a deterministic window to send
# a second TERM during cleanup. The disarmed trap must make the
# restore run exactly once.
reset_bat
set_cap 95
set_behaviour "[auto] inhibit-charge force-discharge"
FAKE_ECTOOL_MODE=ok
export FAKE_ECTOOL_DELAY=5
stopping_before="$(grep -c -F 'Stopping battery daemon' "$LOG_FILE" 2> /dev/null || true)"
start_daemon 85 30 "$SANDBOX/daemon-stage5-doubleterm.out"
if wait_for_grep "chargecontrol idle" "$FAKE_ECTOOL_LOG" 15; then
    ok
else
    fail "stage5 double-TERM: daemon idle call logged"
fi
kill -TERM "$DAEMON_PID"
if wait_for_grep "chargecontrol normal" "$FAKE_ECTOOL_LOG" 15; then
    ok
else
    fail "stage5 double-TERM: cleanup restore call logged"
fi
kill -TERM "$DAEMON_PID" 2> /dev/null || true
RUN_RC=0
wait_bounded "$DAEMON_PID" 10 || RUN_RC=$?
DAEMON_PID=""
export FAKE_ECTOOL_DELAY=0
assert_rc_eq 0 "$RUN_RC" "stage5 double-TERM: daemon exits 0"
normal_count="$(grep -c -F 'chargecontrol normal' "$FAKE_ECTOOL_LOG" 2> /dev/null || true)"
assert_eq 1 "${normal_count:-0}" "stage5 double-TERM: exactly one cleanup chargecontrol normal"
# The stopping count is read from $LOG_FILE, not the daemon's
# terminal output: the first TERM lands during the >/dev/null-
# redirected ectool call, bash defers the trap until that call
# returns and runs it in that redirection context, so the
# terminal copy is lost (the >> LOG_FILE copy is not).
stopping_after="$(grep -c -F 'Stopping battery daemon' "$LOG_FILE" 2> /dev/null || true)"
assert_eq $((${stopping_before:-0} + 1)) "${stopping_after:-0}" "stage5 double-TERM: exactly one stopping/cleanup run"
assert_contains "[auto] inhibit-charge force-discharge" "$(cat "$BAT_DIR/charge_behaviour" 2> /dev/null || true)" "stage5 double-TERM: restored auto"

# Seam gate (a): without C640_ALLOW_SEAMS the daemon interval env
# is ignored (3600 -> default 30s in the startup log) and the
# daemon is then TERM'd. The other C640_* dirs are likewise
# ignored in this variant; only the startup line is asserted.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
FAKE_ECTOOL_MODE=ok
start_daemon_no_allow 85 3600 "$SANDBOX/daemon-stage5-noseam.out"
if wait_for_grep "interval: 30s" "$SANDBOX/daemon-stage5-noseam.out" 10; then
    ok
else
    fail "stage5 seam-gate daemon: interval falls back to 30s without allow"
fi
assert_not_contains "interval: 3600s" "$(cat "$SANDBOX/daemon-stage5-noseam.out" 2> /dev/null || true)" "stage5 seam-gate daemon: 3600 interval ignored without allow"
stop_daemon
assert_rc_eq 0 "$RUN_RC" "stage5 seam-gate daemon: TERM exits 0"

# Seam gate (b): without allow, a bogus C640_ECTOOL_BIN is ignored
# and the fixed ectool wins over a PATH shadow (contrast the allow=1 missing
# cases above, e.g. the existing fan-silent missing case, rc != 0).
reset_bat
FAKE_ECTOOL_MODE=ok
C640_ECTOOL_BIN="/nonexistent"
run_control_no_allow fan-silent
assert_rc_eq 0 "$RUN_RC" "stage5 seam-gate fan-silent: rc0 via fixed stub (seam ignored)"
assert_contains "Fan set to 0% duty" "$RUN_OUT" "stage5 seam-gate fan-silent: success via stub"
assert_contains "fanduty 0" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "stage5 seam-gate fan-silent: fixed stub invoked"

# A custom PATH entry is usable only through an explicit test seam.
reset_bat
CUSTOM_ECTOOL_BIN_DIR="$SANDBOX/custom-ectool-bin"
SECURE_SUDO_BIN_DIR="$SANDBOX/secure-sudo-bin"
mkdir -p "$CUSTOM_ECTOOL_BIN_DIR" "$SECURE_SUDO_BIN_DIR"
cat > "$CUSTOM_ECTOOL_BIN_DIR/ectool" << 'EOF'
#!/usr/bin/env bash
printf 'ectool-path=%s argv=%s\n' "$0" "$*" >> "${FAKE_ECTOOL_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$CUSTOM_ECTOOL_BIN_DIR/ectool"
cat > "$SECURE_SUDO_BIN_DIR/sudo" << 'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
    case "${1:-}" in
        -n) shift ;;
        -u) shift 2 ;;
        *) break ;;
    esac
done
export PATH="/usr/bin:/bin"
exec "$@"
EOF
chmod +x "$SECURE_SUDO_BIN_DIR/sudo"
: > "$FAKE_ECTOOL_LOG"
RUN_RC=0
RUN_OUT="$(
    (
        export PATH="$CUSTOM_ECTOOL_BIN_DIR:$SECURE_SUDO_BIN_DIR:/usr/bin:/bin"
        export C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        export C640_ALLOW_SEAMS=1 C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
        export C640_ECTOOL_BIN=ectool
        bash "$REPO_ROOT/scripts/c640-ec-control.sh" fan-auto
    ) 2>&1
)" || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "sudo-branch ectool canonicalization fan-auto: rc0 under secure_path sudo"
assert_contains "ectool-path=$CUSTOM_ECTOOL_BIN_DIR/ectool" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "sudo-branch ectool canonicalization fan-auto: absolute custom ectool executed"
assert_contains "argv=autofanctrl" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "sudo-branch ectool canonicalization fan-auto: autofanctrl reached ectool"
: > "$FAKE_ECTOOL_LOG"
RUN_RC=0
RUN_OUT="$(
    (
        export PATH="$CUSTOM_ECTOOL_BIN_DIR:$SECURE_SUDO_BIN_DIR:/usr/bin:/bin"
        export C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
        export C640_ALLOW_SEAMS=1 C640_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
        export C640_ECTOOL_BIN=ectool
        bash "$REPO_ROOT/scripts/c640-ec-control.sh" battery-full
    ) 2>&1
)" || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "sudo-branch ectool canonicalization battery-full: rc0 under secure_path sudo"
assert_contains "ectool-path=$CUSTOM_ECTOOL_BIN_DIR/ectool" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "sudo-branch ectool canonicalization battery-full: absolute custom ectool executed"
assert_contains "argv=chargecontrol normal" "$(cat "$FAKE_ECTOOL_LOG" 2> /dev/null || true)" "sudo-branch ectool canonicalization battery-full: chargecontrol reached ectool"
C640_ECTOOL_BIN="$STUB_BIN/ectool"
# Tier3 #17: seam dirs ignored without C640_ALLOW_SEAMS. BAT0_DIR
# resolution is pinned directly via status (prints the resolved
# directory); KBLIGHT_DIR is pinned by the sandbox brightness file
# remaining untouched (an honored seam would write 50 there); all
# three dirs share the single gated assignment block pinned below.
reset_bat
set_cap 50
set_behaviour "[auto] inhibit-charge"
run_control_no_allow status
assert_rc_eq 0 "$RUN_RC" "seam-gate dirs status: rc0"
assert_contains "Battery Status (/sys/class/power_supply/BAT0)" "$RUN_OUT" "seam-gate dirs: C640_BAT0_DIR ignored without allow (production BAT0_DIR)"
assert_not_contains "$BAT_DIR" "$RUN_OUT" "seam-gate dirs: sandbox BAT0_DIR never resolved without allow"

reset_bat
mkdir -p "$KBLIGHT_DIR_FIX"
printf '7\n' > "$KBLIGHT_DIR_FIX/brightness"
printf '100\n' > "$KBLIGHT_DIR_FIX/max_brightness"
run_control_no_allow kblight 50
assert_eq 7 "$(cat "$KBLIGHT_DIR_FIX/brightness")" "seam-gate dirs: C640_KBLIGHT_DIR ignored without allow (sandbox brightness untouched)"
assert_not_contains "Keyboard backlight set to 50% (50/100)" "$RUN_OUT" "seam-gate dirs: no sandbox sysfs kblight success wording"

reset_bat
set_ac 0
set_behaviour "[auto] inhibit-charge"
run_control_no_allow battery-idle
assert_contains "[auto] inhibit-charge" "$(cat "$BAT_DIR/charge_behaviour")" "seam-gate dirs: C640_AC_DIR/C640_BAT0_DIR ignored without allow (sandbox fixture never an apply target)"
seam_block="$(awk '/_C640_SEAMS_ALLOWED.*-eq 1/{f=1} f{print} f&&/^fi$/{exit}' "$REPO_ROOT/scripts/c640-ec-control.sh")"
assert_contains 'if [ "$_C640_SEAMS_ALLOWED" -eq 1 ]; then' "$seam_block" "seam-gate block: single allow gate guards all seam dirs"
assert_contains 'BAT0_DIR="${C640_BAT0_DIR:-/sys/class/power_supply/BAT0}"' "$seam_block" "seam-gate block: BAT0_DIR assignment inside allow gate"
assert_contains 'AC_DIR="${C640_AC_DIR:-/sys/class/power_supply}"' "$seam_block" "seam-gate block: AC_DIR assignment inside allow gate"
assert_contains 'KBLIGHT_DIR="${C640_KBLIGHT_DIR:-/sys/class/leds/chromeos::kbd_backlight}"' "$seam_block" "seam-gate block: KBLIGHT_DIR assignment inside allow gate"

C640_ECTOOL_BIN="$STUB_BIN/ectool"
export C640_ALLOW_SEAMS=1

# ---------------------------------------------------------------------------
# 5. Installer: limit change on a running daemon restarts it (#43)
# ---------------------------------------------------------------------------

# The installer's advisory battery-eval must run against the fake BAT0 /
# ectool (via the explicit inline seams in run_installer_battery +
# the fake-sudo intercept), never the host. reset_installer_bat_ok
# keeps only plain (unexported) C640_* assignments for helpers
# that read $BAT_DIR & friends in this shell; nothing leaks into
# installer child processes, which set every seam explicitly.
# shellcheck disable=SC1090
source <(sed -n '/^envfile_classify() {/,/^}/p' "$REPO_ROOT/ec/install-ec.sh")
for unsafe_key in PATH LD_PRELOAD GCONV_PATH GLIBC_TUNABLES BASH_ENV C640_ALLOW_SEAMS C640_ECTOOL_BIN; do
    ENVFILE_REJECT=""
    ENVFILE_CONTENT=" $unsafe_key =/tmp/untrusted" envfile_classify
    assert_contains "unsafe service environment key $unsafe_key" "$ENVFILE_REJECT" "reject privileged environment override"
done

for hidden_assignment in $'# comment\rLD_PRELOAD=/tmp/untrusted' $'NOTE=ok\rBASH_ENV=/tmp/untrusted'; do
    ENVFILE_REJECT=""
    ENVFILE_CONTENT="$hidden_assignment" envfile_classify
    assert_contains "embedded CR" "$ENVFILE_REJECT" "reject assignment hidden after a carriage return"
done

reset_installer_bat_ok() {
    reset_bat
    set_cap 50
    set_behaviour "[auto] inhibit-charge"
    FAKE_ECTOOL_MODE=ok
    C640_BAT0_DIR="$BAT_DIR"
    C640_AC_DIR="$AC_DIR_FIX"
    C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX"
    : > "$FAKE_EC_CONTROL_LOG"
}

reset_installer_bat_ok
reset_systemctl 0
touch "$FAKE_SYSTEMCTL_STATE_DIR/failed"
printf 'BATTERY_LIMIT=abc\n' > "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer repairs failed daemon"
assert_contains "reset-failed" "$(cat "$FAKE_SYSTEMCTL_LOG")" "installer clears start limit"
reset_systemctl 0
chmod 0666 "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer rejects writable EnvironmentFile"
assert_contains "unsafe EnvironmentFile" "$RUN_OUT" "unsafe file diagnostic"

reset_installer_bat_ok
reset_systemctl 1
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer 90->85 on active daemon: rc"
if [ "$(restart_count)" = "1" ]; then
    ok
else
    fail "installer 90->85 on active daemon: expected exactly 1 restart call, got '$(restart_count)' (argv log: $(cat "$FAKE_SYSTEMCTL_LOG"))"
fi
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer 90->85 on active daemon: generation bumped by restart"
assert_eq "00000000000000000000000000000002" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "installer 90->85 on active daemon: fresh runtime invocation marker"
assert_eq 85 "$(cat "$FAKE_RUNTIME_ROOT/limit" 2> /dev/null || true)" "installer 90->85 on active daemon: runtime limit"
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer 90->85 on active daemon: state/pct expected exactly 85"
fi
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer 90->85 on active daemon: success claim"
assert_contains "BATTERY_LIMIT=85" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit" 2> /dev/null || true)" "installer 90->85 on active daemon: config written"
assert_contains "c640-ec-control battery-eval 85" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer 90->85 on active daemon: advisory interceptor actually records invocation"
assert_not_contains "c640-ec-control battery-eval" "$RUN_OUT" "installer: advisory battery-eval silent on success (no masking one-shot output)"
assert_contains "one-shot evaluation only" "$RUN_OUT" "installer: install_ec_tools example carries one-shot caveat"

# Runtime publication may lag the manager restart; polling must accept
# the exact new invocation once both runtime values have appeared.
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE=delayed
FAKE_SYSTEMCTL_DELAYED_PUBLISH_DELAY_S=3
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer delayed runtime publication: rc"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer delayed runtime publication: manager generation"
assert_eq "00000000000000000000000000000002" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "installer delayed runtime publication: invocation"
assert_eq 85 "$(cat "$FAKE_RUNTIME_ROOT/limit" 2> /dev/null || true)" "installer delayed runtime publication: limit"

# Tier3 #7: a zero InvocationID from the manager (rc 0 but the
# all-zero UUID) is rejected as a generation by the installer: no
# success banner, no advisory, honest effective-limit failure.
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE=zero
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer zero InvocationID: rc nonzero"
assert_contains "effective limit" "$RUN_OUT" "installer zero InvocationID: actionable diagnostic"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer zero InvocationID: no success banner"
assert_eq "" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer zero InvocationID: advisory not invoked"
assert_envfile_exact "BATTERY_LIMIT=90" "installer zero InvocationID: previous EnvFile restored"

assert_replacement_preserved() {
    local label="$1" expected_restarts="$2" recovery_path
    assert_contains "Left the replacement service" "$RUN_OUT" "$label: concurrent restart disclosed"
    assert_envfile_exact "BATTERY_LIMIT=85" "$label: policy left in place"
    assert_eq "$expected_restarts" "$(restart_count)" "$label: no compensating restart"
    assert_not_contains "systemctl stop " "$(cat "$FAKE_SYSTEMCTL_LOG")" "$label: no compensating stop"
    assert_not_contains "systemctl disable " "$(cat "$FAKE_SYSTEMCTL_LOG")" "$label: no compensating disable"
    recovery_path="$(sed -n 's/.*RECOVERY COPY retained at \([^;]*\);.*/\1/p' <<< "$RUN_OUT" | head -n 1)"
    assert_eq "BATTERY_LIMIT=90" "$(cat "$recovery_path" 2> /dev/null)" "$label: recovery copy retains previous policy"
}

# Tier2: manager InvocationID changes during the publication-poll
# window (FAKE_SYSTEMCTL_INVOCATION_CHANGE_AFTER wired): the
# captured generation stops matching verify polls, so the installer
# fails with no success banner (count 1=pre-restart capture,
# 2=post-restart capture, >=3=poll-time divergence).
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_INVOCATION_CHANGE_AFTER=3
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer invocation-change during poll: rc nonzero"
assert_contains "effective limit" "$RUN_OUT" "installer invocation-change during poll: actionable diagnostic"
assert_contains "missing, invalid, or changed" "$RUN_OUT" "installer invocation-change during poll: changed-generation diagnostic"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer invocation-change during poll: no success banner"
assert_eq "" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer invocation-change during poll: advisory not invoked"
assert_replacement_preserved "installer invocation-change during poll" 1

# Tier3 #8: same-limit re-enable (85 -> 85) on an active daemon
# restarts anyway (pinned: no same-limit shortcut in the installer).
reset_installer_bat_ok
reset_systemctl 1
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer same-limit first 85: rc"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer same-limit first 85: generation 2 (restart)"
: > "$FAKE_SYSTEMCTL_LOG"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer same-limit 85->85: rc"
assert_eq 1 "$(restart_count)" "installer same-limit 85->85: restarts anyway (exactly one restart)"
assert_eq 3 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer same-limit 85->85: generation 3 (second restart)"
assert_eq "00000000000000000000000000000003" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "installer same-limit 85->85: fresh runtime invocation marker"
assert_eq 85 "$(cat "$FAKE_RUNTIME_ROOT/limit" 2> /dev/null || true)" "installer same-limit 85->85: runtime limit"

# Ambiguous transitional activity cannot be captured for rollback.
for transitional_state in activating deactivating; do
    reset_installer_bat_ok
    reset_systemctl 1 0
    touch "$FAKE_SYSTEMCTL_STATE_DIR/$transitional_state"
    run_installer_battery 85
    assert_rc_nonzero "$RUN_RC" "installer $transitional_state daemon: refused"
    assert_eq 0 "$(restart_count)" "installer $transitional_state daemon: no restart"
    assert_not_contains "systemctl enable " "$(cat "$FAKE_SYSTEMCTL_LOG")" "installer $transitional_state daemon: no enable"
    assert_envfile_exact "BATTERY_LIMIT=90" "installer $transitional_state daemon: config restored"
done

reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_FAIL=restart
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer restart-fail injection: rc"
assert_contains "daemon not restarted with the new limit" "$RUN_OUT" "installer restart-fail injection: honest error"
assert_contains "fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit 85" "$RUN_OUT" "installer restart-fail injection: manual restart hint"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer restart-fail injection: no success claim"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer restart-fail injection: generation unchanged"
assert_eq 1 "$(restart_count)" "installer restart-fail injection: exactly the failed restart (no restore-restart; daemon never launched with new limit)"
assert_contains "original bytes and mode restored" "$RUN_OUT" "installer restart-fail injection: EnvFile rollback disclosed"
assert_envfile_exact "BATTERY_LIMIT=90" "installer restart-fail injection: previous EnvFile restored (new limit not left behind)"
assert_no_envfile_leftovers "installer restart-fail injection"
FAKE_SYSTEMCTL_FAIL=""

reset_installer_bat_ok
reset_systemctl 0
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer on inactive daemon: rc"
if [ "$(restart_count)" = "0" ]; then
    ok
else
    fail "installer on inactive daemon: expected 0 restart calls, got '$(restart_count)'"
fi
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer on inactive daemon: enable --now started generation 1"
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer on inactive daemon: state/pct expected exactly 85"
fi
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer on inactive daemon: success claim"

# Advisory battery-eval failure must warn but NOT fail the install: the
# daemon is running with the new limit and keeps retrying.
reset_bat
rm -rf "$BAT_DIR"
FAKE_ECTOOL_MODE=fail
reset_systemctl 1
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer advisory-eval fail: rc stays 0"
assert_contains "Advisory check did not confirm charge state" "$RUN_OUT" "installer advisory-eval fail: neutral advisory warning"
assert_contains "journalctl -u c640-battery-limit" "$RUN_OUT" "installer advisory-eval fail: journal pointer"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer advisory-eval fail: success claim still printed"
assert_contains "charge state NOT yet confirmed by advisory check; daemon running with new limit and retrying" "$RUN_OUT" "installer advisory-eval fail: success banner carries advisory suffix"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer advisory-eval fail: daemon restarted with new limit (gen 2)"
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer advisory-eval fail: state/pct expected exactly 85"
fi

# enable failure on an inactive daemon must fail the install honestly
reset_installer_bat_ok
reset_systemctl 0
FAKE_SYSTEMCTL_FAIL=enable
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer enable-fail injection: rc"
assert_contains "service not enabled" "$RUN_OUT" "installer enable-fail injection: honest not-enabled error"
assert_contains "fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit 85" "$RUN_OUT" "installer enable-fail injection: manual enable hint"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer enable-fail injection: no success claim"
assert_eq 0 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer enable-fail injection: generation unchanged"
assert_eq 0 "$(restart_count)" "installer enable-fail injection: no restart issued"
assert_contains "original bytes and mode restored" "$RUN_OUT" "installer enable-fail injection: EnvFile rollback disclosed"
assert_envfile_exact "BATTERY_LIMIT=90" "installer enable-fail injection: previous EnvFile restored (new limit not left behind)"
assert_no_envfile_leftovers "installer enable-fail injection"
FAKE_SYSTEMCTL_FAIL=""

# A manager may be active while a drop-in changes the daemon's actual
# argument. The independent runtime snapshot must veto the success claim.
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_EFFECTIVE_PCT=90
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer effective limit mismatch: rc"
assert_contains "effective limit" "$RUN_OUT" "installer effective limit mismatch: actionable diagnostic"
assert_contains "systemctl cat" "$RUN_OUT" "installer effective limit mismatch: drop-in diagnostic"
assert_contains "drop-ins" "$RUN_OUT" "installer effective limit mismatch: mentions drop-ins"
assert_contains "journalctl -u c640-battery-limit" "$RUN_OUT" "installer effective limit mismatch: journal diagnostic"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer effective limit mismatch: no success claim"
assert_eq "" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer effective limit mismatch: advisory not invoked"
assert_eq 3 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer effective limit mismatch: manager generation advanced again by restore-restart"
assert_eq 2 "$(restart_count)" "installer effective limit mismatch: initial restart + best-effort restore-restart"
assert_contains "restart issued best-effort so the restored limit can be recaptured; verify with sudo systemctl status c640-battery-limit.service or ./scripts/c640-ec-control.sh status" "$RUN_OUT" "installer effective limit mismatch: restore-restart disclosed"
assert_envfile_exact "BATTERY_LIMIT=90" "installer effective limit mismatch: previous EnvFile restored (new limit not left behind)"
assert_no_envfile_leftovers "installer effective limit mismatch"
assert_eq 90 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "installer effective limit mismatch: manager actual limit"
assert_eq "00000000000000000000000000000003" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "installer effective limit mismatch: runtime belongs to restore-restart invocation"
assert_eq 90 "$(cat "$FAKE_RUNTIME_ROOT/limit" 2> /dev/null || true)" "installer effective limit mismatch: runtime actual limit"

# Missing runtime publication must fail before the advisory even when
# the manager reports a valid fresh InvocationID.
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE=missing
printf '85\n' > "$FAKE_RUNTIME_ROOT/limit"
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer missing invocation publication: rc"
assert_contains "effective limit" "$RUN_OUT" "installer missing invocation publication: actionable diagnostic"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer missing invocation publication: no success claim"
assert_eq "" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer missing invocation publication: advisory not invoked"
assert_eq 3 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer missing publication: manager restarted + restore-restart"
assert_eq 90 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "installer missing publication: manager limit recaptured from restored EnvFile"
assert_eq 2 "$(restart_count)" "installer missing publication: initial restart + restore-restart"
assert_eq "" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "installer missing publication: no runtime invocation"
assert_eq "" "$(cat "$FAKE_RUNTIME_ROOT/limit" 2> /dev/null || true)" "installer missing publication: old matching limit removed"
assert_contains "restart issued best-effort so the restored limit can be recaptured; verify with sudo systemctl status c640-battery-limit.service or ./scripts/c640-ec-control.sh status" "$RUN_OUT" "installer missing publication: restore-restart disclosed"
assert_envfile_exact "BATTERY_LIMIT=90" "installer missing publication: previous EnvFile restored"

# The prior generation's marker cannot establish success merely because
# its limit value matches; generation verification must reject it.
reset_installer_bat_ok
reset_systemctl 1
printf '00000000000000000000000000000001\n' > "$FAKE_RUNTIME_ROOT/invocation"
printf '85\n' > "$FAKE_RUNTIME_ROOT/limit"
FAKE_SYSTEMCTL_INVOCATION_SHOW_MODE=stale
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer stale invocation marker: rc"
assert_contains "effective limit" "$RUN_OUT" "installer stale invocation marker: actionable diagnostic"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer stale invocation marker: no success claim"
assert_eq "" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer stale invocation marker: advisory not invoked"
assert_eq 3 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer stale marker: manager generation advanced again by restore-restart"
assert_eq 2 "$(restart_count)" "installer stale marker: initial restart + restore-restart"
assert_envfile_exact "BATTERY_LIMIT=90" "installer stale marker: previous EnvFile restored"
assert_eq 90 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "installer stale marker: manager limit recaptured from restored EnvFile"
assert_eq "00000000000000000000000000000001" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "installer stale marker: old invocation retained"

# The advisory is not the final verification point: reject a manager
# generation change or service stop that races while it is running.
for advisory_race in invocation newly-started service-stop; do
    reset_installer_bat_ok
    reset_systemctl 1
    case "$advisory_race" in
        invocation) FAKE_ADVISORY_CHANGE_INVOCATION=1 ;;
        newly-started)
            reset_systemctl 0
            FAKE_ADVISORY_CHANGE_INVOCATION=1
            ;;
        service-stop) FAKE_ADVISORY_STOP_SERVICE=1 ;;
    esac
    run_installer_battery 85
    assert_rc_nonzero "$RUN_RC" "installer post-advisory $advisory_race: rc"
    assert_contains "effective limit" "$RUN_OUT" "installer post-advisory $advisory_race: actionable diagnostic"
    assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer post-advisory $advisory_race: no success claim"
    assert_contains "c640-ec-control battery-eval 85" "$(cat "$FAKE_EC_CONTROL_LOG" 2> /dev/null || true)" "installer post-advisory $advisory_race: advisory was intercepted"
    if [ "$advisory_race" != service-stop ]; then
        expected_restarts=1
        if [ "$advisory_race" = newly-started ]; then expected_restarts=0; fi
        assert_replacement_preserved "installer post-advisory $advisory_race" "$expected_restarts"
        continue
    fi
    assert_contains "restart issued best-effort so the restored limit can be recaptured; verify with sudo systemctl status c640-battery-limit.service or ./scripts/c640-ec-control.sh status" "$RUN_OUT" "installer post-advisory $advisory_race: restore-restart disclosed (recovery retained through post-advisory verify)"
    assert_envfile_exact "BATTERY_LIMIT=90" "installer post-advisory $advisory_race: previous EnvFile restored"
    assert_eq 2 "$(restart_count)" "installer post-advisory $advisory_race: initial restart + restore-restart"
done

# ---------------------------------------------------------------------------
# 5b. Stage 3: enablement order, EnvFile normalization, preflight,
# wrapped mutations, settle verify, percent parsing, uninstall honesty
# ---------------------------------------------------------------------------

# D8: --help for --battery-limit must not claim "next enable" only.
RUN_RC=0
RUN_OUT="$(C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" bash "$REPO_ROOT/ec/install-ec.sh" --help 2>&1)" || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "installer --help (Stage3): rc"
assert_contains "implies --enable-battery-limit: enables service, or restarts running daemon with new limit" "$RUN_OUT" "installer --help (Stage3): --battery-limit implies enable/restart"
assert_not_contains "for next enable" "$RUN_OUT" "installer --help (Stage3): no next-enable wording"
assert_not_contains "if service not yet enabled" "$RUN_OUT" "installer --help (Stage3): no conditional-enable wording"

# Fake systemctl semantics: disable clears enabled always, active
# only with --now; is-active inactive is rc 3; --quiet suppresses
# both is-active and is-enabled output.
reset_systemctl 1
RUN_RC=0
PATH="$STUB_BIN:$PATH" systemctl disable c640-battery-limit.service || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "fake disable without --now: rc"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "fake disable without --now: enabled must clear, active must stay"
fi
RUN_RC=0
PATH="$STUB_BIN:$PATH" systemctl disable --now c640-battery-limit.service || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "fake disable --now: rc"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "fake disable --now: active must clear"
fi
reset_systemctl 0
RUN_RC=0
quiet_out="$(PATH="$STUB_BIN:$PATH" systemctl is-active --quiet c640-battery-limit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 3 "$RUN_RC" "fake is-active --quiet inactive: rc3"
assert_eq "" "$quiet_out" "fake is-active --quiet inactive: output suppressed"
RUN_RC=0
quiet_out="$(PATH="$STUB_BIN:$PATH" systemctl is-enabled --quiet c640-battery-limit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 1 "$RUN_RC" "fake is-enabled --quiet disabled: rc1"
assert_eq "" "$quiet_out" "fake is-enabled --quiet disabled: output suppressed"
# Tier3 #6 (fake override): activating/deactivating report their
# state word with rc 3 (non-quiet) and stay silent with rc 3
# (--quiet); show ActiveState agrees. Hermetic-only extension.
reset_systemctl 0
touch "$FAKE_SYSTEMCTL_STATE_DIR/activating"
RUN_RC=0
act_out="$(PATH="$STUB_BIN:$PATH" systemctl is-active c640-battery-limit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 3 "$RUN_RC" "fake is-active activating: rc3"
assert_eq "activating" "$act_out" "fake is-active activating: state word"
RUN_RC=0
quiet_out="$(PATH="$STUB_BIN:$PATH" systemctl is-active --quiet c640-battery-limit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 3 "$RUN_RC" "fake is-active --quiet activating: rc3"
assert_eq "" "$quiet_out" "fake is-active --quiet activating: output suppressed"
RUN_RC=0
act_show="$(PATH="$STUB_BIN:$PATH" systemctl show -p ActiveState --value c640-battery-limit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "fake show activating: rc0"
assert_eq "activating" "$act_show" "fake show activating: ActiveState activating (positional -p, --value)"

reset_systemctl 0
touch "$FAKE_SYSTEMCTL_STATE_DIR/deactivating"
RUN_RC=0
act_out="$(PATH="$STUB_BIN:$PATH" systemctl is-active c640-battery-limit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 3 "$RUN_RC" "fake is-active deactivating: rc3"
assert_eq "deactivating" "$act_out" "fake is-active deactivating: state word"
reset_systemctl 0

# M4 unit-blindness (generalized): arbitrary non-battery units and
# --user operations get generic not-found/inactive semantics and
# never mutate battery state files (gen/pct/enabled/active/runtime
# publication all unchanged), even when a same-named unit file
# exists in the fakeroot (present-but-untracked mutating no-op).
reset_systemctl 1
m4_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")"
m4_pct_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct")"
m4_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation")"
m4_limit_before="$(cat "$FAKE_RUNTIME_ROOT/limit")"
printf '[Unit]\nDescription=present other\n' > "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/present-other.service"
for m4_cmd in "enable --now other-unit.service" "disable --now other-unit.service" "start other-unit.service" "stop other-unit.service" "restart other-unit.service" "disable --now kbd-backlight-follow-idle.service"; do
    RUN_RC=0
    PATH="$STUB_BIN:$PATH" systemctl $m4_cmd > /dev/null 2>&1 || RUN_RC=$?
    assert_rc_eq 1 "$RUN_RC" "M4 arbitrary unit '$m4_cmd': rc1 not-found (no fakeroot file)"
done
RUN_RC=0
PATH="$STUB_BIN:$PATH" systemctl disable --now present-other.service > /dev/null 2>&1 || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "M4 present-other unit disable --now: rc0 untracked no-op"
RUN_RC=0
PATH="$STUB_BIN:$PATH" systemctl --user daemon-reload > /dev/null 2>&1 || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "M4 --user daemon-reload: rc0 generic no-op"
RUN_RC=0
m4_out="$(PATH="$STUB_BIN:$PATH" systemctl is-active other-unit.service 2>&1)" || RUN_RC=$?
assert_rc_eq 4 "$RUN_RC" "M4 arbitrary unit is-active: rc4 not-found"
assert_eq "inactive" "$m4_out" "M4 arbitrary unit is-active: inactive word"
RUN_RC=0
m4_out="$(PATH="$STUB_BIN:$PATH" systemctl show other-unit.service -p LoadState -p ActiveState -p UnitFileState 2>&1)" || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "M4 arbitrary unit show: rc0"
assert_contains "LoadState=not-found" "$m4_out" "M4 arbitrary unit show: not-found"
assert_eq "$m4_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")" "M4: battery generation unchanged by arbitrary-unit verbs"
assert_eq "$m4_pct_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct")" "M4: battery pct unchanged"
assert_eq "$m4_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation")" "M4: runtime invocation unchanged"
assert_eq "$m4_limit_before" "$(cat "$FAKE_RUNTIME_ROOT/limit")" "M4: runtime limit unchanged"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/daemon-reload-count" ] && [ ! -s "$FAKE_SYSTEMCTL_STATE_DIR/reload-pct-lines" ]; then
    ok
else
    fail "M4: battery enabled/active must survive arbitrary-unit verbs and --user reload must not count/append as a system reload"
fi
reset_systemctl 0

reset_systemctl 0
rm -f "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
RUN_RC=0
PATH="$STUB_BIN:$PATH" systemctl enable --now c640-battery-limit.service || RUN_RC=$?
assert_rc_eq 0 "$RUN_RC" "fake snapshot with missing EnvFile: rc"
assert_eq 90 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "fake snapshot with missing EnvFile: defaults to 90"

# #2: active-but-disabled unit is re-enabled, then restarted once.
reset_installer_bat_ok
reset_systemctl 0 1
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer active+disabled: rc"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ]; then
    ok
else
    fail "installer active+disabled: unit must be enabled after install"
fi
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer active+disabled: generation 2 (seeded start + one restart)"
assert_eq 1 "$(restart_count)" "installer active+disabled: exactly one restart"
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer active+disabled: state/pct expected exactly 85"
fi
assert_contains "systemctl enable c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "installer active+disabled: argv has enable"
assert_contains "systemctl restart c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "installer active+disabled: argv has restart"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer active+disabled: success claim"

# #2 failure: enable failure on an active+disabled unit must not
# issue any restart.
reset_installer_bat_ok
reset_systemctl 0 1
FAKE_SYSTEMCTL_FAIL=enable
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer active+disabled enable-fail: rc"
assert_contains "service not enabled" "$RUN_OUT" "installer active+disabled enable-fail: honest error"
assert_contains "fix the service error and rerun ./ec/install-ec.sh --enable-battery-limit 85" "$RUN_OUT" "installer active+disabled enable-fail: manual enable hint"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer active+disabled enable-fail: no success claim"
assert_eq 0 "$(restart_count)" "installer active+disabled enable-fail: no restart issued"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer active+disabled enable-fail: generation unchanged"
assert_envfile_exact "BATTERY_LIMIT=90" "installer active+disabled enable-fail: previous EnvFile restored"
assert_no_envfile_leftovers "installer active+disabled enable-fail"
FAKE_SYSTEMCTL_FAIL=""

# Inactive-but-enabled unit starts at generation 1 (no restart).
reset_installer_bat_ok
reset_systemctl 1 0
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer inactive+enabled: rc"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer inactive+enabled: generation 1 from enable --now"
assert_eq 0 "$(restart_count)" "installer inactive+enabled: no restart"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ]; then
    ok
else
    fail "installer inactive+enabled: unit must end up active and enabled"
fi
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer inactive+enabled: state/pct expected exactly 85"
fi

# daemon-reload failure: honest partial error, no restart, no success.
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_FAIL=daemon-reload
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer daemon-reload-fail: rc"
assert_contains "daemon-reload failed" "$RUN_OUT" "installer daemon-reload-fail: honest error"
assert_contains "re-run installer or manually: sudo systemctl daemon-reload" "$RUN_OUT" "installer daemon-reload-fail: recovery hint"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer daemon-reload-fail: no success claim"
assert_eq 0 "$(restart_count)" "installer daemon-reload-fail: no restart issued"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer daemon-reload-fail: generation unchanged"
assert_contains "original bytes and mode restored" "$RUN_OUT" "installer daemon-reload-fail: EnvFile rollback disclosed"
assert_envfile_exact "BATTERY_LIMIT=90" "installer daemon-reload-fail: previous EnvFile restored (new limit not left behind)"
assert_no_envfile_leftovers "installer daemon-reload-fail"
FAKE_SYSTEMCTL_FAIL=""

# Failed baseline capture must leave the original files untouched.
reset_installer_bat_ok
reset_systemctl 1
FAKE_SYSTEMCTL_FAIL=is-enabled
run_installer_battery 85
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "installer manifest-record-fail before deployment: rc"
assert_contains "Could not record the pre-install state" "$RUN_OUT" "installer manifest-record-fail before deployment: honest error"
assert_contains "Battery files unchanged" "$RUN_OUT" "installer manifest-record-fail before deployment: no deployment disclosed"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer manifest-record-fail before deployment: no success claim"
assert_envfile_exact "BATTERY_LIMIT=90" "installer manifest-record-fail before deployment: previous EnvFile restored"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer manifest-record-fail before deployment: generation unchanged"
assert_eq 0 "$(restart_count)" "installer manifest-record-fail before deployment: no restart issued"
assert_no_envfile_leftovers "installer manifest-record-fail before deployment"

# Absent previous EnvFile + daemon-reload failure after the write:
# rollback must remove the newly written file (absence restored).
reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
rm -f "$env_file"
FAKE_SYSTEMCTL_FAIL=daemon-reload
run_installer_battery 85
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "installer absent-prev daemon-reload-fail: rc"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer absent-prev daemon-reload-fail: no success claim"
assert_contains "previous absence restored" "$RUN_OUT" "installer absent-prev daemon-reload-fail: absence restoration disclosed"
if [ ! -e "$env_file" ]; then
    ok
else
    fail "installer absent-prev daemon-reload-fail: newly written EnvFile must be removed"
fi
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer absent-prev daemon-reload-fail: generation unchanged"
assert_eq 0 "$(restart_count)" "installer absent-prev daemon-reload-fail: no restart issued"
assert_no_envfile_leftovers "installer absent-prev daemon-reload-fail"

# Absent previous EnvFile + hard-verify mismatch after a successful
# (re)start: rollback removes the written file and the best-effort
# restore-restart recaptures the absent-file default.
reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
rm -f "$env_file"
FAKE_SYSTEMCTL_EFFECTIVE_PCT=80
run_installer_battery 85
FAKE_SYSTEMCTL_EFFECTIVE_PCT=""
assert_rc_nonzero "$RUN_RC" "installer absent-prev effective mismatch: rc"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer absent-prev effective mismatch: no success claim"
assert_contains "restart issued best-effort so the restored limit can be recaptured; verify with sudo systemctl status c640-battery-limit.service or ./scripts/c640-ec-control.sh status" "$RUN_OUT" "installer absent-prev effective mismatch: restore-restart disclosed"
if [ ! -e "$env_file" ]; then
    ok
else
    fail "installer absent-prev effective mismatch: newly written EnvFile must be removed"
fi
assert_eq 3 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer absent-prev effective mismatch: generation from restart + restore-restart"
assert_eq 2 "$(restart_count)" "installer absent-prev effective mismatch: initial restart + restore-restart"
assert_eq 80 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "installer absent-prev effective mismatch: manager limit from drop-in override"
assert_no_envfile_leftovers "installer absent-prev effective mismatch"

# EnvFile normalization: seeded file has no trailing newline, an
# indented BATTERY_LIMIT=999 duplicate, a space-before-= 999
# variant (accepted by systemd and the sleep hook), a stale
# canonical line and mode 0600. After install: exactly one
# canonical line, no 999, mode 0600, and the restarted daemon
# snapshots 85.
reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
printf '# c640 battery limit\n  BATTERY_LIMIT=999\nBATTERY_LIMIT =999\nBATTERY_LIMIT=90' > "$env_file"
chmod 0600 "$env_file"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer EnvFile seed: rc"
canonical_lines="$(grep -c '^BATTERY_LIMIT=85$' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$canonical_lines" "installer EnvFile seed: exactly one canonical BATTERY_LIMIT=85 line"
total_lines="$(grep -c -E '^[[:space:]]*BATTERY_LIMIT[[:space:]]*=' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$total_lines" "installer EnvFile seed: exactly one BATTERY_LIMIT line total"
assert_not_contains "999" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile seed: indented 999 duplicate stripped"
space_999_lines="$(grep -c -E 'BATTERY_LIMIT[[:space:]]*=999' "$env_file" 2> /dev/null || true)"
assert_eq 0 "$space_999_lines" "installer EnvFile seed: space-before-= 999 line stripped"
mode_val="$(stat -c %a "$env_file" 2> /dev/null || true)"
assert_eq "600" "$mode_val" "installer EnvFile seed: restrictive mode 0600 preserved"
assert_contains "# c640 battery limit" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile seed: safe comment preserved"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer EnvFile seed: generation 2 after restart"
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer EnvFile seed: state/pct expected exactly 85"
fi

# F2 (R2) installer EnvFile fixtures: exotic constructs are refused
# byte-identical (I1-I6, I9 dry-run invalid, I11), duplicates/safe
# lines are accepted and preserved (I7/I8), dry-run validates without
# mutating (I9), and an atomic temp-write failure leaves the original
# intact (I10).
seed_envfile_fixture() {
    # $1=seed file with exact bytes. Resets installer/systemctl state
    # (active daemon, gen 1), installs the seed as the fakeroot
    # EnvFile and snapshots it for byte-identical comparison.
    reset_installer_bat_ok
    reset_systemctl 1
    env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
    cp "$1" "$env_file"
    cp "$env_file" "$SANDBOX/envfile-before.bin"
}

assert_envfile_reject() {
    # $1=label. Shared F2 reject contract (RUN_RC/RUN_OUT already set):
    # rc!=0, no success banner, refusal wording, EnvFile byte-identical,
    # systemctl argv/gen unchanged (gen 1 from the active seed, empty
    # argv log), and no atomic temp leftovers in fakeroot /etc/default.
    local label="$1" tmp_leftovers=""
    assert_rc_nonzero "$RUN_RC" "$label: rc"
    assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "$label: no success banner"
    assert_contains "Refusing to edit" "$RUN_OUT" "$label: refusal wording"
    assert_contains "unsupported EnvironmentFile construct" "$RUN_OUT" "$label: unsupported construct wording"
    if cmp -s "$SANDBOX/envfile-before.bin" "$env_file"; then
        ok
    else
        fail "$label: EnvFile must be byte-identical (not modified)"
    fi
    assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "$label: systemctl generation unchanged"
    if [ ! -s "$FAKE_SYSTEMCTL_LOG" ]; then
        ok
    else
        fail "$label: systemctl argv log must be unchanged (empty)"
    fi
    tmp_leftovers="$(find "$FAKE_SYSTEMCTL_ROOT/etc/default" -maxdepth 2 \( -name '*.c640-tmp.*' -o -name '*.c640-backup.*' \) -print 2> /dev/null || true)"
    if [ -z "$tmp_leftovers" ]; then
        ok
    else
        fail "$label: no .c640-tmp.* leftovers (found: $tmp_leftovers)"
    fi
}

assert_backup_parent_private() {
    local label="$1" modes=""
    modes="$(cat "$FAKE_BACKUP_MODE_LOG" 2> /dev/null || true)"
    if [ -n "$modes" ] && ! grep -qvx '700' <<< "$modes"; then
        ok
    else
        fail "$label: backup parent must be mode 700 during cp (modes: ${modes:-none})"
    fi
    : > "$FAKE_BACKUP_MODE_LOG"
}

assert_no_envfile_temps() {
    local leftovers=""
    leftovers="$(find "$FAKE_SYSTEMCTL_ROOT/etc/default" -maxdepth 2 \( -name '*.c640-tmp.*' -o -name '*.c640-backup.*' \) -print 2> /dev/null || true)"
    if [ -z "$leftovers" ]; then
        ok
    else
        fail "$1: no installer temp/backup leftovers (found: $leftovers)"
    fi
}

printf '%s\n' 'BATTERY_LIMIT=8\' '5' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I1 continuation"
assert_contains "R1 trailing backslash" "$RUN_OUT" "installer F2 I1 continuation: R1 reason named"

printf '%s\n' 'NOTE="start' 'BATTERY_LIMIT=90' 'end"' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I2 multiline DQ"
assert_contains "R3 unterminated quoted value" "$RUN_OUT" "installer F2 I2 multiline DQ: R3 reason named"
assert_contains 'NOTE="start' "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I2 multiline DQ: NOTE line intact"

printf '%s\n' 'BATTERY_LIMIT=90' 'NOTE="abc' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I3 unterminated DQ"
assert_contains "R3 unterminated quoted value" "$RUN_OUT" "installer F2 I3 unterminated DQ: R3 reason named"

printf '%s\n' 'BATTERY_LIMIT=90' "NOTE='abc" > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I4 unterminated SQ"
assert_contains "R3 unterminated quoted value" "$RUN_OUT" "installer F2 I4 unterminated SQ: R3 reason named"

printf '%s\n' 'BATTERY_LIMIT=90' 'NOTE="x"y' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I5 junk-after-quote"
assert_contains "R4 junk after closing quote" "$RUN_OUT" "installer F2 I5 junk-after-quote: R4 reason named"

printf '%s\n' 'BATTERY_LIMIT=90' '5' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I6 orphan line"
assert_contains "R6 unrecognized line" "$RUN_OUT" "installer F2 I6 orphan line: R6 reason named"

printf '%s\n' '# keep me' 'BATTERY_LIMIT=90' 'NOTE=hello' '  BATTERY_LIMIT=70' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
chmod 0644 "$env_file"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer F2 I7 duplicates: rc"
assert_backup_parent_private "installer F2 I7 duplicates"
assert_no_envfile_temps "installer F2 I7 duplicates"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer F2 I7 duplicates: success claim"
canonical_lines="$(grep -c '^BATTERY_LIMIT=85$' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$canonical_lines" "installer F2 I7 duplicates: exactly one canonical BATTERY_LIMIT=85 line"
total_lines="$(grep -c -E '^[[:space:]]*BATTERY_LIMIT[[:space:]]*=' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$total_lines" "installer F2 I7 duplicates: exactly one BATTERY_LIMIT line total"
assert_line_exact "# keep me" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I7 duplicates: comment preserved"
assert_line_exact "NOTE=hello" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I7 duplicates: NOTE preserved"
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer F2 I7 duplicates: state/pct expected exactly 85"
fi
mode_val="$(stat -c %a "$env_file" 2> /dev/null || true)"
assert_eq "600" "$mode_val" "installer F2 I7 duplicates: mode normalized to 0600"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer F2 I7 duplicates: generation 2 after restart"

printf '%s\n' '# c640 battery limit' '; semi comment' '' 'OTHER_KEY=some value' 'NOTE=https://host:8080/path' '# BATTERY_LIMIT=90 old' '  BATTERY_LIMIT=999' 'BATTERY_LIMIT =999' > "$SANDBOX/envfile-seed.bin"
printf 'BATTERY_LIMIT=90' >> "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
chmod 0644 "$env_file"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer F2 I8 preserved lines: rc"
assert_backup_parent_private "installer F2 I8 preserved lines"
assert_no_envfile_temps "installer F2 I8 preserved lines"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer F2 I8 preserved lines: success claim"
canonical_lines="$(grep -c '^BATTERY_LIMIT=85$' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$canonical_lines" "installer F2 I8 preserved lines: exactly one canonical BATTERY_LIMIT=85 line"
total_lines="$(grep -c -E '^[[:space:]]*BATTERY_LIMIT[[:space:]]*=' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$total_lines" "installer F2 I8 preserved lines: exactly one BATTERY_LIMIT line total"
assert_not_contains "999" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I8 preserved lines: 999 duplicates stripped"
assert_line_exact "; semi comment" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I8 preserved lines: semicolon comment preserved"
assert_line_exact "OTHER_KEY=some value" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I8 preserved lines: OTHER_KEY preserved verbatim"
assert_line_exact "NOTE=https://host:8080/path" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I8 preserved lines: colon-bearing NOTE preserved exactly"
assert_line_exact "# BATTERY_LIMIT=90 old" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 I8 preserved lines: hash BATTERY_LIMIT comment preserved"
blank_lines="$(grep -c '^$' "$env_file" 2> /dev/null || true)"
if [ "${blank_lines:-0}" -ge 1 ]; then
    ok
else
    fail "installer F2 I8 preserved lines: blank line preserved"
fi
if [ "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" = "85" ]; then
    ok
else
    fail "installer F2 I8 preserved lines: state/pct expected exactly 85"
fi
mode_val="$(stat -c %a "$env_file" 2> /dev/null || true)"
assert_eq "600" "$mode_val" "installer F2 I8 preserved lines: mode normalized to 0600"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer F2 I8 preserved lines: generation 2 after restart"

# Existing group-readable config is tightened to root-only 0600 while safe
# assignments remain intact during atomic replacement.
printf '%s\n' '# private policy' 'OTHER_KEY=preserve this value' 'BATTERY_LIMIT=90' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
chmod 0640 "$env_file"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer F2 existing 0640: rc"
assert_eq "600" "$(stat -c %a "$env_file" 2> /dev/null || true)" "installer F2 existing 0640: mode tightened to 0600"
assert_contains "# private policy" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 existing 0640: comment preserved"
assert_contains "OTHER_KEY=preserve this value" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 existing 0640: unrelated assignment preserved"

printf '%s\n' '# keep me' 'BATTERY_LIMIT=90' 'NOTE=hello' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
chmod 0640 "$env_file"
run_installer_battery_dryrun 85
assert_rc_eq 0 "$RUN_RC" "installer F2 I9 dry-run valid: rc"
if cmp -s "$SANDBOX/envfile-before.bin" "$env_file"; then
    ok
else
    fail "installer F2 I9 dry-run valid: EnvFile must be unmutated"
fi
assert_eq "640" "$(stat -c %a "$env_file" 2> /dev/null || true)" "installer F2 I9 dry-run valid: mode remains 0640"
assert_contains "atomic replace" "$RUN_OUT" "installer F2 I9 dry-run valid: atomic-write dry-run text"
assert_contains "mode 0600" "$RUN_OUT" "installer F2 I9 dry-run valid: planned mode 0600"
assert_contains "preserving safe lines" "$RUN_OUT" "installer F2 I9 dry-run valid: preserving safe lines dry-run text"
assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "installer F2 I9 dry-run valid: no success banner"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer F2 I9 dry-run valid: generation unchanged"
if [ ! -s "$FAKE_SYSTEMCTL_LOG" ]; then
    ok
else
    fail "installer F2 I9 dry-run valid: systemctl argv log must be empty"
fi
assert_no_envfile_temps "installer F2 I9 dry-run valid"

printf '%s\n' 'BATTERY_LIMIT=8\' '5' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery_dryrun 85
assert_envfile_reject "installer F2 I9 dry-run invalid continuation"
assert_contains "R1 trailing backslash" "$RUN_OUT" "installer F2 I9 dry-run invalid continuation: R1 reason named"

printf '%s\n' '# keep me' 'BATTERY_LIMIT=90' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
FAKE_SUDO_TEE_FAIL_TMP=1
run_installer_battery 85
FAKE_SUDO_TEE_FAIL_TMP=0
assert_rc_nonzero "$RUN_RC" "installer F2 I10 tee-fail tmp: rc"
assert_backup_parent_private "installer F2 I10 tee-fail tmp"
assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "installer F2 I10 tee-fail tmp: no success banner"
assert_contains "atomic temporary file could not be written" "$RUN_OUT" "installer F2 I10 tee-fail tmp: atomic temp write failure named"
if cmp -s "$SANDBOX/envfile-before.bin" "$env_file"; then
    ok
else
    fail "installer F2 I10 tee-fail tmp: EnvFile must be byte-identical (original intact)"
fi
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer F2 I10 tee-fail tmp: systemctl generation unchanged"
if grep -Ev '^systemctl ((is-enabled|is-active|show|cat) |show-environment$)' "$FAKE_SYSTEMCTL_LOG"; then
    fail "installer F2 I10 tee-fail tmp: only baseline queries allowed"
else
    ok
fi
tmp_leftovers="$(find "$FAKE_SYSTEMCTL_ROOT/etc/default" -maxdepth 2 \( -name '*.c640-tmp.*' -o -name '*.c640-backup.*' \) -print 2> /dev/null || true)"
if [ -z "${tmp_leftovers:-}" ]; then
    ok
else
    fail "installer F2 I10 tee-fail tmp: no installer temp/backup leftovers (found: $tmp_leftovers)"
fi

# Temporary-file chmod failures must match the fully remapped fakeroot path,
# preserve the original EnvFile, and clean both temp and backup artifacts.
printf '%s\n' '# chmod failure original' 'BATTERY_LIMIT=90' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
FAKE_SUDO_CHMOD_FAIL_TMP=1
run_installer_battery 85
FAKE_SUDO_CHMOD_FAIL_TMP=0
assert_rc_nonzero "$RUN_RC" "installer F2 temp chmod-fail: rc"
assert_backup_parent_private "installer F2 temp chmod-fail"
assert_contains "temporary-file mode could not be set" "$RUN_OUT" "installer F2 temp chmod-fail: diagnostic"
if cmp -s "$SANDBOX/envfile-before.bin" "$env_file"; then ok; else fail "installer F2 temp chmod-fail: EnvFile remains byte-identical"; fi
assert_no_envfile_temps "installer F2 temp chmod-fail"

printf 'BATTERY_LIMIT=90\nNOTE=a\x00b\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer F2 I11 NUL byte"
assert_contains "NUL byte" "$RUN_OUT" "installer F2 I11 NUL byte: NUL reason named"

# m8: U+FEFF anywhere (not only at line start) and Unicode
# noncharacters are rejected by snapshot validation, byte-identical.
printf 'BATTERY_LIMIT=90\nNOTE=a\357\273\277b\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer m8 mid-file BOM"
assert_contains "U+FEFF" "$RUN_OUT" "installer m8 mid-file BOM: FEFF reason named"

printf 'BATTERY_LIMIT=90\nNOTE=x\357\277\276y\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer m8 U+FFFE in value"
assert_contains "U+FFFE" "$RUN_OUT" "installer m8 U+FFFE in value: noncharacter reason named"

printf 'BATTERY_LIMIT=90\nNOTE=x\357\267\220y\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer m8 U+FDD0 in value"
assert_contains "U+FDD0" "$RUN_OUT" "installer m8 U+FDD0 in value: noncharacter reason named"

# Tier3 #14 installer EnvFile fixtures (classifier expectations
# pinned per systemd single-line subset semantics; BOM covered by
# the m8 cases above).

# CRLF-valid file: accepted, preserved lines CR-stripped.
printf '# keep\r\nBATTERY_LIMIT=90\r\nNOTE=hello\r\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer EnvFile CRLF-valid: rc"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer EnvFile CRLF-valid: success claim"
assert_line_exact "# keep" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile CRLF-valid: comment preserved CR-stripped"
assert_line_exact "NOTE=hello" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile CRLF-valid: NOTE preserved CR-stripped"
assert_line_exact "BATTERY_LIMIT=85" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile CRLF-valid: canonical line written"
if grep -q $'\r' "$env_file" 2> /dev/null; then
    fail "installer EnvFile CRLF-valid: no CR bytes remain in rewritten file"
else
    ok
fi
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer EnvFile CRLF-valid: generation 2 after restart"

# A bare CR must not smuggle another assignment into a preserved line.
for cr_line in $'NOTE=a\rb' $'# comment\rBASH_ENV=/tmp/untrusted'; do
    printf 'BATTERY_LIMIT=90\n%s\n' "$cr_line" > "$SANDBOX/envfile-seed.bin"
    seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
    run_installer_battery 85
    assert_envfile_reject "installer EnvFile embedded CR"
    assert_contains "embedded CR" "$RUN_OUT" "installer EnvFile identifies the unsafe separator"
done

# `export BATTERY_LIMIT=` prefix: the key token ("export
# BATTERY_LIMIT") fails the key grammar -> R6 refused, byte-identical.
printf 'BATTERY_LIMIT=90\nexport BATTERY_LIMIT=70\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_envfile_reject "installer EnvFile export prefix"
assert_contains "R6 invalid key" "$RUN_OUT" "installer EnvFile export prefix: R6 invalid-key reason named"

# Inline comment after the value on the BATTERY_LIMIT line: the
# line is dropped and replaced canonically (accepted); an inline
# comment on a preserved line passes through verbatim.
printf 'BATTERY_LIMIT=90 # old limit\nNOTE=hello # trailing words\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer EnvFile inline comment: rc (pinned actual accept)"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer EnvFile inline comment: success claim"
assert_line_exact "BATTERY_LIMIT=85" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile inline comment: canonical line written"
assert_not_contains "# old limit" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile inline comment: stale BATTERY_LIMIT line dropped"
assert_line_exact "NOTE=hello # trailing words" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile inline comment: preserved line verbatim"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer EnvFile inline comment: generation 2 after restart"

# Lowercase key: a distinct variable for systemd, so it is a safe
# preserved line (never counted as BATTERY_LIMIT); canonical line
# is still written exactly once.
printf 'battery_limit=70\nBATTERY_LIMIT=90\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer EnvFile lowercase key: rc"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer EnvFile lowercase key: success claim"
assert_line_exact "battery_limit=70" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile lowercase key: lowercase line preserved verbatim"
canonical_lines="$(grep -c '^BATTERY_LIMIT=85$' "$env_file" 2> /dev/null || true)"
assert_eq 1 "$canonical_lines" "installer EnvFile lowercase key: exactly one canonical BATTERY_LIMIT=85 line"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer EnvFile lowercase key: generation 2 after restart"

# Existing empty value `BATTERY_LIMIT=`: accepted (counted, dropped)
# and replaced by the canonical line for the requested limit.
printf 'BATTERY_LIMIT=\nNOTE=hello\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer EnvFile existing empty value: rc"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer EnvFile existing empty value: success claim"
assert_line_exact "BATTERY_LIMIT=85" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile existing empty value: canonical line written"
assert_line_exact "NOTE=hello" "$(cat "$env_file" 2> /dev/null || true)" "installer EnvFile existing empty value: NOTE preserved"
assert_eq 2 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer EnvFile existing empty value: generation 2 after restart"

# m4 TOCTOU: the EnvFile changes mid-rewrite (fake sudo tee mutates the
# target after the validated snapshot/backup, before the rename). The
# token recheck must abort the rewrite without overwriting the change:
# the mutated file on disk wins, no success banner, no temp leftovers.
printf '# race original\nBATTERY_LIMIT=90\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
printf '# race original\nBATTERY_LIMIT=90\nRACE_MUTATED=1\n' > "$SANDBOX/envfile-race-expected.bin"
FAKE_SUDO_RACE_MUTATE_ENVFILE=1
run_installer_battery 85
FAKE_SUDO_RACE_MUTATE_ENVFILE=0
assert_rc_nonzero "$RUN_RC" "installer m4 TOCTOU race: rc"
assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "installer m4 TOCTOU race: no success banner"
assert_contains "changed since it was validated" "$RUN_OUT" "installer m4 TOCTOU race: token-mismatch diagnostic"
assert_contains "TOKEN-MISMATCH" "$RUN_OUT" "installer m4 TOCTOU race: token mismatch named"
if cmp -s "$SANDBOX/envfile-race-expected.bin" "$env_file"; then ok; else fail "installer m4 TOCTOU race: mutated bytes must survive (installer must not overwrite)"; fi
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer m4 TOCTOU race: systemctl generation unchanged"
assert_no_envfile_temps "installer m4 TOCTOU race"

# M1: a corrupt install manifest fails the installer closed before any
# EnvFile/service mutation; the corrupt bytes are preserved and a
# diagnostic copy is written next to the manifest.
reset_installer_bat_ok
reset_systemctl 1
printf 'not json\n' > "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
cp "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$SANDBOX/corrupt-installer-before.json"
run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer corrupt manifest: rc"
assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "installer corrupt manifest: no success banner"
assert_contains "corrupt/unreadable" "$RUN_OUT" "installer corrupt manifest: diagnostic wording"
assert_contains "abort" "$RUN_OUT" "installer corrupt manifest: honest abort guidance"
if cmp -s "$SANDBOX/corrupt-installer-before.json" "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"; then ok; else fail "installer corrupt manifest: original bytes preserved"; fi
corrupt_copies="$(find "$CROS_ENABLEMENT_MANIFEST_DIR" -maxdepth 1 -name 'install-manifest.json.corrupt.*' -print 2> /dev/null || true)"
if [ -n "$corrupt_copies" ]; then ok; else fail "installer corrupt manifest: diagnostic copy must exist next to the manifest"; fi
assert_eq "BATTERY_LIMIT=90" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit" 2> /dev/null || true)" "installer corrupt manifest: EnvFile unmutated"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer corrupt manifest: systemctl generation unchanged"

# Probe/read errors must not be mistaken for an absent optional file.
printf '%s\n' 'BATTERY_LIMIT=90' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
FAKE_SUDO_PROBE_FAIL=1
run_installer_battery 85
FAKE_SUDO_PROBE_FAIL=0
assert_envfile_reject "installer F2 failed presence probe"
assert_contains "fake privileged probe failure" "$RUN_OUT" "installer F2 failed presence probe: diagnostic"

seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
FAKE_SUDO_READ_FAIL=1
run_installer_battery 85
FAKE_SUDO_READ_FAIL=0
assert_envfile_reject "installer F2 failed file read"
assert_contains "fake privileged file read failure" "$RUN_OUT" "installer F2 failed file read: diagnostic"

# Symlink, directory and FIFO are rejected before any read (FIFO must
# never block). Each refusal leaves systemctl untouched and no temps.
for nonregular_kind in symlink directory fifo; do
    reset_installer_bat_ok
    reset_systemctl 1
    env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
    case "$nonregular_kind" in
        symlink)
            rm -f "$env_file"
            printf 'BATTERY_LIMIT=90\n' > "$SANDBOX/nonregular-target"
            ln -s "$SANDBOX/nonregular-target" "$env_file"
            ;;
        directory)
            rm -f "$env_file"
            mkdir "$env_file"
            ;;
        fifo)
            rm -f "$env_file"
            mkfifo "$env_file"
            ;;
    esac
    run_installer_battery 85
    assert_rc_nonzero "$RUN_RC" "installer F2 nonregular $nonregular_kind: rc"
    assert_contains "not a regular file" "$RUN_OUT" "installer F2 nonregular $nonregular_kind: explicit type diagnostic"
    assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "installer F2 nonregular $nonregular_kind: no success banner"
    if [ ! -s "$FAKE_SYSTEMCTL_LOG" ]; then ok; else fail "installer F2 nonregular $nonregular_kind: systemctl log empty"; fi
    assert_no_envfile_temps "installer F2 nonregular $nonregular_kind"
done

# A newly-created EnvironmentFile contains only the requested setting and
# remains root-only (mktemp's 0600 default); it does not inherit a permissive
# mode from the service unit or other installed files.
reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
rm -f "$env_file"
run_installer_battery 85
assert_rc_eq 0 "$RUN_RC" "installer F2 absent config: rc"
assert_eq "600" "$(stat -c %a "$env_file" 2> /dev/null || true)" "installer F2 absent config: new file mode 0600"
assert_eq "BATTERY_LIMIT=85" "$(cat "$env_file" 2> /dev/null || true)" "installer F2 absent config: only canonical assignment written"

# Verification failures after mv restore the exact prior bytes and mode,
# or remove a newly-created file; neither path may start systemd.
printf '# exact original\nBATTERY_LIMIT=90\n\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
chmod 0640 "$env_file"
cp -p "$env_file" "$SANDBOX/envfile-before.bin"
FAKE_SUDO_READBACK_FAIL=1
run_installer_battery 85
FAKE_SUDO_READBACK_FAIL=0
assert_rc_nonzero "$RUN_RC" "installer F2 readback failure existing: rc"
assert_backup_parent_private "installer F2 readback failure existing"
assert_contains "readback verification failed" "$RUN_OUT" "installer F2 readback failure existing: diagnostic"
assert_contains "original bytes and mode restored" "$RUN_OUT" "installer F2 readback failure existing: restoration claimed"
if cmp -s "$SANDBOX/envfile-before.bin" "$env_file"; then ok; else fail "installer F2 readback failure existing: exact bytes restored"; fi
assert_eq "640" "$(stat -c %a "$env_file")" "installer F2 readback failure existing: original mode restored"
if grep -Ev '^systemctl ((is-enabled|is-active|show|cat) |show-environment$)' "$FAKE_SYSTEMCTL_LOG"; then fail "installer F2 readback failure existing: only baseline queries allowed"; else ok; fi
assert_no_envfile_temps "installer F2 readback failure existing"

# A failed restore retains the exact backup location for manual recovery.
printf '# recovery copy\nBATTERY_LIMIT=90\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
cp -p "$env_file" "$SANDBOX/envfile-before.bin"
FAKE_SUDO_READBACK_FAIL=1
FAKE_SUDO_RESTORE_FAIL=1
run_installer_battery 85
FAKE_SUDO_READBACK_FAIL=0
FAKE_SUDO_RESTORE_FAIL=0
assert_rc_nonzero "$RUN_RC" "installer F2 restore failure: rc"
assert_backup_parent_private "installer F2 restore failure"
recovery_path="$(sed -n 's/.*RECOVERY COPY retained at \([^;]*\);.*/\1/p' <<< "$RUN_OUT" | head -n 1)"
case "$recovery_path" in
    "$FAKE_SYSTEMCTL_ROOT"/etc/default/*.c640-backup.*/original)
        if [ -f "$recovery_path" ]; then ok; else fail "installer F2 restore failure: reported recovery path exists ($recovery_path)"; fi
        if cmp -s "$SANDBOX/envfile-before.bin" "$recovery_path"; then ok; else fail "installer F2 restore failure: retained recovery copy exact"; fi
        recovery_dir="$(dirname "$recovery_path")"
        if [ "$(stat -c %a "$recovery_dir" 2> /dev/null || true)" = "700" ]; then ok; else fail "installer F2 restore failure: retained recovery directory mode 700"; fi
        recovery_tmp_leftovers="$(find "$FAKE_SYSTEMCTL_ROOT/etc/default" -maxdepth 1 -name '*.c640-tmp.*' -print 2> /dev/null || true)"
        if [ -z "$recovery_tmp_leftovers" ]; then ok; else fail "installer F2 restore failure: no temporary-file leftovers (found: $recovery_tmp_leftovers)"; fi
        rm -rf "$recovery_dir"
        ;;
    *)
        fail "installer F2 restore failure: reported recovery path must be inside fakeroot (got: ${recovery_path:-none})"
        ;;
esac

reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
rm -f "$env_file"
FAKE_SUDO_READBACK_FAIL=1
run_installer_battery 85
FAKE_SUDO_READBACK_FAIL=0
assert_rc_nonzero "$RUN_RC" "installer F2 readback failure absent: rc"
assert_contains "previous absence restored" "$RUN_OUT" "installer F2 readback failure absent: absence restored"
if [ ! -e "$env_file" ]; then ok; else fail "installer F2 readback failure absent: newly created file removed"; fi
if grep -Ev '^systemctl ((is-enabled|is-active|show|cat) |show-environment$)' "$FAKE_SYSTEMCTL_LOG"; then fail "installer F2 readback failure absent: only baseline queries allowed"; else ok; fi
assert_no_envfile_temps "installer F2 readback failure absent"

# Post-write restore failure (daemon-reload): the rollback move of
# the recovery copy fails, so the written file stays in place and the
# recovery copy is retained and logged (never silently dropped); no
# restore-restart is attempted because the previous contents could
# not be put back.
printf '# post-write recovery\nBATTERY_LIMIT=90\n' > "$SANDBOX/envfile-seed.bin"
seed_envfile_fixture "$SANDBOX/envfile-seed.bin"
cp -p "$env_file" "$SANDBOX/envfile-before.bin"
FAKE_SYSTEMCTL_FAIL=daemon-reload
FAKE_SUDO_RESTORE_FAIL=1
run_installer_battery 85
FAKE_SYSTEMCTL_FAIL=""
FAKE_SUDO_RESTORE_FAIL=0
assert_rc_nonzero "$RUN_RC" "installer post-write restore failure: rc"
assert_contains "daemon-reload failed" "$RUN_OUT" "installer post-write restore failure: original failure named"
assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "installer post-write restore failure: no success banner"
assert_envfile_exact "$(printf '# post-write recovery\nBATTERY_LIMIT=85')" "installer post-write restore failure: written EnvFile retained in place (rollback disclosed below)"
recovery_path="$(sed -n 's/.*RECOVERY COPY retained at \([^;]*\);.*/\1/p' <<< "$RUN_OUT" | head -n 1)"
case "$recovery_path" in
    "$FAKE_SYSTEMCTL_ROOT"/etc/default/*.c640-backup.*/original)
        if [ -f "$recovery_path" ]; then ok; else fail "installer post-write restore failure: reported recovery path exists ($recovery_path)"; fi
        if cmp -s "$SANDBOX/envfile-before.bin" "$recovery_path"; then ok; else fail "installer post-write restore failure: retained recovery copy exact"; fi
        assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer post-write restore failure: generation unchanged"
        assert_eq 0 "$(restart_count)" "installer post-write restore failure: no restore-restart when restore failed"
        rm -rf "$(dirname "$recovery_path")"
        ;;
    *)
        fail "installer post-write restore failure: reported recovery path must be inside fakeroot (got: ${recovery_path:-none})"
        ;;
esac

# Missing sources: a copied ec+lib tree minus systemd sources must
# refuse before any config mutation (install_ec_tools may run, the
# battery enable must not touch the unit or the EnvFile).
reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
missing_tree="$SANDBOX/missing-src-tree"
mkdir -p "$missing_tree/ec" "$missing_tree/lib" "$missing_tree/scripts"
cp -a "$REPO_ROOT/ec/." "$missing_tree/ec/"
rm -rf "$missing_tree/ec/systemd"
cp -a "$REPO_ROOT/lib/." "$missing_tree/lib/"
cp "$REPO_ROOT/scripts/c640-ec-control.sh" "$missing_tree/scripts/"
RUN_RC=0
RUN_OUT="$(DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" PATH="$STUB_BIN:$PATH" USER="${USER:-$(id -un)}" SUDO_USER='' bash "$missing_tree/ec/install-ec.sh" --enable-battery-limit 85 2>&1)" || RUN_RC=$?
assert_rc_nonzero "$RUN_RC" "installer missing-src: rc"
assert_contains "not found; refusing partial install" "$RUN_OUT" "installer missing-src: preflight refusal"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer missing-src: no success claim"
if [ "$(cat "$env_file" 2> /dev/null || true)" = "BATTERY_LIMIT=90" ]; then
    ok
else
    fail "installer missing-src: EnvFile must be unmutated (expected BATTERY_LIMIT=90)"
fi
if [ ! -e "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service" ]; then
    ok
else
    fail "installer missing-src: unit file must not be installed"
fi
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || echo missing)" "installer missing-src: generation unchanged"

# Crash-after-start: (re)start reports rc 0 but the unit dies; the
# settle verify must fail the install with manual guidance.
reset_installer_bat_ok
reset_systemctl 0
FAKE_SYSTEMCTL_CRASH_AFTER_START=1
run_installer_battery 85
FAKE_SYSTEMCTL_CRASH_AFTER_START=0
assert_rc_nonzero "$RUN_RC" "installer crash-after-start: rc"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer crash-after-start: no success claim"
assert_contains "Check systemctl status" "$RUN_OUT" "installer crash-after-start: manual guidance"
assert_eq 1 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")" "installer crash-after-start: no new daemon generation"
assert_eq 0 "$(restart_count)" "installer crash-after-start: originally inactive daemon not restarted"
assert_envfile_exact "BATTERY_LIMIT=90" "installer crash-after-start: previous EnvFile restored"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "installer crash-after-start: unit must remain disabled and inactive"
fi

# Failed verification restores this run's service policy, including runtime
# enablement. A stopped daemon must stay stopped after rollback.
for prior_enabled in disabled enabled enabled-runtime; do
    reset_installer_bat_ok
    reset_systemctl 0
    case "$prior_enabled" in
        enabled) touch "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ;;
        enabled-runtime) touch "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled" ;;
    esac
    FAKE_SYSTEMCTL_EFFECTIVE_PCT=80 run_installer_battery 85
    assert_rc_nonzero "$RUN_RC" "installer initially $prior_enabled: mismatched snapshot refused"
    assert_envfile_exact "BATTERY_LIMIT=90" "installer initially $prior_enabled: restored config"
    assert_eq 0 "$(restart_count)" "installer initially $prior_enabled: no restore restart"
    assert_eq "$prior_enabled" "$("$STUB_BIN/systemctl" is-enabled c640-battery-limit.service)" "installer initially $prior_enabled: enablement restored"
    assert_eq inactive "$("$STUB_BIN/systemctl" is-active c640-battery-limit.service)" "installer initially $prior_enabled: stopped"
done

reset_installer_bat_ok
reset_systemctl 0
FAKE_SYSTEMCTL_RUNTIME_ONLY=1 run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer refuses runtime-only enablement"
assert_not_contains "Battery protection service and resume hook enabled" "$RUN_OUT" "runtime-only enablement has no success banner"
assert_eq disabled "$("$STUB_BIN/systemctl" is-enabled c640-battery-limit.service)" "runtime-only attempt undone"

reset_installer_bat_ok
reset_systemctl 1
FAKE_ADVISORY_EDIT_ENVFILE=1 run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "installer live edit: rejected"
assert_contains "Daemon running at 85%" "$RUN_OUT" "installer live edit: running limit"
assert_contains "Next-start limit unverified" "$RUN_OUT" "installer live edit: persistence uncertain"
assert_contains "RECOVERY COPY retained" "$RUN_OUT" "installer live edit: recovery available"
assert_envfile_exact "BATTERY_LIMIT=79" "installer live edit: administrator edit preserved"

# The administrator rewrites the published file during the advisory check.
# Neither restoration by replacement nor removal may destroy that edit.
for prior_file in existing absent; do
    reset_installer_bat_ok
    reset_systemctl 0
    env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
    if [ "$prior_file" = absent ]; then rm -f "$env_file"; fi
    FAKE_ADVISORY_EDIT_ENVFILE=1 FAKE_ADVISORY_STOP_SERVICE=1 run_installer_battery 85
    assert_rc_nonzero "$RUN_RC" "installer concurrent edit $prior_file: rejected"
    assert_envfile_exact "BATTERY_LIMIT=79" "installer concurrent edit $prior_file: administrator edit preserved"
    assert_contains "could not safely restore" "$RUN_OUT" "installer concurrent edit $prior_file: conflict reported"
    if [ "$prior_file" = existing ]; then
        recovery_path="$(sed -n 's/.*RECOVERY COPY retained at \([^;]*\);.*/\1/p' <<< "$RUN_OUT" | head -n 1)"
        assert_eq "BATTERY_LIMIT=90" "$(cat "$recovery_path" 2> /dev/null)" "installer concurrent edit: named recovery copy intact"
    else
        assert_no_envfile_leftovers "installer concurrent edit without original"
    fi
done

# Huge digit strings are rejected by length before arithmetic and
# must not fall through to Unknown option; config stays untouched.
reset_installer_bat_ok
reset_systemctl 1
env_file="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
run_installer_battery 99999999999999999999
assert_rc_eq 1 "$RUN_RC" "installer huge --enable-battery-limit: rc1"
assert_contains "--enable-battery-limit argument must be 20-95" "$RUN_OUT" "installer huge --enable-battery-limit: range error"
assert_not_contains "Unknown option:" "$RUN_OUT" "installer huge --enable-battery-limit: no fall-through to unknown option"
assert_not_contains "Battery protection service and resume hook enabled!" "$RUN_OUT" "installer huge --enable-battery-limit: no success claim"
if [ "$(cat "$env_file" 2> /dev/null || true)" = "BATTERY_LIMIT=90" ]; then
    ok
else
    fail "installer huge --enable-battery-limit: EnvFile must be untouched"
fi
RUN_RC=0
RUN_OUT="$(C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" PATH="$STUB_BIN:$PATH" USER="${USER:-$(id -un)}" SUDO_USER='' bash "$REPO_ROOT/ec/install-ec.sh" --battery-limit 99999999999999999999 2>&1)" || RUN_RC=$?
assert_rc_eq 1 "$RUN_RC" "installer huge --battery-limit: rc1"
assert_contains "--battery-limit must be 20-95" "$RUN_OUT" "installer huge --battery-limit: range error"
assert_not_contains "Unknown option:" "$RUN_OUT" "installer huge --battery-limit: no unknown-option fall-through"
if [ "$(cat "$env_file" 2> /dev/null || true)" = "BATTERY_LIMIT=90" ]; then
    ok
else
    fail "installer huge --battery-limit: EnvFile must be untouched"
fi

# Leading zeros normalize to decimal downstream (085 -> 85).
reset_installer_bat_ok
reset_systemctl 0
run_installer_battery 085
assert_rc_eq 0 "$RUN_RC" "installer --enable-battery-limit 085: rc0 normalized"
assert_contains "85% Battery protection service and resume hook enabled!" "$RUN_OUT" "installer 085: success banner uses normalized 85"
assert_contains "BATTERY_LIMIT=85" "$(cat "$env_file" 2> /dev/null || true)" "installer 085: EnvFile uses normalized 85"

# Uninstall runs a path-substituted copy in a sandbox repo layout. The
# production fixed install path is changed only in that copy; lib remains a
# symlink to the real repo. PATH is deliberately restricted and shadows the
# utility name so regressions to PATH lookup are observable and safe.
export FAKE_TEST_HOME="$SANDBOX/test-home"
mkdir -p "$FAKE_TEST_HOME/.config/systemd/user"
UNINSTALL_REPO="$SANDBOX/uninstall-repo"
UNINSTALL_TARGET="$SANDBOX/installed/c640-ec-control"
UNINSTALL_PATH="$UNINSTALL_REPO/ec/install-ec.sh"
UNINSTALL_BIN="$SANDBOX/uninstall-bin"
UNINSTALL_SHADOW="$SANDBOX/hostile-shadow"
export UNINSTALL_REAL_CONTROL_CLI="$REPO_ROOT/scripts/c640-ec-control.sh"
export UNINSTALL_MISSING_ECTOOL_BIN="$SANDBOX/nope/ectool"
mkdir -p "$UNINSTALL_REPO/ec" "$UNINSTALL_REPO/scripts" "$(dirname "$UNINSTALL_TARGET")" "$UNINSTALL_BIN" "$UNINSTALL_SHADOW"
for required_fake in sudo systemctl getent; do
    if [ ! -x "$STUB_BIN/$required_fake" ]; then
        echo "FAIL: missing executable fake $required_fake at $STUB_BIN/$required_fake" >&2
        exit 1
    fi
    ln -s "$STUB_BIN/$required_fake" "$UNINSTALL_BIN/$required_fake" || {
        echo "FAIL: could not install fake $required_fake in restricted uninstall PATH" >&2
        exit 1
    }
done
ln -s "$REPO_ROOT/lib" "$UNINSTALL_REPO/lib"
UNINSTALL_PATH_TMP="$UNINSTALL_PATH.tmp"
if ! sed "s|/usr/local/bin/c640-ec-control|$UNINSTALL_TARGET|g" \
    "$REPO_ROOT/ec/install-ec.sh" > "$UNINSTALL_PATH_TMP"; then
    echo "FAIL: could not generate path-substituted uninstall installer" >&2
    exit 1
fi
if ! grep -qF -- "$UNINSTALL_TARGET" "$UNINSTALL_PATH_TMP" \
    || grep -qF -- "/usr/local/bin/c640-ec-control" "$UNINSTALL_PATH_TMP"; then
    echo "FAIL: uninstall installer path substitution missing or incomplete" >&2
    exit 1
fi
if ! bash -n "$UNINSTALL_PATH_TMP"; then
    echo "FAIL: generated uninstall installer has invalid shell syntax" >&2
    exit 1
fi
if ! mv "$UNINSTALL_PATH_TMP" "$UNINSTALL_PATH"; then
    echo "FAIL: could not atomically publish path-substituted uninstall installer" >&2
    exit 1
fi
cat > "$UNINSTALL_TARGET" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$UNINSTALL_CONTROL_LOG"
printf "%s\n" "$PATH" > "$UNINSTALL_CONTROL_LOG.path"
if [ "${UNINSTALL_REAL_FAN_AUTO:-0}" = "1" ] && [ "$1" = "fan-auto" ]; then
    exec env C640_ECTOOL_BIN="${UNINSTALL_MISSING_ECTOOL_BIN:?}" \
        bash "${UNINSTALL_REAL_CONTROL_CLI:?}" "$@"
fi
if [ "${FAKE_UNINSTALL_LIVE_POLICY:-0}" = "1" ]; then
    printf 'utility-%s\n' "$1" >> "$UNINSTALL_TIMELINE"
    if [ "$1" = "battery-full" ]; then
        if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ] \
            && [ "${UNINSTALL_POSTSTOP_BATTERY_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        # A premature write would be overwritten by the simulated daemon
        # during disable --now.
        printf 'auto\n' > "$C640_BAT0_DIR/charge_behaviour.truth"
        printf '[auto] inhibit-charge force-discharge\n' > "$C640_BAT0_DIR/charge_behaviour"
    fi
    exit 0
fi
case "${UNINSTALL_CONTROL_FAIL:-}" in
    "$1" | all) exit 1 ;;
esac
exit 0
EOF
chmod +x "$UNINSTALL_TARGET"
# Checkout-script fallback for pending restorations: install-ec.sh derives
# ROOT_DIR from its own (substituted) location, so the repo script it
# invokes on retries is $UNINSTALL_REPO/scripts/c640-ec-control.sh. Control
# files in that repo root model failure modes hermetically:
# repo-control-fail holds a mode name (or "all"); repo-ectool-missing makes
# fan-auto fail as if ectool were unavailable.
export UNINSTALL_REPO_CONTROL_LOG="$SANDBOX/uninstall-repo-control.log"
: > "$UNINSTALL_REPO_CONTROL_LOG"
cat > "$UNINSTALL_REPO/scripts/c640-ec-control.sh" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${UNINSTALL_REPO_CONTROL_LOG:?}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail_mode=""
if [ -f "$repo_root/repo-control-fail" ]; then
    fail_mode=$(cat "$repo_root/repo-control-fail")
fi
case "$fail_mode" in
    "$1" | all) exit 1 ;;
esac
if [ "$1" = "fan-auto" ] && [ -e "$repo_root/repo-ectool-missing" ]; then
    echo "Automatic fan control not restored: ectool not found." >&2
    exit 1
fi
exit 0
EOF
chmod +x "$UNINSTALL_REPO/scripts/c640-ec-control.sh"
cat > "$UNINSTALL_SHADOW/c640-ec-control" << 'EOF'
#!/usr/bin/env bash
printf 'HOSTILE %s\n' "$*" >> "$UNINSTALL_CONTROL_LOG"
exit 0
EOF
chmod +x "$UNINSTALL_SHADOW/c640-ec-control"
export UNINSTALL_CONTROL_LOG="$SANDBOX/uninstall-control.log"
mkdir -p "$SANDBOX/udev-rules"
run_uninstaller() {
    RUN_RC=0
    RUN_OUT="$(C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" CROS_ENABLEMENT_UDEV_RULES_DIR="$SANDBOX/udev-rules" FAKE_SYSTEMCTL_BIN="$STUB_BIN/systemctl" PATH="$UNINSTALL_BIN:$UNINSTALL_SHADOW:/usr/bin:/bin" USER="${USER:-$(id -un)}" SUDO_USER=c640-sandbox-user bash "$UNINSTALL_PATH" --uninstall 2>&1)" || RUN_RC=$?
}

run_uninstaller_dryrun() {
    RUN_RC=0
    RUN_OUT="$(C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" CROS_ENABLEMENT_UDEV_RULES_DIR="$SANDBOX/udev-rules" FAKE_SYSTEMCTL_BIN="$STUB_BIN/systemctl" PATH="$UNINSTALL_BIN:$UNINSTALL_SHADOW:/usr/bin:/bin" USER="${USER:-$(id -un)}" SUDO_USER=c640-sandbox-user bash "$UNINSTALL_PATH" --uninstall --dry-run 2>&1)" || RUN_RC=$?
}

seed_owned_ec_manifest() {
    # Represent a completed install for owned-uninstall cases: an ec
    # utility file record (pre-existing stub restored from its backup
    # on rollback, so the stub survives for later cases) plus a
    # originally absent ec service (no original unit exists after reload,
    # so the manager must confirm absence). Cases seeding their own
    # manifest (or none) do not call this.
    local backup_dir="$CROS_ENABLEMENT_BACKUP_DIR/owned-utility"
    mkdir -p "$backup_dir" "$CROS_ENABLEMENT_MANIFEST_DIR"
    cp -p "$UNINSTALL_TARGET" "$backup_dir/original"
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$UNINSTALL_TARGET" "$backup_dir/original" << 'PY'
import json, sys
mp, target, backup = sys.argv[1:]
data = {
    "version": "2.0",
    "records": [{
        "target": target, "component": "ec", "was_existing": True,
        "backup_path": backup,
    }],
    "services": [{
        "name": "c640-battery-limit.service", "component": "ec",
        "was_enabled": False, "was_active": False,
        "unit_file_state": "not-found",
    }],
    "groups": [],
}
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
    export CROS_ENABLEMENT_ALLOWED_PREFIXES="$FAKE_SYSTEMCTL_ROOT/etc/ $SANDBOX/installed/"
}

assert_no_battery_unit_verbs() {
    # $1=label. The fake systemctl argv log must contain no
    # disable/stop/start/restart for the battery unit (daemon-reload
    # and probes are allowed). Used by pending-retry fixtures to prove
    # the restored service is left completely untouched.
    local label="$1"
    local log_content=""
    log_content="$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)"
    assert_not_contains "systemctl disable" "$log_content" "$label: no disable argv"
    assert_not_contains "systemctl stop c640-battery-limit" "$log_content" "$label: no stop argv"
    assert_not_contains "systemctl start c640-battery-limit" "$log_content" "$label: no start argv"
    assert_not_contains "systemctl restart c640-battery-limit" "$log_content" "$label: no restart argv"
}

# A legacy service-only baseline can authorize teardown only if complete,
# unique and consistent with any matching file record.
for conflict in foreign pending duplicate; do
    reset_installer_bat_ok
    reset_systemctl 1
    seed_owned_ec_manifest
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$conflict" << 'PY'
import json, sys
mp, conflict = sys.argv[1:]
with open(mp) as f:
    data = json.load(f)
if conflict == "duplicate":
    data["services"].append(data["services"][0])
else:
    data["records"].append({
        "target": "/etc/systemd/system/c640-battery-limit.service",
        "component": "power" if conflict == "foreign" else "ec",
        "was_existing": False, "deploy_pending": conflict == "pending",
    })
with open(mp, "w") as f:
    json.dump(data, f)
PY
    before="$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")"
    : > "$UNINSTALL_CONTROL_LOG"
    run_uninstaller
    assert_rc_nonzero "$RUN_RC" "inconsistent battery baseline ($conflict) fails closed"
    assert_no_battery_unit_verbs "inconsistent battery baseline ($conflict)"
    assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "inconsistent battery baseline ($conflict) leaves hardware alone"
    assert_eq "$before" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "inconsistent battery baseline ($conflict) preserves manifest"
done

# Failed first capture must not authorize a later teardown of a prior unit.
reset_installer_bat_ok
reset_systemctl 1
prior_unit="$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
echo ORIGINAL > "$prior_unit"
FAKE_SYSTEMCTL_FAIL=is-enabled run_installer_battery 85
assert_rc_nonzero "$RUN_RC" "failed capture: install refused"
assert_eq ORIGINAL "$(cat "$prior_unit")" "failed capture: original unit preserved"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_no_battery_unit_verbs "failed capture: no teardown"
assert_eq ORIGINAL "$(cat "$prior_unit")" "failed capture: uninstall leaves original unit intact"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "failed capture: original service must stay enabled and active"
fi

# Capture systemd's non-quiet `is-enabled` output through the real
# manifest_add_service, then simulate the installer's later persistent enable.
reset_installer_bat_ok
reset_systemctl 0 1
touch "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled"
touch "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
(
    export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
    export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
    export CROS_ENABLEMENT_ALLOWED_PREFIXES="$FAKE_SYSTEMCTL_ROOT/etc/default/"
    export PATH="$STUB_BIN:$PATH"
    source "$REPO_ROOT/lib/backup.sh"
    manifest_add_service c640-battery-limit.service ec
)
assert_rc_eq 0 "$?" "installer enabled-runtime service: manifest_add_service rc"
runtime_manifest_state="$(
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    services = json.load(stream).get("services", [])
print(next((s.get("unit_file_state", s.get("was_enabled")) for s in services
            if s.get("name") == "c640-battery-limit.service"), "missing"))
PY
)"
assert_eq "enabled-runtime" "$runtime_manifest_state" "installer enabled-runtime service: manifest records exact state"
PATH="$STUB_BIN:$PATH" systemctl enable c640-battery-limit.service
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall enabled-runtime service rollback: rc"
runtime_rollback_log="$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)"
assert_contains "systemctl enable --runtime c640-battery-limit.service" "$runtime_rollback_log" "uninstall enabled-runtime rollback: runtime enable used"
assert_not_contains "systemctl enable c640-battery-limit.service" "$runtime_rollback_log" "uninstall enabled-runtime rollback: persistent enable not used"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ]; then
    ok
else
    fail "uninstall enabled-runtime rollback: runtime-only enablement restored"
fi

# Disable-fail gate, false/false baseline: disable --now fails before
# any state change and the daemon is still active, so the first
# uninstall aborts BEFORE hardware restoration and rollback (no
# executor invocation, no rollback reload/enable/start/restart,
# records retained and (here) still no pending marker, generation
# unchanged; generally a preceding pending daemon-reload may already
# have cleared its own marker before the gate). Clearing the
# failure lets a second uninstall complete and consume the records.
reset_installer_bat_ok
reset_systemctl 1
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
gate_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")"
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall disable-fail gate false/false: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall disable-fail gate false/false: honest partial-removal error"
assert_contains "could not be proven inactive" "$RUN_OUT" "uninstall disable-fail gate false/false: unproven-inactive state disclosed"
assert_contains "sudo systemctl stop c640-battery-limit.service (stop only), then rerun uninstall" "$RUN_OUT" "uninstall disable-fail gate false/false: stop-then-rerun guidance"
assert_contains "disable manually: sudo systemctl disable --now c640-battery-limit.service" "$RUN_OUT" "uninstall disable-fail gate false/false: manual disable command named"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall disable-fail gate false/false: no clean removed claim"
assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall disable-fail gate false/false: no executor invocation logged"
assert_not_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail gate false/false: no rollback daemon-reload"
assert_not_contains "systemctl enable" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail gate false/false: no enable argv"
assert_not_contains "systemctl restart" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail gate false/false: no restart argv"
assert_not_contains "systemctl start" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail gate false/false: no start argv"
assert_eq "$gate_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")" "uninstall disable-fail gate false/false: daemon generation unchanged"
assert_contains "c640-battery-limit.service" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail gate false/false: service record retained"
assert_contains "$UNINSTALL_TARGET" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail gate false/false: utility file record retained"
assert_not_contains "pending_ec_restoration" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail gate false/false: pending marker unchanged (still absent)"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/present" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -f "$UNINSTALL_TARGET" ]; then
    ok
else
    fail "uninstall disable-fail gate false/false: unit/utility state must be intact after gate abort"
fi
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall disable-fail gate false/false retry: rc"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall disable-fail gate false/false retry: clean removed claim"
assert_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall disable-fail gate false/false retry: battery restoration attempted"
assert_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall disable-fail gate false/false retry: fan restoration attempted"
assert_not_contains "c640-battery-limit.service" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail gate false/false retry: service record consumed"
assert_not_contains "$UNINSTALL_TARGET" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail gate false/false retry: utility record consumed"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall disable-fail gate false/false retry: disable --now must clear enabled and active"
fi

# daemon-reload failure on uninstall is captured too (not a bare
# set -e exit): the honest partial-removal guidance still prints.
reset_installer_bat_ok
reset_systemctl 1
seed_owned_ec_manifest
FAKE_SYSTEMCTL_FAIL=daemon-reload
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall daemon-reload-fail: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall daemon-reload-fail: honest partial-removal error"
assert_contains "sudo systemctl daemon-reload" "$RUN_OUT" "uninstall daemon-reload-fail: daemon-reload guidance named"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall daemon-reload-fail: no clean removed claim"

# Rollback failure (corrupt manifest -> rollback python rc 1) is
# captured the same way and still reaches the partial-removal message.
reset_installer_bat_ok
reset_systemctl 1
printf 'not json\n' > "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall rollback-fail: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall rollback-fail: honest partial-removal error"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall rollback-fail: no clean removed claim"

# Successful uninstall keeps the clean success claim.
reset_installer_bat_ok
reset_systemctl 1
seed_owned_ec_manifest
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall success: rc"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall success: clean removed claim preserved"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall success: disable --now must clear enabled and active"
fi

# T1/T2: missing utility and repeated uninstall. Absent + inactive + not-enabled
# is the sole case that skips disable; daemon-reload still runs each time.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall T1 missing utility: rc"
assert_contains "unit is absent and inactive; skipping disable" "$RUN_OUT" "uninstall T1 missing utility: informational skip"
assert_not_contains "systemctl disable --now" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T1 missing utility: disable skipped"
assert_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T1 missing utility: reload always attempted"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall T2 repeated absent: rc"
assert_not_contains "systemctl disable --now" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T2 repeated absent: disable still skipped"

# T3: a present but disabled unit is still actively disabled (and succeeds).
reset_installer_bat_ok
reset_systemctl 0 0 1
seed_owned_ec_manifest
rm -f "$FAKE_SYSTEMCTL_STATE_DIR/enabled"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall T3 present-disabled: rc"
assert_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T3 present-disabled: disable attempted"

# T4: not-found is not enough when the manager reports active; attempt the
# operation, preserve its failure, and let the gate abort before any
# restoration/rollback/reload (active state can never be proven inactive).
reset_installer_bat_ok
reset_systemctl 0 1 0
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall T4 not-found active: rc"
assert_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T4 not-found active: disable attempted"
assert_contains "could not be proven inactive" "$RUN_OUT" "uninstall T4 not-found active: gate abort disclosed"
assert_not_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T4 not-found active: no reload after gate abort"
assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T4 not-found active: no executor invocation after gate abort"

# The absent/inactive pair is still insufficient if systemd reports an
# enabled unit-file state for the initial probe, so disable is attempted;
# but the final state IS proven inactive (not-found + inactive + dead),
# so the gate proceeds: restoration and rollback run, and the both-false
# backstop then retains the service record because UFS=enabled cannot be
# verified disabled+inactive.
reset_installer_bat_ok
reset_systemctl 1 0 0
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall T4b not-found enabled: rc"
assert_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T4b not-found enabled: disable attempted"
assert_not_contains "could not be proven inactive" "$RUN_OUT" "uninstall T4b not-found enabled: proven inactive, gate proceeds"
assert_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T4b not-found enabled: restoration attempted after gate proceeds"
assert_contains "c640-battery-limit.service" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall T4b not-found enabled: both-false backstop retains service record"
assert_not_contains "$UNINSTALL_TARGET" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall T4b not-found enabled: utility record consumed by rollback"

# A successful but incomplete report is unknown, not confirmation that
# UnitFileState is empty. Even with not-found + inactive, attempt disable;
# the gate then cannot prove inactivity from the incomplete report and
# aborts before restoration/rollback, retaining the records.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_SHOW_OMIT_UNIT_FILE_STATE=1
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_SHOW_OMIT_UNIT_FILE_STATE=0
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall T4c incomplete show: rc"
assert_contains "systemctl show --all c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T4c incomplete show: requests all properties"
assert_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T4c incomplete show: missing property triggers disable"
assert_contains "could not be proven inactive" "$RUN_OUT" "uninstall T4c incomplete show: gate aborts on unprovable state"
assert_not_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T4c incomplete show: no reload after gate abort"
assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T4c incomplete show: no executor invocation after gate abort"
assert_contains "c640-battery-limit.service" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall T4c incomplete show: service record retained"

# T5: a failed probe is unknown, not proof of absence; try disable and
# preserve a real disable failure. The failed gate show likewise cannot
# prove inactivity, so teardown aborts before restoration/rollback.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_SHOW_FAIL=1
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_SHOW_FAIL=0
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall T5 show error: rc"
assert_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T5 show error: conservative disable attempted"
assert_contains "could not be proven inactive" "$RUN_OUT" "uninstall T5 show error: gate aborts on failed show"
assert_not_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall T5 show error: no reload after gate abort"
assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T5 show error: no executor invocation after gate abort"

# Tier3 #12: systemctl binary absent (127) on the uninstall probe
# path. A symlink farm of host tools WITHOUT systemctl (fake sudo/
# getent shadowing) PATH-hides it exactly: the probe show fails,
# disable conservatively attempted and fails, and the gate show
# fails too, so teardown aborts before restoration/rollback/reload
# with an honest partial (no clean claim), never a crash.
reset_installer_bat_ok
reset_systemctl 1
seed_owned_ec_manifest
NO_SYSTEMCTL_BIN="$SANDBOX/no-systemctl-bin"
mkdir -p "$NO_SYSTEMCTL_BIN"
for tool_dir in /usr/bin /bin; do
    if [ -d "$tool_dir" ]; then
        for tool_path in "$tool_dir"/*; do
            tool_name="${tool_path##*/}"
            if [ "$tool_name" != "systemctl" ] && [ ! -e "$NO_SYSTEMCTL_BIN/$tool_name" ]; then
                ln -s "$tool_path" "$NO_SYSTEMCTL_BIN/$tool_name" 2> /dev/null || true
            fi
        done
    fi
done
ln -sf "$STUB_BIN/sudo" "$NO_SYSTEMCTL_BIN/sudo"
ln -sf "$STUB_BIN/getent" "$NO_SYSTEMCTL_BIN/getent"
if (
    export PATH="$NO_SYSTEMCTL_BIN"
    command -v systemctl > /dev/null 2>&1
); then
    fail "uninstall systemctl absent: farm PATH must hide systemctl"
else
    ok
fi
: > "$UNINSTALL_CONTROL_LOG"
RUN_RC=0
RUN_OUT="$(C640_BAT0_DIR="$BAT_DIR" C640_AC_DIR="$AC_DIR_FIX" C640_KBLIGHT_DIR="$KBLIGHT_DIR_FIX" C640_ECTOOL_BIN="$STUB_BIN/ectool" C640_ALLOW_SEAMS=1 CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" CROS_ENABLEMENT_UDEV_RULES_DIR="$SANDBOX/udev-rules" FAKE_SYSTEMCTL_BIN="" PATH="$NO_SYSTEMCTL_BIN:$UNINSTALL_SHADOW" USER="${USER:-$(id -un)}" SUDO_USER=c640-sandbox-user bash "$UNINSTALL_PATH" --uninstall 2>&1)" || RUN_RC=$?
assert_rc_nonzero "$RUN_RC" "uninstall systemctl absent (127 probe): rc nonzero (honest partial)"
assert_contains "partially removed" "$RUN_OUT" "uninstall systemctl absent (127 probe): partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall systemctl absent (127 probe): no clean status"
assert_contains "disable manually: sudo systemctl disable --now c640-battery-limit.service" "$RUN_OUT" "uninstall systemctl absent (127 probe): manual disable guidance"
assert_contains "sudo systemctl stop c640-battery-limit.service (stop only), then rerun uninstall" "$RUN_OUT" "uninstall systemctl absent (127 probe): stop-then-rerun guidance"
assert_not_contains "sudo systemctl daemon-reload" "$RUN_OUT" "uninstall systemctl absent (127 probe): no reload guidance after gate abort"
assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall systemctl absent (127 probe): no executor invocation after gate abort"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# T6/T7: conditional remediation reflects only failed operations.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
FAKE_SYSTEMCTL_FAIL=daemon-reload
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall T6 absent reload failure: rc"
assert_not_contains "disable manually:" "$RUN_OUT" "uninstall T6 absent reload failure: no disable hint"
assert_contains "sudo systemctl daemon-reload" "$RUN_OUT" "uninstall T6 absent reload failure: reload hint"

reset_installer_bat_ok
reset_systemctl 0 0 1
seed_owned_ec_manifest
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall T7 disable failure: rc"
assert_contains "disable manually: sudo systemctl disable --now c640-battery-limit.service" "$RUN_OUT" "uninstall T7 disable failure: disable hint"
assert_not_contains "sudo systemctl daemon-reload" "$RUN_OUT" "uninstall T7 disable failure: no reload hint"

# T8: restricted PATH contains a hostile same-name shadow, but the exact
# substituted installation target must receive both restoration commands.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall T8 control isolation: rc"
assert_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T8 fixed target receives battery restoration"
assert_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T8 fixed target receives fan restoration"
assert_not_contains "HOSTILE" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall T8 PATH shadow never invoked"
if [[ ":$(cat "$UNINSTALL_CONTROL_LOG.path"):" == *":/usr/local/bin:"* ]]; then
    fail "uninstall T8 PATH must exclude /usr/local/bin"
else
    ok
fi

# Each restoration failure is partial, both commands are still attempted,
# and guidance names only failed restorations.
for failed_mode in battery-full fan-auto all; do
    reset_installer_bat_ok
    reset_systemctl 0 0 0
    seed_owned_ec_manifest
    : > "$UNINSTALL_CONTROL_LOG"
    UNINSTALL_CONTROL_FAIL="$failed_mode" run_uninstaller
    assert_rc_nonzero "$RUN_RC" "uninstall restore $failed_mode failure: rc"
    assert_contains "partially removed" "$RUN_OUT" "uninstall restore $failed_mode failure: partial status"
    if [ "$failed_mode" = "battery-full" ] || [ "$failed_mode" = "all" ]; then
        assert_contains "./scripts/c640-ec-control.sh battery-full" "$RUN_OUT" "uninstall restore $failed_mode failure: actionable battery guidance"
        assert_contains "if rollback restored an intentional battery policy, do not retry battery-full; otherwise stop c640-battery-limit.service before retrying" "$RUN_OUT" "uninstall restore $failed_mode failure: policy-aware battery retry guidance"
    else
        assert_not_contains "./scripts/c640-ec-control.sh battery-full" "$RUN_OUT" "uninstall restore $failed_mode failure: no unrelated battery retry"
    fi
    if [ "$failed_mode" = "fan-auto" ] || [ "$failed_mode" = "all" ]; then
        assert_contains "./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall restore $failed_mode failure: actionable fan guidance"
        assert_contains "ectool available to sudo" "$RUN_OUT" "uninstall restore $failed_mode failure: optional fan dependency"
    else
        assert_not_contains "./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall restore $failed_mode failure: no unrelated fan retry"
    fi
    assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall restore $failed_mode failure: no clean status"
    assert_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall restore $failed_mode failure: battery attempted"
    assert_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall restore $failed_mode failure: fan attempted"
done
unset UNINSTALL_CONTROL_FAIL

# Integration: the fixed-path sandbox utility delegates fan-auto to the real
# CLI with an explicit missing ectool seam and fixture-only sysfs paths.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
: > "$UNINSTALL_CONTROL_LOG"
UNINSTALL_REAL_FAN_AUTO=1 run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall real fan-auto missing ectool: partial rc"
assert_contains "Automatic fan control not restored: ectool not found." "$RUN_OUT" "uninstall real fan-auto missing ectool: CLI diagnostic"
assert_contains "./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall real fan-auto missing ectool: fan-only retry guidance"
assert_contains "ectool available to sudo" "$RUN_OUT" "uninstall real fan-auto missing ectool: optional dependency guidance"
assert_not_contains "./scripts/c640-ec-control.sh battery-full" "$RUN_OUT" "uninstall real fan-auto missing ectool: no battery retry"
assert_contains "partially removed" "$RUN_OUT" "uninstall real fan-auto missing ectool: honest partial status"

# A live policy writer can undo a successful pre-stop restoration. Exercise
# both outcomes of the two shared-state best-effort stop restores against both
# outcomes of the installed utility's checked post-stop battery-full.
UNINSTALL_TIMELINE="$SANDBOX/uninstall-live-policy.timeline"
UNINSTALL_EXPECTED_TIMELINE="systemctl-disable-now
policy-reassert
stop-battery-attempt
stop-battery-attempt
utility-battery-full
utility-fan-auto"
export UNINSTALL_TIMELINE
for stop_fail in 1 0; do
    if [ "$stop_fail" = "1" ]; then
        stop_label="both stop restores fail"
        mode_after_stop="inhibit-charge"
    else
        stop_label="both stop restores succeed"
        mode_after_stop="auto"
    fi
    for poststop_fail in 0 1; do
        case_label="uninstall live policy $stop_label, post-stop battery-full fail=$poststop_fail"
        reset_installer_bat_ok
        reset_systemctl 1
        seed_owned_ec_manifest
        : > "$UNINSTALL_CONTROL_LOG"
        : > "$UNINSTALL_TIMELINE"
        FAKE_UNINSTALL_LIVE_POLICY=1 \
            FAKE_UNINSTALL_STOP_BATTERY_FAIL="$stop_fail" \
            UNINSTALL_POSTSTOP_BATTERY_FAIL="$poststop_fail" run_uninstaller

        if [ "$poststop_fail" = "0" ]; then
            assert_rc_eq 0 "$RUN_RC" "$case_label: rc"
            assert_contains "EC utilities removed." "$RUN_OUT" "$case_label: clean status"
            assert_not_contains "partially removed" "$RUN_OUT" "$case_label: no partial status"
            expected_truth="auto"
        else
            assert_rc_nonzero "$RUN_RC" "$case_label: rc"
            assert_contains "partially removed" "$RUN_OUT" "$case_label: partial status"
            assert_not_contains "EC utilities removed." "$RUN_OUT" "$case_label: no false success"
            assert_contains "Failed to restore automatic battery charging" "$RUN_OUT" "$case_label: battery failure reported"
            expected_truth="$mode_after_stop"
        fi
        assert_eq "$expected_truth" "$(cat "$BAT_DIR/charge_behaviour.truth")" "$case_label: exact final charge truth"
        if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
            fail "$case_label: service unexpectedly still active"
        else
            ok
        fi
        if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] || [ -e "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled" ]; then
            fail "$case_label: service unexpectedly still enabled"
        else
            ok
        fi
        assert_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "$case_label: fan restoration attempted"
        assert_eq "$UNINSTALL_EXPECTED_TIMELINE" "$(cat "$UNINSTALL_TIMELINE")" "$case_label: ordered stop and post-stop timeline"
    done
done

prepare_live_policy_rollback() {
    # Optional $1/$2 = was_enabled/was_active literals (default true/
    # true, the historical enabled+active baseline), $3 = optional
    # exact unit_file_state token (omitted when empty).
    local svc_was_enabled="${1:-true}" svc_was_active="${2:-true}" svc_ufs="${3:-}"
    local svc_json="{\"name\":\"c640-battery-limit.service\",\"component\":\"ec\",\"was_enabled\":$svc_was_enabled,\"was_active\":$svc_was_active"
    if [ -n "$svc_ufs" ]; then
        svc_json="$svc_json,\"unit_file_state\":\"$svc_ufs\""
    fi
    svc_json="$svc_json}"
    reset_installer_bat_ok
    reset_systemctl 1
    mkdir -p "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system"
    touch "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
    local config="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
    local backup_dir="$CROS_ENABLEMENT_BACKUP_DIR/live-policy"
    mkdir -p "$backup_dir"
    printf 'BATTERY_LIMIT=73\n' > "$backup_dir/original"
    printf 'BATTERY_LIMIT=85\n' > "$config"
    # A completed install also records the utility file; seed it (with
    # a restorable backup) so ownership probes see both resources owned.
    cp -p "$UNINSTALL_TARGET" "$backup_dir/utility-original"
    cat > "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << EOF
{"version":"2.0","records":[{"target":"$config","component":"ec","was_existing":true,"backup_path":"$backup_dir/original"},{"target":"$UNINSTALL_TARGET","component":"ec","was_existing":true,"backup_path":"$backup_dir/utility-original"}],"services":[$svc_json],"groups":[]}
EOF
    # Restrict rollback to the sandbox fixture; no host path is in scope.
    export CROS_ENABLEMENT_ALLOWED_PREFIXES="$FAKE_SYSTEMCTL_ROOT/etc/default/ $SANDBOX/installed/"
}

assert_reload_pct_lines() {
    # $1=expected-count $2=expected-pct $3=label. The fake appends
    # one EnvFile pct line per successful system daemon-reload, so
    # line 1 is rollback's internal reload (after file restore) and
    # later lines are uninstall's post-rollback reloads: asserting
    # the first line, the count, and that every line matches proves
    # file-restore < rollback daemon-reload segment ordering.
    local expected_count="$1"
    local expected_pct="$2"
    local label="$3"
    local lines_file="$FAKE_SYSTEMCTL_STATE_DIR/reload-pct-lines"
    local count=0 first="" bad_count="missing-file"
    if [ -f "$lines_file" ]; then
        count="$(grep -c '' "$lines_file" 2> /dev/null || true)"
        first="$(sed -n '1p' "$lines_file" 2> /dev/null || true)"
        bad_count="$(grep -cv "^${expected_pct}$" "$lines_file" 2> /dev/null || true)"
    fi
    assert_eq "$expected_count" "${count:-0}" "$label: reload snapshot count (rollback-internal + post-rollback segments)"
    assert_eq "$expected_pct" "$first" "$label: FIRST reload snapshot (rollback-internal, after file restore)"
    assert_eq 0 "${bad_count:-missing}" "$label: every reload snapshot is the restored pct"
}

# If rollback restores a service that was active before installation, restore
# its backed-up EnvFile first, then reload systemd, enable, and start. The
# restarted policy snapshots the prior 73% limit and remains authoritative:
# there must be no battery-full override after policy-start.
prepare_live_policy_rollback
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_TIMELINE"
FAKE_UNINSTALL_LIVE_POLICY=1 UNINSTALL_POSTSTOP_BATTERY_FAIL=0 run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall live policy rollback: rc"
assert_contains "inhibit-charge" "$(cat "$BAT_DIR/charge_behaviour.truth")" "uninstall live policy rollback: restored policy state is retained"
assert_eq "$UNINSTALL_EXPECTED_TIMELINE
policy-start" "$(cat "$UNINSTALL_TIMELINE")" "uninstall live policy rollback: post-stop restore precedes restarted policy"
assert_eq 73 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "uninstall live policy rollback: fake start snapshots restored prior limit"
rollback_systemctl_log="$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)"
reload_line="$(printf '%s\n' "$rollback_systemctl_log" | grep -n '^systemctl daemon-reload$' | head -n 1 | cut -d: -f1)"
enable_line="$(printf '%s\n' "$rollback_systemctl_log" | grep -n '^systemctl enable c640-battery-limit.service$' | head -n 1 | cut -d: -f1)"
start_line="$(printf '%s\n' "$rollback_systemctl_log" | grep -n '^systemctl start c640-battery-limit.service$' | head -n 1 | cut -d: -f1)"
if [ -n "$reload_line" ] && [ -n "$enable_line" ] && [ -n "$start_line" ] && [ "$reload_line" -lt "$enable_line" ] && [ "$enable_line" -lt "$start_line" ]; then
    ok
else
    fail "uninstall live policy rollback: segment order daemon-reload < enable < start (reload=${reload_line:-none} enable=${enable_line:-none} start=${start_line:-none})"
fi
assert_reload_pct_lines 2 73 "uninstall live policy rollback: reload snapshots (file-restore < rollback daemon-reload < post-rollback reload)"
assert_contains "systemctl enable c640-battery-limit.service" "$rollback_systemctl_log" "uninstall live policy rollback: previously enabled service re-enabled"

assert_service_manifest_state() {
    # $1=present|absent $2=label
    local expected="$1" label="$2" rc=0
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$expected" << 'PY' || rc=$?
import json, os, sys
path, expected = sys.argv[1:]
services = []
if os.path.exists(path):
    with open(path, encoding="utf-8") as stream:
        services = json.load(stream).get("services", [])
present = any(s.get("name") == "c640-battery-limit.service" for s in services)
sys.exit(0 if present == (expected == "present") else 1)
PY
    assert_rc_eq 0 "$rc" "$label"
}

# Tier3 #10 (rewritten for the Phase 3 gate): disable fails before
# any state change and the daemon is still active (enabled+active
# baseline, EnvFile 85 installed / 73 prior). The first uninstall
# aborts at the gate BEFORE restoration and rollback: partial rc, no
# executor invocation, no reload/enable/start/restart argv, EnvFile
# still 85, generation unchanged, records retained, here no pending
# marker (generally battery/fan markers are retained but a preceding
# pending daemon-reload may already have cleared its own marker), and
# stop-then-rerun guidance (rollback did not run, so no
# "unless rollback restored" caveat). Clearing the failure lets a
# second uninstall complete: rollback restores EnvFile 73 before
# reload/enable/start, the fake start snapshots 73 as a NEW
# generation while restoring enabled+active, and the record is
# consumed only then.
unset FAKE_UNINSTALL_LIVE_POLICY UNINSTALL_POSTSTOP_BATTERY_FAIL
prepare_live_policy_rollback
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
export UNINSTALL_TIMELINE="$SANDBOX/uninstall-disable-fail.timeline"
: > "$UNINSTALL_TIMELINE"
gate_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")"
FAKE_SYSTEMCTL_FAIL=disable run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall disable-fail + prior restore: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall disable-fail + prior restore: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall disable-fail + prior restore: no clean status"
assert_contains "could not be proven inactive" "$RUN_OUT" "uninstall disable-fail + prior restore: gate abort disclosed"
assert_contains "sudo systemctl stop c640-battery-limit.service (stop only), then rerun uninstall" "$RUN_OUT" "uninstall disable-fail + prior restore: stop-then-rerun guidance"
assert_contains "disable manually: sudo systemctl disable --now c640-battery-limit.service" "$RUN_OUT" "uninstall disable-fail + prior restore: manual-disable guidance present"
assert_not_contains "unless rollback intentionally restored" "$RUN_OUT" "uninstall disable-fail + prior restore: no rollback caveat (rollback never ran)"
assert_envfile_exact "BATTERY_LIMIT=85" "uninstall disable-fail + prior restore: EnvFile untouched by gate abort (not restored)"
assert_eq "" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall disable-fail + prior restore: no executor invocation logged"
assert_not_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail + prior restore: no rollback daemon-reload"
assert_not_contains "systemctl enable" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail + prior restore: no enable argv"
assert_not_contains "systemctl restart" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail + prior restore: no restart argv"
assert_not_contains "systemctl start" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail + prior restore: no start argv"
assert_eq "$gate_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")" "uninstall disable-fail + prior restore: daemon generation unchanged"
assert_service_manifest_state present "uninstall disable-fail + prior restore: service record retained by gate abort"
assert_contains "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail + prior restore: EnvFile record retained"
assert_not_contains "pending_ec_restoration" "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall disable-fail + prior restore: pending marker unchanged (still absent)"
if [ -e "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service" ] && [ -f "$UNINSTALL_TARGET" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall disable-fail + prior restore: unit/executable/state must be intact after gate abort"
fi
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall disable-fail + prior restore retry: rc"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall disable-fail + prior restore retry: clean status"
assert_envfile_exact "BATTERY_LIMIT=73" "uninstall disable-fail + prior restore retry: EnvFile restored by rollback"
assert_reload_pct_lines 2 73 "uninstall disable-fail + prior restore retry: reload snapshots prove file-restore before rollback daemon-reload"
assert_eq 73 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "uninstall disable-fail + prior restore retry: fake start snapshots restored prior limit"
assert_eq "$((gate_gen_before + 1))" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")" "uninstall disable-fail + prior restore retry: new daemon generation from restored start"
assert_contains "systemctl start c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail + prior restore retry: inactive unit started (new invocation)"
assert_not_contains "systemctl restart" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall disable-fail + prior restore retry: no restart argv for inactive unit"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall disable-fail + prior restore retry: service must be restored enabled+active"
fi
assert_service_manifest_state absent "uninstall disable-fail + prior restore retry: service record consumed only after successful restore"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Phase 3 gate proceed pin: disable --now stops the unit but fails
# before clearing enablement (FAKE_SYSTEMCTL_DISABLE_AFTER_STOP), so
# the final state is proven inactive+dead yet still enabled. With a
# false/false baseline the gate proceeds, restoration and rollback
# run (EnvFile restored to the prior 73), and the both-false backstop
# retains the service record because live UnitFileState=enabled is
# not verified disabled+inactive. A retry with the failure cleared
# disables fully and consumes the retained record.
prepare_live_policy_rollback false false disabled
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
gate_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")"
FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=1
run_uninstaller
FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=0
assert_rc_nonzero "$RUN_RC" "uninstall disable-after-stop false/false: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall disable-after-stop false/false: partial status"
assert_not_contains "could not be proven inactive" "$RUN_OUT" "uninstall disable-after-stop false/false: proven inactive, gate proceeds"
assert_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall disable-after-stop false/false: restoration attempted after gate proceeds"
assert_envfile_exact "BATTERY_LIMIT=73" "uninstall disable-after-stop false/false: EnvFile restored by rollback despite partial disable failure"
assert_service_manifest_state present "uninstall disable-after-stop false/false: both-false backstop retains record while still enabled"
assert_eq "$gate_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen")" "uninstall disable-after-stop false/false: no new invocation (both-false takes no start)"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall disable-after-stop false/false: stop must succeed while enablement remains"
fi
: > "$UNINSTALL_CONTROL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall disable-after-stop false/false retry: rc"
assert_service_manifest_state absent "uninstall disable-after-stop false/false retry: retained record consumed after full disable"
assert_envfile_exact "BATTERY_LIMIT=73" "uninstall disable-after-stop false/false retry: restored EnvFile retained"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall disable-after-stop false/false retry: unit fully disabled+inactive"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# A partial stop can leave runtime enablement too. Retry must remove it
# without stopping the service again and retire the verified record.
prepare_live_policy_rollback false false disabled
rm -f "$FAKE_SYSTEMCTL_STATE_DIR/enabled"
touch "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled"
FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=1
run_uninstaller
FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=0
assert_rc_nonzero "$RUN_RC" "runtime residual retry: partial disable fails"
assert_service_manifest_state present "runtime residual retry: record retained"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "runtime residual retry: reconciliation succeeds"
assert_contains "systemctl disable --runtime c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "runtime residual retry: runtime disable used"
assert_not_contains "disable --now" "$(cat "$FAKE_SYSTEMCTL_LOG")" "runtime residual retry: no repeated stop"
assert_service_manifest_state absent "runtime residual retry: verified record retired"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "runtime residual retry: service disabled and inactive"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# A failed retry must not swallow residual persistent enablement or
# silently turn a runtime-only policy into a permanent one.
prepare_live_policy_rollback true false enabled-runtime
FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=1
run_uninstaller
FAKE_SYSTEMCTL_DISABLE_AFTER_STOP=0
assert_rc_nonzero "$RUN_RC" "runtime retry: partial disable fails"
assert_service_manifest_state present "runtime retry: retains service after partial disable"
: > "$FAKE_SYSTEMCTL_LOG"
FAKE_SYSTEMCTL_FAIL=disable
run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "runtime retry: persistent disable failure is retryable"
assert_contains "systemctl disable c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "runtime retry: clears residual persistent policy"
assert_not_contains "disable --now" "$(cat "$FAKE_SYSTEMCTL_LOG")" "runtime retry: no repeat stop"
assert_service_manifest_state present "runtime retry: retains service after second failure"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "runtime retry: successful reconciliation"
assert_service_manifest_state absent "runtime retry: consumes verified service"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "runtime retry: prior service must be runtime-enabled only and inactive"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Failed reload, enable, or start restoration is partial and retains a valid
# service manifest record. A subsequent uninstall retries successfully and
# consumes that record.
for failed_service_op in daemon-reload enable start; do
    prepare_live_policy_rollback
    FAKE_SYSTEMCTL_FAIL="$failed_service_op"
    : > "$UNINSTALL_CONTROL_LOG"
    : > "$UNINSTALL_TIMELINE"
    FAKE_UNINSTALL_LIVE_POLICY=1 UNINSTALL_POSTSTOP_BATTERY_FAIL=0 run_uninstaller
    FAKE_SYSTEMCTL_FAIL=""
    assert_rc_nonzero "$RUN_RC" "uninstall live policy rollback $failed_service_op failure: rc"
    assert_contains "partially removed" "$RUN_OUT" "uninstall live policy rollback $failed_service_op failure: partial status"
    assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall live policy rollback $failed_service_op failure: no clean status"
    assert_service_manifest_state present "uninstall live policy rollback $failed_service_op failure: valid service record retained"
    assert_contains "fake systemctl $failed_service_op failure" "$RUN_OUT" "uninstall live policy rollback $failed_service_op failure: subprocess stderr included in diagnostic"
    if [ "$failed_service_op" = "daemon-reload" ]; then
        assert_not_contains "systemctl start c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall live policy rollback daemon-reload failure: start not attempted"
    fi
    : > "$FAKE_SYSTEMCTL_LOG"
    : > "$UNINSTALL_CONTROL_LOG"
    : > "$UNINSTALL_TIMELINE"
    run_uninstaller
    assert_rc_eq 0 "$RUN_RC" "uninstall live policy rollback $failed_service_op retry: rc"
    assert_service_manifest_state absent "uninstall live policy rollback $failed_service_op retry: service record consumed"
    assert_contains "systemctl start c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall live policy rollback $failed_service_op retry: service started"
done
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""
unset FAKE_UNINSTALL_LIVE_POLICY UNINSTALL_POSTSTOP_BATTERY_FAIL UNINSTALL_TIMELINE

assert_pending_modes() {
    # $1=expected modes ("battery fan daemon_reload" subset/order) $2=label
    local expected="$1" label="$2" actual=""
    actual="$(
        python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, os, sys
path = sys.argv[1]
modes = ""
if os.path.exists(path):
    with open(path, encoding="utf-8") as stream:
        pending = json.load(stream).get("pending_ec_restoration") or {}
    if isinstance(pending, dict):
        modes = " ".join(m for m in ("battery", "fan", "daemon_reload") if pending.get(m))
print(modes)
PY
    )"
    assert_eq "$expected" "$actual" "$label"
}

# Tier3 #9: live-policy prior service is rollback-restored AND the
# post-stop battery-full fails. Actual truth: partial rc, battery
# pending retained, prior service restored enabled+active, and the
# restored daemon reapplies inhibit-charge as the final fake mode.
prepare_live_policy_rollback
export UNINSTALL_TIMELINE="$SANDBOX/uninstall-livepolicy-poststopfail.timeline"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_TIMELINE"
FAKE_UNINSTALL_LIVE_POLICY=1 UNINSTALL_POSTSTOP_BATTERY_FAIL=1 run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall rollback-restored + post-stop battery-full fail: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall rollback-restored + post-stop battery-full fail: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall rollback-restored + post-stop battery-full fail: no clean status"
assert_contains "Failed to restore automatic battery charging" "$RUN_OUT" "uninstall rollback-restored + post-stop battery-full fail: battery failure reported"
assert_pending_modes "battery" "uninstall rollback-restored + post-stop battery-full fail: battery pending retained"
assert_service_manifest_state absent "uninstall rollback-restored + post-stop battery-full fail: service record consumed by rollback restore"
assert_eq "$UNINSTALL_EXPECTED_TIMELINE
policy-start" "$(cat "$UNINSTALL_TIMELINE")" "uninstall rollback-restored + post-stop battery-full fail: post-stop attempt precedes restarted policy"
assert_eq "inhibit-charge" "$(cat "$BAT_DIR/charge_behaviour.truth" 2> /dev/null || true)" "uninstall rollback-restored + post-stop battery-full fail: final fake mode is daemon-reapplied inhibit-charge"
assert_contains "BATTERY_LIMIT=73" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit")" "uninstall rollback-restored + post-stop battery-full fail: EnvFile restored"
assert_reload_pct_lines 2 73 "uninstall rollback-restored + post-stop battery-full fail: reload snapshots prove file-restore before rollback daemon-reload"
assert_eq 73 "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/pct" 2> /dev/null || true)" "uninstall rollback-restored + post-stop battery-full fail: fake start snapshots restored prior limit"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall rollback-restored + post-stop battery-full fail: restored service must be enabled+active"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""
unset FAKE_UNINSTALL_LIVE_POLICY UNINSTALL_POSTSTOP_BATTERY_FAIL UNINSTALL_TIMELINE

# Pending battery retry with the service record already consumed by
# the Tier3 #9 rollback above: the restored prior service is enabled+
# active but NOT installer-owned anymore, so a retry must not disable
# it on the pending marker alone, must not attempt battery-full while
# the untracked daemon is authoritative, and must keep the pending
# mode with manual stop+rerun remediation. After a manual stop (the
# enablement stays), the rerun completes the pending restoration via
# the checkout script (the ec file record was consumed by the Tier3
# #9 rollback, so the binary at the fixed installed path may be a
# restored pre-install utility and must never be the executor) and
# clears the marker, leaving the restored enablement untouched.
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
for probe in failed incomplete activating deactivating; do
    case "$probe" in
        failed) FAKE_SYSTEMCTL_SHOW_FAIL=1 run_uninstaller ;;
        incomplete) FAKE_SYSTEMCTL_SHOW_OMIT_UNIT_FILE_STATE=1 run_uninstaller ;;
        *)
            rm -f "$FAKE_SYSTEMCTL_STATE_DIR/active"
            touch "$FAKE_SYSTEMCTL_STATE_DIR/$probe"
            run_uninstaller
            rm -f "$FAKE_SYSTEMCTL_STATE_DIR/$probe"
            touch "$FAKE_SYSTEMCTL_STATE_DIR/active"
            ;;
    esac
    assert_rc_nonzero "$RUN_RC" "pending retry $probe: partial"
    assert_contains "could not be proven inactive" "$RUN_OUT" "pending retry $probe: deferred"
    assert_no_battery_unit_verbs "pending retry $probe"
    assert_eq "" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" "$UNINSTALL_CONTROL_LOG")" "pending retry $probe: no hardware changes"
    assert_pending_modes battery "pending retry $probe: retained"
done
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall pending retry active restored daemon: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall pending retry active restored daemon: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall pending retry active restored daemon: no clean status"
assert_not_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall pending retry active restored daemon: no disable on pending alone"
assert_no_battery_unit_verbs "uninstall pending retry active restored daemon"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall pending retry active restored daemon: generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall pending retry active restored daemon: InvocationID unchanged across retry"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall pending retry active restored daemon: restoration not attempted while daemon active"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall pending retry active restored daemon: restoration not attempted via checkout either"
assert_pending_modes "battery" "uninstall pending retry active restored daemon: pending retained"
assert_contains "stop c640-battery-limit.service" "$RUN_OUT" "uninstall pending retry active restored daemon: remediation names manual stop"
assert_contains "rerun uninstall" "$RUN_OUT" "uninstall pending retry active restored daemon: remediation names rerun"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall pending retry active restored daemon: restored service must stay enabled+active"
fi
PATH="$STUB_BIN:$PATH" systemctl stop c640-battery-limit.service
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall pending retry after manual stop: rc"
assert_contains "No installer-owned EC records remain" "$RUN_OUT" "uninstall pending retry after manual stop: qualified banner (service not owned)"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall pending retry after manual stop: no unqualified banner"
assert_not_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall pending retry after manual stop: still no disable"
assert_no_battery_unit_verbs "uninstall pending retry after manual stop"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall pending retry after manual stop: generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall pending retry after manual stop: InvocationID unchanged across retry"
assert_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall pending retry after manual stop: battery restoration attempted via checkout script (pending-only: restored binary never invoked)"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall pending retry after manual stop: restored installed binary NOT invoked as executor"
assert_pending_modes "" "uninstall pending retry after manual stop: pending cleared"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall pending retry after manual stop: enablement untouched (still enabled), service left stopped"
fi

# Fan-only pending variant: same consumed-record shape with only the
# fan mode pending. No disable while the restored daemon is active,
# no fan-auto attempt, pending retained; after a manual stop the
# rerun attempts fan-auto only and clears the marker.
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, sys
data = {
    "version": "2.0", "records": [], "services": [], "groups": [],
    "pending_ec_restoration": {"fan": True},
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
PATH="$STUB_BIN:$PATH" systemctl start c640-battery-limit.service
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall fan-only pending retry active daemon: rc"
assert_not_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry active daemon: no disable on pending alone"
assert_no_battery_unit_verbs "uninstall fan-only pending retry active daemon"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall fan-only pending retry active daemon: generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall fan-only pending retry active daemon: InvocationID unchanged across retry"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry active daemon: fan restoration not attempted while daemon active"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry active daemon: fan restoration not attempted via checkout either"
assert_pending_modes "fan" "uninstall fan-only pending retry active daemon: pending retained"
assert_contains "stop c640-battery-limit.service" "$RUN_OUT" "uninstall fan-only pending retry active daemon: remediation names manual stop"
PATH="$STUB_BIN:$PATH" systemctl stop c640-battery-limit.service
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall fan-only pending retry after manual stop: rc"
assert_not_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: still no disable"
assert_no_battery_unit_verbs "uninstall fan-only pending retry after manual stop"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: InvocationID unchanged across retry"
assert_contains "fan-auto" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: fan restoration attempted via checkout script (pending-only)"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: restored installed binary NOT invoked as executor"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: cleared battery mode not attempted via installed utility"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall fan-only pending retry after manual stop: cleared battery mode not attempted via checkout"
assert_pending_modes "" "uninstall fan-only pending retry after manual stop: pending cleared"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall fan-only pending retry after manual stop: enablement untouched (still enabled), service left stopped"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

assert_pending_marker_absent() {
    # $1=label
    local label="$1" rc=0
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY' || rc=$?
import json, os, sys
path = sys.argv[1]
if not os.path.exists(path):
    sys.exit(0)
with open(path, encoding="utf-8") as stream:
    data = json.load(stream)
sys.exit(0 if "pending_ec_restoration" not in data else 1)
PY
    assert_rc_eq 0 "$rc" "$label"
}

assert_ec_file_record_count() {
    # $1=expected $2=label
    local expected="$1" label="$2" actual=""
    actual="$(
        python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, os, sys
path = sys.argv[1]
count = -1
if os.path.exists(path):
    with open(path, encoding="utf-8") as stream:
        records = json.load(stream).get("records", [])
    count = sum(1 for r in records if isinstance(r, dict) and r.get("component") == "ec")
print(count)
PY
    )"
    assert_eq "$expected" "$actual" "$label"
}

# Combined pending (battery|fan + daemon_reload) with the service
# record already consumed and the prior policy restored (73% fixture
# lineage above): the early daemon-reload attempt clears ONLY the
# daemon_reload marker; the hardware mode is retained while the
# untracked restored daemon is active (no disable/stop/start/restart,
# generation/InvocationID unchanged), and after a manual stop the
# rerun completes the hardware restoration via the checkout script
# (pending-only executor rule) and clears everything.
seed_pending_only() {
    # $1=pending JSON object literal
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$1" << 'PY'
import json, sys
mp, modes = sys.argv[1:]
data = {
    "version": "2.0", "records": [], "services": [], "groups": [],
    "pending_ec_restoration": json.loads(modes),
}
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
}

# Leg 1: early reload FAILS while the restored daemon is active:
# both pending modes are retained, nothing touches the unit.
seed_pending_only '{"battery": true, "daemon_reload": true}'
PATH="$STUB_BIN:$PATH" systemctl start c640-battery-limit.service
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
FAKE_SYSTEMCTL_FAIL=daemon-reload run_uninstaller
FAKE_SYSTEMCTL_FAIL=""
assert_rc_nonzero "$RUN_RC" "uninstall combined battery+reload pending (reload fails, daemon active): rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall combined battery+reload pending (reload fails, daemon active): partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall combined battery+reload pending (reload fails, daemon active): no clean status"
assert_contains "Pending daemon-reload could not be completed early" "$RUN_OUT" "uninstall combined battery+reload pending (reload fails, daemon active): early reload failure named"
assert_pending_modes "battery daemon_reload" "uninstall combined battery+reload pending (reload fails, daemon active): both modes retained"
assert_no_battery_unit_verbs "uninstall combined battery+reload pending (reload fails, daemon active)"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall combined battery+reload pending (reload fails, daemon active): generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall combined battery+reload pending (reload fails, daemon active): InvocationID unchanged across retry"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending (reload fails, daemon active): no battery-full via installed utility"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending (reload fails, daemon active): no battery-full via checkout"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall combined battery+reload pending (reload fails, daemon active): restored service must stay enabled+active"
fi

# Leg 2: early reload SUCCEEDS while the restored daemon is active:
# only the daemon_reload marker clears; battery stays pending.
seed_pending_only '{"battery": true, "daemon_reload": true}'
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall combined battery+reload pending (daemon active): rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall combined battery+reload pending (daemon active): partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall combined battery+reload pending (daemon active): no clean status"
assert_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending (daemon active): early reload attempted"
assert_pending_modes "battery" "uninstall combined battery+reload pending (daemon active): reload marker cleared early, battery retained"
assert_no_battery_unit_verbs "uninstall combined battery+reload pending (daemon active)"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall combined battery+reload pending (daemon active): generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall combined battery+reload pending (daemon active): InvocationID unchanged across retry"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending (daemon active): no battery-full via installed utility"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending (daemon active): no battery-full via checkout"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall combined battery+reload pending (daemon active): restored service must stay enabled+active"
fi

# Leg 3: after a manual stop, the combined retry clears both modes:
# early reload, battery-full via the checkout script only, marker gone.
PATH="$STUB_BIN:$PATH" systemctl stop c640-battery-limit.service
seed_pending_only '{"battery": true, "daemon_reload": true}'
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall combined battery+reload pending after manual stop: rc"
assert_contains "No installer-owned EC records remain" "$RUN_OUT" "uninstall combined battery+reload pending after manual stop: qualified banner"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall combined battery+reload pending after manual stop: no unqualified banner"
assert_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending after manual stop: reload attempted"
assert_no_battery_unit_verbs "uninstall combined battery+reload pending after manual stop"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall combined battery+reload pending after manual stop: generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall combined battery+reload pending after manual stop: InvocationID unchanged across retry"
assert_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending after manual stop: battery-full via checkout script"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined battery+reload pending after manual stop: restored installed binary NOT invoked"
assert_pending_modes "" "uninstall combined battery+reload pending after manual stop: all pending cleared"
assert_pending_marker_absent "uninstall combined battery+reload pending after manual stop: marker removed"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall combined battery+reload pending after manual stop: enablement untouched, service left stopped"
fi

# Leg 4: fan + daemon_reload combined, daemon active: reload marker
# clears early, fan stays pending, unit untouched, generation fixed.
seed_pending_only '{"fan": true, "daemon_reload": true}'
PATH="$STUB_BIN:$PATH" systemctl start c640-battery-limit.service
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
retry_inv_before="$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall combined fan+reload pending (daemon active): rc"
assert_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall combined fan+reload pending (daemon active): early reload attempted"
assert_pending_modes "fan" "uninstall combined fan+reload pending (daemon active): reload marker cleared early, fan retained"
assert_no_battery_unit_verbs "uninstall combined fan+reload pending (daemon active)"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall combined fan+reload pending (daemon active): generation unchanged across retry"
assert_eq "$retry_inv_before" "$(cat "$FAKE_RUNTIME_ROOT/invocation" 2> /dev/null || true)" "uninstall combined fan+reload pending (daemon active): InvocationID unchanged across retry"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined fan+reload pending (daemon active): no fan-auto via installed utility"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_REPO_CONTROL_LOG" 2> /dev/null || true)" "uninstall combined fan+reload pending (daemon active): no fan-auto via checkout"
PATH="$STUB_BIN:$PATH" systemctl stop c640-battery-limit.service

# Pending-only with NEITHER executor available: the restored binary
# at the fixed path must not be invoked, the checkout is missing, so
# pending is retained with checkout/reinstall guidance and rc 1.
seed_pending_only '{"battery": true}'
mv "$UNINSTALL_REPO/scripts/c640-ec-control.sh" "$SANDBOX/repo-control.stub.bak"
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
retry_gen_before="$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)"
run_uninstaller
mv "$SANDBOX/repo-control.stub.bak" "$UNINSTALL_REPO/scripts/c640-ec-control.sh"
chmod +x "$UNINSTALL_REPO/scripts/c640-ec-control.sh"
assert_rc_nonzero "$RUN_RC" "uninstall pending-only no executor: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall pending-only no executor: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall pending-only no executor: no clean status"
assert_contains "was not invoked" "$RUN_OUT" "uninstall pending-only no executor: restored binary non-invocation disclosed"
assert_contains "rerun uninstall from a checkout" "$RUN_OUT" "uninstall pending-only no executor: checkout retry guidance"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG" 2> /dev/null || true)" "uninstall pending-only no executor: restored installed binary NOT invoked"
assert_pending_modes "battery" "uninstall pending-only no executor: pending retained for retry"
assert_eq "$retry_gen_before" "$(cat "$FAKE_SYSTEMCTL_STATE_DIR/gen" 2> /dev/null || true)" "uninstall pending-only no executor: generation unchanged"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

seed_unresolved_manifest() {
    # $1=include_service(0/1) $2=was_enabled(true/false) $3=was_active
    # $4=unit_file_state or __omit__. Seeds one ec file record whose
    # recorded backup is missing, so deferred rollback cannot restore it.
    local include_service="$1" was_enabled="$2" was_active="$3" unit_file_state="$4"
    UNRESOLVED_TARGET="$FAKE_SYSTEMCTL_ROOT/etc/default/c640-unresolved-test.conf"
    mkdir -p "$(dirname "$UNRESOLVED_TARGET")"
    printf 'CUSTOM\n' > "$UNRESOLVED_TARGET"
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$UNRESOLVED_TARGET" \
        "$CROS_ENABLEMENT_BACKUP_DIR/missing/original" "$include_service" \
        "$was_enabled" "$was_active" "$unit_file_state" << 'PY'
import json, sys
mp, target, backup, include_service, was_enabled, was_active, unit_file_state = sys.argv[1:]
service = {
    "name": "c640-battery-limit.service", "component": "ec",
    "was_enabled": was_enabled == "true", "was_active": was_active == "true",
}
if unit_file_state != "__omit__":
    service["unit_file_state"] = unit_file_state
data = {
    "version": "2.0",
    "records": [{
        "target": target, "component": "ec", "was_existing": True,
        "backup_path": backup,
    }],
    "services": [service] if include_service == "1" else [],
    "groups": [],
}
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
    export CROS_ENABLEMENT_ALLOWED_PREFIXES="$FAKE_SYSTEMCTL_ROOT/etc/default/"
}

# An existing non-executable fixed target is a partial failure whose modes
# are persisted as pending; the next uninstall retries them via the
# checkout script. A genuinely absent target with no pending marker is
# still allowed after the utility has been removed and for repeated
# uninstall.
reset_installer_bat_ok
reset_systemctl 0 0 0
cp "$UNINSTALL_TARGET" "$SANDBOX/uninstall-target.stub.bak"
chmod -x "$UNINSTALL_TARGET"
seed_owned_ec_manifest
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall non-executable installed utility: rc"
assert_contains "exists but is not executable" "$RUN_OUT" "uninstall non-executable installed utility: diagnosis"
assert_contains "battery-full and fan-auto restoration could not run" "$RUN_OUT" "uninstall non-executable installed utility (#13): combined battery+fan failure string"
assert_contains "do not retry battery-full; otherwise stop c640-battery-limit.service before retrying battery restoration: sudo ./scripts/c640-ec-control.sh battery-full, then rerun uninstall" "$RUN_OUT" "uninstall non-executable installed utility (#13): battery failure flag remediation"
assert_contains "retry fan restoration with ectool available to sudo: sudo ./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall non-executable installed utility (#13): fan failure flag remediation"
assert_contains "./scripts/c640-ec-control.sh battery-full" "$RUN_OUT" "uninstall non-executable installed utility: battery guidance"
assert_contains "./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall non-executable installed utility: guidance"
assert_pending_modes "battery fan" "uninstall non-executable installed utility: pending marker persisted"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall non-executable installed utility: no clean status"
chmod +x "$UNINSTALL_TARGET"
rm -f "$UNINSTALL_TARGET"
rm -f "$UNINSTALL_REPO/repo-control-fail" "$UNINSTALL_REPO/repo-ectool-missing"
: > "$UNINSTALL_REPO_CONTROL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall pending retry via checkout script: rc"
assert_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall pending retry via checkout script: battery attempted"
assert_contains "fan-auto" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall pending retry via checkout script: fan attempted"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall pending retry via checkout script: clean removal after clearing pending"
assert_pending_marker_absent "uninstall pending retry via checkout script: marker removed"
: > "$UNINSTALL_REPO_CONTROL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall absent installed utility: tolerated"
assert_contains "is absent; skipping battery-full and fan-auto restoration (safe for repeated uninstall or after the utility has been removed)." "$RUN_OUT" "uninstall absent installed utility: explicit skip"
assert_contains "No installer-owned EC records remain" "$RUN_OUT" "uninstall absent utility: qualified repeated-uninstall banner"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall absent utility: no unqualified removed claim"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall repeated absent installed utility: tolerated"
cp "$SANDBOX/uninstall-target.stub.bak" "$UNINSTALL_TARGET"
chmod +x "$UNINSTALL_TARGET"

# GH-P2-1 (tools-only): an unresolved ec file record with no service
# record at all is an independent partial condition.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_unresolved_manifest 0 false false __omit__
: > "$UNINSTALL_CONTROL_LOG"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall unresolved tools-only: rc"
assert_contains "Unresolved ec file records remain (1)" "$RUN_OUT" "uninstall unresolved tools-only: diagnostic names count/component"
assert_contains "resolve retained EC file/service records" "$RUN_OUT" "uninstall unresolved tools-only: rollback remediation"
assert_contains "partially removed" "$RUN_OUT" "uninstall unresolved tools-only: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall unresolved tools-only: no clean status"
assert_not_contains "Rollback for component [ec] finished!" "$RUN_OUT" "uninstall unresolved tools-only: no rollback success claim"
assert_ec_file_record_count 1 "uninstall unresolved tools-only: file record retained"
assert_eq "CUSTOM" "$(cat "$UNRESOLVED_TARGET")" "uninstall unresolved tools-only: original file left intact"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# GH-P2-1 (disabled+inactive prior service): unresolved records still
# make the deferred rollback partial even though no service restore runs.
reset_installer_bat_ok
reset_systemctl 0 0 1
seed_unresolved_manifest 1 false false __omit__
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall unresolved disabled+inactive service: rc"
assert_contains "Unresolved ec file records remain (1)" "$RUN_OUT" "uninstall unresolved disabled+inactive service: diagnostic"
assert_contains "partially removed" "$RUN_OUT" "uninstall unresolved disabled+inactive service: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall unresolved disabled+inactive service: no clean status"
assert_ec_file_record_count 1 "uninstall unresolved disabled+inactive service: file record retained"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# GH-P2-1 (enabled+active prior service): existing semantics retained —
# the service record is kept and not restored while files are unresolved.
reset_installer_bat_ok
reset_systemctl 1
seed_unresolved_manifest 1 true true enabled
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall unresolved enabled+active service: rc"
assert_contains "Unresolved ec file records remain (1)" "$RUN_OUT" "uninstall unresolved enabled+active service: diagnostic"
assert_contains "Service state for c640-battery-limit.service not restored: unresolved ec file records remain" "$RUN_OUT" "uninstall unresolved enabled+active service: service restore deferred"
assert_contains "partially removed" "$RUN_OUT" "uninstall unresolved enabled+active service: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall unresolved enabled+active service: no clean status"
assert_ec_file_record_count 1 "uninstall unresolved enabled+active service: file record retained"
assert_service_manifest_state present "uninstall unresolved enabled+active service: service record retained"
if [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ] && [ ! -e "$FAKE_SYSTEMCTL_STATE_DIR/runtime-enabled" ]; then
    ok
else
    fail "uninstall unresolved enabled+active service: service must not be re-enabled/started while unresolved"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Legacy unit_file_state (m3): a boolean-only record (no unit_file_state
# key, as seeded by prepare_live_policy_rollback) for a previously
# enabled+active service accepts a static UnitFileState instead of
# requiring the synthesised exact "enabled".
prepare_live_policy_rollback
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE=static run_uninstaller
FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE=""
assert_rc_eq 0 "$RUN_RC" "uninstall legacy static service restore: rc"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall legacy static service restore: clean status"
assert_service_manifest_state absent "uninstall legacy static service restore: service record consumed"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Pending persistence (M2): both modes fail on the first uninstall, the
# marker survives rollback consuming the installed-utility record, the
# checkout script clears battery on retry while fan (no ectool) stays
# pending, and a third run with ectool clears everything.
reset_installer_bat_ok
reset_systemctl 0 0 0
cp "$UNINSTALL_TARGET" "$SANDBOX/uninstall-target.stub.bak"
rm -f "$UNINSTALL_REPO/repo-control-fail" "$UNINSTALL_REPO/repo-ectool-missing"
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$UNINSTALL_TARGET" << 'PY'
import json, sys
mp, target = sys.argv[1:]
data = {
    "version": "2.0",
    "records": [{
        "target": target, "component": "ec", "was_existing": False,
        "backup_path": "",
    }],
    "services": [], "groups": [],
}
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/installed/"
: > "$UNINSTALL_CONTROL_LOG"
UNINSTALL_CONTROL_FAIL=all run_uninstaller
unset UNINSTALL_CONTROL_FAIL
assert_rc_nonzero "$RUN_RC" "uninstall pending first failure: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall pending first failure: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall pending first failure: no clean status"
assert_pending_modes "battery fan" "uninstall pending first failure: marker persisted before rollback"
if [ ! -e "$UNINSTALL_TARGET" ]; then
    ok
else
    fail "uninstall pending first failure: utility file record must be consumed by rollback"
fi
assert_contains "./scripts/c640-ec-control.sh battery-full" "$RUN_OUT" "uninstall pending first failure: battery guidance"
assert_contains "./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall pending first failure: fan guidance"
touch "$UNINSTALL_REPO/repo-ectool-missing"
: > "$UNINSTALL_REPO_CONTROL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall pending retry fan missing ectool: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall pending retry fan missing ectool: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall pending retry fan missing ectool: no clean status"
assert_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall pending retry fan missing ectool: battery attempted via checkout script"
assert_contains "fan-auto" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall pending retry fan missing ectool: fan attempted via checkout script"
assert_pending_modes "fan" "uninstall pending retry fan missing ectool: battery cleared, fan remains pending"
assert_contains "./scripts/c640-ec-control.sh fan-auto" "$RUN_OUT" "uninstall pending retry fan missing ectool: fan-only remediation"
assert_contains "ectool available to sudo" "$RUN_OUT" "uninstall pending retry fan missing ectool: ectool dependency guidance"
assert_not_contains "./scripts/c640-ec-control.sh battery-full" "$RUN_OUT" "uninstall pending retry fan missing ectool: no battery remediation"
rm -f "$UNINSTALL_REPO/repo-ectool-missing"
: > "$UNINSTALL_REPO_CONTROL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall pending retry with ectool: rc"
assert_contains "fan-auto" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall pending retry with ectool: fan attempted via checkout script"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall pending retry with ectool: cleared battery mode not re-attempted"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall pending retry with ectool: clean status after clearing all pending"
assert_pending_modes "" "uninstall pending retry with ectool: no pending modes remain"
assert_pending_marker_absent "uninstall pending retry with ectool: marker removed"
cp "$SANDBOX/uninstall-target.stub.bak" "$UNINSTALL_TARGET"
chmod +x "$UNINSTALL_TARGET"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Pending daemon-reload (M2): the deferred rollback reload succeeds but
# the shell reload after rollback fails; the retry reloads early and
# succeeds without disabling the restored service.
prepare_live_policy_rollback
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_DAEMON_RELOAD_FAIL_ON=2 run_uninstaller
FAKE_SYSTEMCTL_DAEMON_RELOAD_FAIL_ON=""
assert_rc_nonzero "$RUN_RC" "uninstall daemon-reload pending: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall daemon-reload pending: partial status"
assert_contains "sudo systemctl daemon-reload" "$RUN_OUT" "uninstall daemon-reload pending: reload guidance"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall daemon-reload pending: no clean status"
assert_pending_modes "daemon_reload" "uninstall daemon-reload pending: marker persisted"
assert_service_manifest_state absent "uninstall daemon-reload pending: service record consumed by successful rollback"
assert_contains "BATTERY_LIMIT=73" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit")" "uninstall daemon-reload pending: EnvFile restored by rollback"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall daemon-reload pending: restored service must be enabled+active after rollback"
fi
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall daemon-reload pending retry: rc"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall daemon-reload pending retry: clean status"
assert_contains "systemctl daemon-reload" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall daemon-reload pending retry: reload attempted"
assert_not_contains "systemctl disable" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall daemon-reload pending retry: service not disabled"
assert_pending_marker_absent "uninstall daemon-reload pending retry: marker removed"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall daemon-reload pending retry: restored service state must be preserved"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Daemon-reload-only pending plus a remaining ec group record must
# NOT take the early clean return: the plugdev group removal is still
# owed. The fall-through runs the strict group removal; when gpasswd
# fails the run is partial (group record retained for retry — the
# record itself is the retry state, and the already-completed reload
# marker is cleared). A retry with gpasswd working completes cleanly
# without touching the restored service.
reset_installer_bat_ok
reset_systemctl 1
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, sys
data = {
    "version": "2.0", "records": [], "services": [],
    "groups": [{
        "group": "plugdev", "user": "c640-sandbox-user",
        "component": "ec", "was_member": False,
    }],
    "pending_ec_restoration": {"daemon_reload": True},
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
: > "$FAKE_SYSTEMCTL_LOG"
: > "$UNINSTALL_CONTROL_LOG"
FAKE_GPASSWD_FAIL=1 run_uninstaller
FAKE_GPASSWD_FAIL=0
assert_rc_nonzero "$RUN_RC" "uninstall daemon-only pending with group record gpasswd failure: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall daemon-only pending with group record gpasswd failure: partial status"
assert_contains "gpasswd -d" "$RUN_OUT" "uninstall daemon-only pending with group record gpasswd failure: group remediation"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall daemon-only pending with group record gpasswd failure: no clean status"
assert_not_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall daemon-only pending with group record gpasswd failure: service not disabled"
assert_contains '"group": "plugdev"' "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall daemon-only pending with group record gpasswd failure: group record retained"
assert_pending_modes "" "uninstall daemon-only pending with group record gpasswd failure: completed reload marker cleared (group record is the retry state)"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall daemon-only pending with group record gpasswd failure: service must stay enabled+active"
fi
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall daemon-only pending with group record retry: rc"
assert_pending_marker_absent "uninstall daemon-only pending with group record retry: marker absent"
assert_not_contains '"plugdev"' "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall daemon-only pending with group record retry: group record consumed"
assert_not_contains "systemctl disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG" 2> /dev/null || true)" "uninstall daemon-only pending with group record retry: service untouched"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall daemon-only pending with group record retry: service must stay enabled+active"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# Regression: daemon_reload-only pending with a malformed manifest
# (records is a non-list) must not take the daemon-reload-only early
# return. Only rc=1 ("no ec records/services") qualifies; the rc=2
# classification falls through to the normal flow, which fails in
# rollback, and the marker is not cleared.
reset_installer_bat_ok
reset_systemctl 0 0 0
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, sys
data = {
    "version": "2.0", "records": {"unexpected": True}, "services": [],
    "groups": [], "pending_ec_restoration": {"daemon_reload": True},
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall daemon-only pending malformed manifest: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall daemon-only pending malformed manifest: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall daemon-only pending malformed manifest: no clean status"
assert_pending_modes "daemon_reload" "uninstall daemon-only pending malformed manifest: marker not cleared via early-return path"

# Corrupt manifest + failing restorations: the pre-rollback marker
# persist fails closed without wiping or modifying the corrupt bytes.
reset_installer_bat_ok
reset_systemctl 0 0 0
printf 'not json\n' > "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
cp "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$SANDBOX/corrupt-manifest-before.json"
: > "$UNINSTALL_CONTROL_LOG"
UNINSTALL_CONTROL_FAIL=all run_uninstaller
unset UNINSTALL_CONTROL_FAIL
assert_rc_nonzero "$RUN_RC" "uninstall corrupt manifest failing restoration: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall corrupt manifest failing restoration: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall corrupt manifest failing restoration: no clean status"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall corrupt manifest failing restoration: no restoration attempted on unproven ownership"
if cmp -s "$SANDBOX/corrupt-manifest-before.json" "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"; then
    ok
else
    fail "uninstall corrupt manifest failing restoration: corrupt manifest bytes must be unchanged"
fi

# Legacy negative (m3): a boolean-only enabled record whose deferred
# restore reports UnitFileState=masked is outside the accepted rc-0
# class, so restore is partial and the service record is retained.
prepare_live_policy_rollback
: > "$UNINSTALL_CONTROL_LOG"
FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE=masked run_uninstaller
FAKE_SYSTEMCTL_UNIT_FILE_STATE_OVERRIDE=""
assert_rc_nonzero "$RUN_RC" "uninstall legacy masked service restore: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall legacy masked service restore: partial status"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall legacy masked service restore: no clean status"
assert_service_manifest_state present "uninstall legacy masked service restore: service record retained"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# GH-P2-2: two successive uninstalls after a successful prior-policy
# restore. The first (owned) uninstall restores the pre-existing unit,
# utility, and EnvFile and re-establishes the service enabled+active.
# The second run owns nothing, so it must leave the restored
# service/utility untouched (no disable, no battery-full/fan-auto).
reset_installer_bat_ok
reset_systemctl 1
PRIOR_POLICY_DIR="$CROS_ENABLEMENT_BACKUP_DIR/prior-policy"
mkdir -p "$PRIOR_POLICY_DIR" "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system"
printf 'PRIOR-UNIT\n' > "$PRIOR_POLICY_DIR/unit-original"
printf 'PRIOR-UNIT\n' > "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
printf '#!/usr/bin/env bash\necho prior-utility\n' > "$PRIOR_POLICY_DIR/utility-original"
chmod +x "$PRIOR_POLICY_DIR/utility-original"
printf 'BATTERY_LIMIT=73\n' > "$PRIOR_POLICY_DIR/env-original"
printf 'BATTERY_LIMIT=85\n' > "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit"
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" \
    "$UNINSTALL_TARGET" "$PRIOR_POLICY_DIR/utility-original" \
    "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service" \
    "$PRIOR_POLICY_DIR/unit-original" \
    "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit" \
    "$PRIOR_POLICY_DIR/env-original" << 'PY'
import json, sys
mp, util_t, util_b, unit_t, unit_b, env_t, env_b = sys.argv[1:]
data = {
    "version": "2.0",
    "records": [
        {"target": util_t, "component": "ec", "was_existing": True, "backup_path": util_b},
        {"target": unit_t, "component": "ec", "was_existing": True, "backup_path": unit_b},
        {"target": env_t, "component": "ec", "was_existing": True, "backup_path": env_b},
    ],
    "services": [{
        "name": "c640-battery-limit.service", "component": "ec",
        "was_enabled": True, "was_active": True, "unit_file_state": "enabled",
    }],
    "groups": [],
}
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$FAKE_SYSTEMCTL_ROOT/etc/ $SANDBOX/installed/"
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall prior-policy first: rc"
assert_contains "EC utilities removed." "$RUN_OUT" "uninstall prior-policy first: owned unqualified banner"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall prior-policy first: restored service must be enabled+active"
fi
assert_eq "PRIOR-UNIT" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service")" "uninstall prior-policy first: unit file restored"
assert_contains "BATTERY_LIMIT=73" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/default/c640-battery-limit")" "uninstall prior-policy first: EnvFile restored"
assert_contains "prior-utility" "$(cat "$UNINSTALL_TARGET")" "uninstall prior-policy first: utility restored"
: > "$UNINSTALL_CONTROL_LOG"
: > "$UNINSTALL_REPO_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall prior-policy second: rc"
assert_contains "No installer-owned EC records remain" "$RUN_OUT" "uninstall prior-policy second: qualified banner"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall prior-policy second: no unqualified banner"
assert_not_contains "disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall prior-policy second: no disable of restored service"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall prior-policy second: no battery-full via restored utility"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall prior-policy second: no fan-auto via restored utility"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_REPO_CONTROL_LOG")" "uninstall prior-policy second: no battery-full via checkout script"
assert_not_contains "prior-utility" "$RUN_OUT" "uninstall prior-policy second: restored utility not invoked"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall prior-policy second: restored service must stay enabled+active"
fi
assert_eq "PRIOR-UNIT" "$(cat "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service")" "uninstall prior-policy second: unit file left intact"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# GH-P2-2 tools-only: owned utility record, pre-existing untracked
# active+enabled battery service. Uninstall removes the utility but
# must not disable the service, and skips restoration because the
# untracked running daemon remains authoritative.
reset_installer_bat_ok
reset_systemctl 1
mkdir -p "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system"
printf 'UNTRACKED-UNIT\n' > "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
cp -p "$UNINSTALL_TARGET" "$SANDBOX/tools-only-stub.bak"
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$UNINSTALL_TARGET" << 'PY'
import json, sys
mp, target = sys.argv[1:]
data = {
    "version": "2.0",
    "records": [{
        "target": target, "component": "ec", "was_existing": False,
        "backup_path": "",
    }],
    "services": [], "groups": [],
}
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/installed/"
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall tools-only untracked service: rc"
assert_contains "No installer-owned EC records remain" "$RUN_OUT" "uninstall tools-only untracked service: qualified banner"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall tools-only untracked service: no unqualified banner"
assert_not_contains "disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall tools-only untracked service: service not disabled"
assert_contains "remains authoritative" "$RUN_OUT" "uninstall tools-only untracked service: active-daemon rationale logged"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall tools-only untracked service: restoration skipped (daemon authoritative)"
assert_not_contains "fan-auto" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall tools-only untracked service: fan restoration skipped with battery"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall tools-only untracked service: service must stay enabled+active"
fi
if [ ! -e "$UNINSTALL_TARGET" ]; then
    ok
else
    fail "uninstall tools-only untracked service: owned utility must be removed"
fi
cp -p "$SANDBOX/tools-only-stub.bak" "$UNINSTALL_TARGET"
chmod +x "$UNINSTALL_TARGET"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# GH-P2-2/m6 missing manifest with EC paths present: ownership is
# unproven, so nothing is disabled/restored and the result is partial
# with manual guidance.
reset_installer_bat_ok
reset_systemctl 1
mkdir -p "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system"
printf 'UNTRACKED-UNIT\n' > "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
rm -f "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall missing manifest with paths present: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall missing manifest with paths present: partial status"
assert_contains "sudo systemctl disable --now c640-battery-limit.service" "$RUN_OUT" "uninstall missing manifest with paths present: manual guidance"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall missing manifest with paths present: no clean status"
assert_not_contains "disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall missing manifest with paths present: no disable invoked"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall missing manifest with paths present: no restoration invoked"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall missing manifest with paths present: service must stay enabled+active"
fi

# GH-P2-2/m6 missing manifest with nothing present: qualified no-op.
reset_installer_bat_ok
reset_systemctl 0 0 0
cp -p "$UNINSTALL_TARGET" "$SANDBOX/missing-noop-stub.bak"
rm -f "$UNINSTALL_TARGET"
rm -f "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
run_uninstaller
assert_rc_eq 0 "$RUN_RC" "uninstall missing manifest nothing present: rc"
assert_contains "No install manifest" "$RUN_OUT" "uninstall missing manifest nothing present: honest no-op log"
assert_contains "nothing was removed by this uninstall" "$RUN_OUT" "uninstall missing manifest nothing present: nothing-removed claim only"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall missing manifest nothing present: no unqualified banner"
cp -p "$SANDBOX/missing-noop-stub.bak" "$UNINSTALL_TARGET"
chmod +x "$UNINSTALL_TARGET"

# GH-P2-2 malformed manifest: ownership unproven; no disable/restore
# mutation and a fail-closed partial via rollback.
reset_installer_bat_ok
reset_systemctl 1
mkdir -p "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system"
printf 'UNTRACKED-UNIT\n' > "$FAKE_SYSTEMCTL_ROOT/etc/systemd/system/c640-battery-limit.service"
printf 'not json\n' > "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller
assert_rc_nonzero "$RUN_RC" "uninstall malformed manifest: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall malformed manifest: partial status"
assert_contains "Could not prove EC ownership" "$RUN_OUT" "uninstall malformed manifest: ownership guidance"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall malformed manifest: no clean status"
assert_not_contains "disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall malformed manifest: no disable invoked"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall malformed manifest: no restoration invoked"
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ]; then
    ok
else
    fail "uninstall malformed manifest: service must stay enabled+active"
fi

# m10 dry-run: dry-run-specific banner and no mutations at all.
reset_installer_bat_ok
reset_systemctl 1
seed_owned_ec_manifest
cp "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$SANDBOX/dry-run-manifest-before.json"
: > "$UNINSTALL_CONTROL_LOG"
: > "$FAKE_SYSTEMCTL_LOG"
run_uninstaller_dryrun
assert_rc_eq 0 "$RUN_RC" "uninstall dry-run: rc"
assert_contains "Dry run complete; nothing was removed." "$RUN_OUT" "uninstall dry-run: dry-run banner"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall dry-run: no removed claim"
assert_not_contains "disable --now c640-battery-limit.service" "$(cat "$FAKE_SYSTEMCTL_LOG")" "uninstall dry-run: no disable"
assert_not_contains "battery-full" "$(cat "$UNINSTALL_CONTROL_LOG")" "uninstall dry-run: no restoration"
if cmp -s "$SANDBOX/dry-run-manifest-before.json" "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"; then
    ok
else
    fail "uninstall dry-run: manifest must be unchanged"
fi
if [ ! -s "$FAKE_SYSTEMCTL_LOG" ]; then
    ok
else
    fail "uninstall dry-run: systemctl argv log must be empty"
fi
if [ -e "$FAKE_SYSTEMCTL_STATE_DIR/enabled" ] && [ -e "$FAKE_SYSTEMCTL_STATE_DIR/active" ] && [ -e "$UNINSTALL_TARGET" ]; then
    ok
else
    fail "uninstall dry-run: service and utility must remain"
fi
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

# m10 plugdev: a gpasswd -d failure propagates to a partial result
# with the retained group record named for retry.
reset_installer_bat_ok
reset_systemctl 0 0 0
seed_owned_ec_manifest
python3 - "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" << 'PY'
import json, sys
mp = sys.argv[1]
with open(mp, encoding="utf-8") as f:
    data = json.load(f)
data.setdefault("groups", []).append({
    "group": "plugdev", "user": "c640-sandbox-user",
    "component": "ec", "was_member": False,
})
with open(mp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY
FAKE_GPASSWD_FAIL=1
run_uninstaller
FAKE_GPASSWD_FAIL=0
assert_rc_nonzero "$RUN_RC" "uninstall plugdev gpasswd failure: rc"
assert_contains "partially removed" "$RUN_OUT" "uninstall plugdev gpasswd failure: partial status"
assert_contains "plugdev" "$RUN_OUT" "uninstall plugdev gpasswd failure: group remediation"
assert_contains "gpasswd -d" "$RUN_OUT" "uninstall plugdev gpasswd failure: retry command named"
assert_not_contains "EC utilities removed." "$RUN_OUT" "uninstall plugdev gpasswd failure: no clean status"
assert_contains '"group": "plugdev"' "$(cat "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json")" "uninstall plugdev gpasswd failure: group record retained"
export CROS_ENABLEMENT_ALLOWED_PREFIXES=""

echo ""
echo "ec-battery tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
