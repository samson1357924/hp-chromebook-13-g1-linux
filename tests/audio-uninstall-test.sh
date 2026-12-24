#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/audio-uninstall-test.sh - Hermetic tests for audio uninstall
# rollback (#48): legacy per-user WirePlumber overrides are recorded
# with a user-scoped manifest entry and restored on uninstall;
# asound.state is snapshotted before alsactl init/store mutates it
# (restored, or removed when it did not exist) and reapplied with
# alsactl restore; the pre-install wpctl default sink is snapshotted
# (first-wins sidecar) and restored on uninstall.
#
# The real installer is sourced (CLI guarded by BASH_SOURCE) and its
# functions run against a sandboxed fake home / ALSA state with stubbed
# sudo/wpctl/alsactl/systemctl, so no root, ALSA or PipeWire state is
# touched. Ownership is asserted only when running as root (the
# rollback lchown only fires for euid 0; see tests/rollback-test.sh).
#
#   bash tests/audio-uninstall-test.sh
# shellcheck disable=SC2034

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/audio/install-audio.sh"
# Manual legacy fixtures emulate a non-writable system backup store.
umask 022

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/audio-uninstall-test.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

PASS=0
FAIL=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

assert_eq() {
    # $1=expected $2=actual $3=message
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_contains() {
    # $1=needle $2=file $3=message
    if grep -qF -- "$1" "$2"; then
        ok
    else
        fail "$3 (missing: $1)"
    fi
}

assert_success() {
    if "$@"; then
        ok
    else
        fail "unexpected failure: $*"
    fi
}

assert_exact_line() {
    # $1=exact line $2=file $3=message
    if grep -qxF -- "$1" "$2" 2> /dev/null; then
        ok
    else
        fail "$3 (missing exact line: $1)"
    fi
}

assert_no_exact_line() {
    # $1=exact line $2=file $3=message
    if grep -qxF -- "$1" "$2" 2> /dev/null; then
        fail "$3 (unexpected exact line: $1)"
    else
        ok
    fi
}

assert_call_present() {
    # $1=fixed substring $2=message (searched in $CALL_LOG)
    if grep -qF -- "$1" "$CALL_LOG" 2> /dev/null; then
        ok
    else
        fail "$2 (missing call: $1)"
    fi
}

assert_no_call() {
    # $1=fixed substring $2=message (searched in $CALL_LOG)
    if grep -qF -- "$1" "$CALL_LOG" 2> /dev/null; then
        fail "$2 (unexpected call: $1)"
    else
        ok
    fi
}

call_first_line() {
    # $1=fixed substring; prints 1-based first matching CALL_LOG line
    grep -n -F -- "$1" "$CALL_LOG" 2> /dev/null | head -n 1 | cut -d: -f1
}

assert_call_before() {
    # $1=earlier substring $2=later substring $3=message (CALL_LOG order)
    local earlier later
    earlier="$(call_first_line "$1")"
    later="$(call_first_line "$2")"
    if [ -n "$earlier" ] && [ -n "$later" ] && [ "$earlier" -lt "$later" ]; then
        ok
    else
        fail "$3 (earlier '$1'@${earlier:-none} is not before later '$2'@${later:-none})"
    fi
}

assert_file_cmp() {
    # $1=expected file $2=actual file $3=message (byte-exact, cmp)
    if cmp -s "$1" "$2"; then
        ok
    else
        fail "$3 (files differ: $1 vs $2)"
    fi
}

# ---------------------------------------------------------------------------
# Sandbox dirs + stubs. ALLOWED_PREFIXES carries the fake alice home
# ($SANDBOX/home/alice/ — ends with /home/alice/, which is how the
# user-scope check recognises a sandboxed home) plus the system-record
# sandbox trees, mirroring how tests/rollback-test.sh escapes scope.
# ---------------------------------------------------------------------------
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/home/alice/ $SANDBOX/home/bob/ $SANDBOX/alsa/ $SANDBOX/etc/"
export CROS_ASOUND_STATE_FILE="$SANDBOX/alsa/asound.state"
unset CROS_ASOUND_SYSFS_DIR
export CROS_ASOUND_CARDS_FILE="$SANDBOX/asound-cards"
# Hermetic per-user runtime dirs: the production seam defaults to
# /run/user, but tests point it at the sandbox so no real
# /run/user/<runner-uid> is ever consulted (alice=1000, bob=1001 below).
export CROS_RUNTIME_DIR_BASE="$SANDBOX/run-user"
export CALL_LOG="$SANDBOX/call.log"
export LOG_FILE="$SANDBOX/test.log"
mkdir -p "$SANDBOX/bin" "$SANDBOX/backups" "$SANDBOX/manifest" \
    "$CROS_RUNTIME_DIR_BASE/1000" "$CROS_RUNTIME_DIR_BASE/1001" "$CROS_RUNTIME_DIR_BASE/0"
: > "$CALL_LOG"

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
# Ordered CALL_LOG entry first (sudo-u=<user> prefix when -u present,
# plus any XDG_RUNTIME_DIR= assignment found in the argv), then
# env-switched failures, then strip sudo options and exec the real
# command as the invoker. The XDG show-environment query reaches the
# systemctl stub through this sudo stub (env ... systemctl --user
# show-environment): the systemctl stub prints the line and touches
# the show-environment marker.
sudo_user=""
sudo_user_next=0
xdg_runtime=""
orig="$*"
for arg in "$@"; do
    if [ "$sudo_user_next" = "1" ]; then
        sudo_user="$arg"
        sudo_user_next=0
        continue
    fi
    case "$arg" in
        -u | --user) sudo_user_next=1 ;;
        XDG_RUNTIME_DIR=*) xdg_runtime="${arg#XDG_RUNTIME_DIR=}" ;;
    esac
done
log_prefix=""
if [ -n "$sudo_user" ]; then
    log_prefix="sudo-u=$sudo_user "
fi
if [ -n "$xdg_runtime" ]; then
    log_prefix="${log_prefix}XDG_RUNTIME_DIR=$xdg_runtime "
fi
printf '%ssudo %s\n' "$log_prefix" "$orig" >> "$CALL_LOG"
while [ $# -gt 0 ]; do
    case "$1" in
        -n | -E | -H) shift ;;
        -u) shift 2 ;;
        --user) shift 2 ;;
        --) shift; break ;;
        [A-Za-z_]*=*) export "$1"; shift ;;
        *) break ;;
    esac
done
cmd="${1:-}"
case "$cmd" in
    sync)
        if [ -n "${FAIL_SYNC_PATH:-}" ] && [ "${3:-}" = "$FAIL_SYNC_PATH" ]; then exit 1; fi
        if [ "${FAIL_SYNC_FS:-}" = 1 ] && [ "${2:-}" = -f ]; then exit 1; fi
        ;;
    cp)
        if [ -n "${SUDO_CP_FAIL:-}" ]; then
            if [ "$SUDO_CP_FAIL" = "1" ]; then
                echo "stub sudo: simulated cp failure" >&2
                exit 1
            fi
            case "$orig" in
                *"$SUDO_CP_FAIL"*)
                    echo "stub sudo: simulated cp failure" >&2
                    exit 1
                    ;;
            esac
        fi
        if [ -n "${EDIT_AFTER_CP:-}" ]; then
            case "$orig" in
                *"$EDIT_AFTER_CP"*)
                    # Run the real cp, then simulate a user edit
                    # landing on the source file AFTER the backup cp
                    # (the deploy race-guard window).
                    "$@" || exit $?
                    printf 'V2-EDITED-AFTER-BACKUP\n' > "$EDIT_AFTER_CP"
                    exit 0
                    ;;
            esac
        fi
        ;;
    rm)
        if [ -n "${SUDO_RM_FAIL:-}" ]; then
            if [ "$SUDO_RM_FAIL" = "1" ]; then
                echo "stub sudo: simulated rm failure" >&2
                exit 1
            fi
            case "$orig" in
                *"$SUDO_RM_FAIL"*)
                    echo "stub sudo: simulated rm failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
    tee)
        if [ -n "${SUDO_TEE_FAIL:-}" ]; then
            if [ "$SUDO_TEE_FAIL" = "1" ]; then
                echo "stub sudo: simulated tee failure" >&2
                exit 1
            fi
            case "$orig" in
                *"$SUDO_TEE_FAIL"*)
                    echo "stub sudo: simulated tee failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
    python3)
        case "$orig" in *"os.unlink(name, dir_fd=fd)"*) if [ "${SUDO_RM_FAIL:-}" = 1 ]; then exit 1; fi ;; esac
        if [ -n "${MANIFEST_PY_FAIL:-}" ]; then
            # Inject only when the manifest writer receives the staged
            # backup path. The scope preflight must still allow the copy.
            case "$orig" in
                *install-manifest.json*"${MANIFEST_PY_FAIL_TARGET:-}"*"$SANDBOX/backups/"*)
                    echo "stub sudo: simulated manifest python3 failure" >&2
                    exit 1
                    ;;
            esac
        fi
        ;;
esac
exec "$@"
EOF
cat > "$SANDBOX/bin/systemctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/systemctl.log"
printf 'systemctl %s XDG_RUNTIME_DIR=%s\n' "$*" "${XDG_RUNTIME_DIR:-}" >> "$CALL_LOG"
show_environment=0
for arg in "$@"; do
    if [ "$arg" = "show-environment" ]; then
        [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] || exit 1
        show_environment=1
        : > "$SANDBOX/show-environment-queried"
        break
    fi
done
if [ "${SYSTEMCTL_FAIL:-}" = "1" ]; then
    exit 1
fi
if [ "$show_environment" = "1" ] && [ -n "${TEST_XDG_CONFIG_HOME:-}" ]; then
    printf 'XDG_CONFIG_HOME=%s\n' "$TEST_XDG_CONFIG_HOME"
fi
exit 0
EOF
cat > "$SANDBOX/bin/alsactl" << 'EOF'
#!/bin/sh
# Stateful alsactl stub bound to the ACTUAL -f file arguments (not
# just the manifest path): `store` writes the simulated live mixer
# content ($STUB_LIVE_STATE when set, else a fixed default) to the
# -f target (or the default $CROS_ASOUND_STATE_FILE without -f);
# `restore` copies the -f file (or the default state file) content
# to the simulated applied live state ($STUB_APPLIED_STATE when set,
# else $SANDBOX/alsactl-applied.state), failing when the source file
# is missing OR empty (0 bytes), like real alsactl failing to parse
# an empty state file. `init` (no -f) just logs. Failures:
# ALSACTL_FAIL=1 fails every action; ALSACTL_FAIL_STORE /
# ALSACTL_FAIL_RESTORE=1 fail only that action;
# ALSACTL_FAIL_STORE_PARTIAL=1 writes partial content to the -f
# store target and THEN exits 1 (exercising production's
# partial-file removal branch). The attempt is always logged first.
printf '%s\n' "$*" >> "$SANDBOX/alsactl.log"
printf 'alsactl %s\n' "$*" >> "$CALL_LOG"
state_file=""
action=""
while [ $# -gt 0 ]; do
    case "$1" in
        -f)
            shift
            state_file="${1:-}"
            ;;
        -f?*)
            state_file="${1#-f}"
            ;;
        -I)
            ;;
        init | store | restore)
            action="$1"
            ;;
    esac
    shift
done
if [ "${ALSACTL_FAIL:-}" = "1" ]; then
    exit 1
fi
if [ "$action" = "store" ] && [ "${ALSACTL_FAIL_STORE_PARTIAL:-}" = "1" ]; then
    partial_target="${state_file:-$CROS_ASOUND_STATE_FILE}"
    printf 'PARTIAL-LIVE-STATE\n' > "$partial_target" || exit 1
    exit 1
fi
if [ "$action" = "store" ] && [ "${ALSACTL_FAIL_STORE:-}" = "1" ]; then
    exit 1
fi
if [ "$action" = "restore" ] && [ "${ALSACTL_FAIL_RESTORE:-}" = "1" ]; then
    exit 1
fi
case "$action" in
    store)
        target="${state_file:-$CROS_ASOUND_STATE_FILE}"
        if [ -n "${STUB_LIVE_STATE:-}" ]; then
            if [ ! -f "$STUB_LIVE_STATE" ]; then
                exit 1
            fi
            cat "$STUB_LIVE_STATE" > "$target" || exit 1
        else
            printf 'LIVE-STATE\n' > "$target" || exit 1
        fi
        ;;
    restore)
        src="${state_file:-$CROS_ASOUND_STATE_FILE}"
        dst="${STUB_APPLIED_STATE:-$SANDBOX/alsactl-applied.state}"
        if [ ! -s "$src" ]; then
            exit 1
        fi
        cat "$src" > "$dst" || exit 1
        ;;
esac
exit 0
EOF
cat > "$SANDBOX/bin/aplay" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then
    printf 'card 0: SSM4567 [AVS I2S SSM4567], device 0: Speakers (*)\n'
fi
exit 0
EOF
cat > "$SANDBOX/bin/amixer" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/amixer.log"
printf 'amixer %s\n' "$*" >> "$CALL_LOG"
sw_dir="$SANDBOX/amixer-sw"
mkdir -p "$sw_dir"
sw_file() {
    printf '%s/%s\n' "$sw_dir" "$(printf '%s' "$1" | tr ' ' '_')"
}
case "${2:-}" in
    cset)
        case "${3:-}" in
            "name=Left Speaker Switch" | "name=Right Speaker Switch" | "name=Left Amplifier Boost Switch" | "name=Right Amplifier Boost Switch")
                sf="$(sw_file "${3#name=}")"
                printf '%s\n' "${4:-off}" > "$sf"
                ;;
        esac
        ;;
    cget)
        if [ "$#" -ne 3 ]; then
            printf 'stub amixer: expected exactly 3 args on cget, got %s: %s\n' "$#" "$*" >&2
            exit 1
        fi
        if [ "${1:-}" != "-cSSM4567" ]; then
            printf 'stub amixer: expected -cSSM4567 on cget, got: %s\n' "${1:-}" >&2
            exit 1
        fi
        if [ "${AMIXER_EMPTY_CGET:-}" = "1" ]; then
            exit 0
        fi
        case "${3:-}" in
            "name=Left Master Playback Volume")
                printf "numid=12,iface=MIXER,name='Left Master Playback Volume'\n"
                printf "  ; type=INTEGER,access=rw---R--,values=1,min=0,max=255,step=0\n"
                printf "  : values=%s\n" "${AMIXER_MASTER_LEFT_VALUE:-191}"
                printf "  | dBscale-min=-71.62dB,step=0.375dB,mute=0\n"
                ;;
            "name=Right Master Playback Volume")
                printf "numid=13,iface=MIXER,name='Right Master Playback Volume'\n"
                printf "  ; type=INTEGER,access=rw---R--,values=1,min=0,max=255,step=0\n"
                printf "  : values=%s\n" "${AMIXER_MASTER_RIGHT_VALUE:-191}"
                printf "  | dBscale-min=-71.62dB,step=0.375dB,mute=0\n"
                ;;
            "name=DSP Volume")
                printf "numid=1,iface=MIXER,name='DSP Volume'\n"
                printf "  ; type=INTEGER,access=rw---R--,values=2,min=0,max=2147483647,step=0\n"
                printf "  : values=%s\n" "${AMIXER_DSP_VALUE:-1500000000}"
                printf "  | dBscale-min=-90.00dB,step=0.01dB,mute=0\n"
                ;;
            "name=Left Speaker Switch" | "name=Right Speaker Switch" | "name=Left Amplifier Boost Switch" | "name=Right Amplifier Boost Switch")
                sf="$(sw_file "${3#name=}")"
                sw_val="on"
                [ -f "$sf" ] && sw_val="$(cat "$sf")"
                printf "numid=20,iface=MIXER,name='%s'\n" "${3#name=}"
                printf "  ; type=BOOLEAN,access=rw------,values=1\n"
                printf "  : values=%s\n" "$sw_val"
                printf "  | container\n"
                ;;
            *)
                printf 'stub amixer: unexpected cget args: %s\n' "$*" >&2
                exit 1
                ;;
        esac
        ;;
esac
exit 0
EOF
cat > "$SANDBOX/bin/sleep" << 'EOF'
#!/bin/sh
printf 'sleep %s\n' "$*" >> "$CALL_LOG"
exit 0
EOF
cat > "$SANDBOX/bin/wpctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/wpctl.log"
printf 'wpctl XDG_RUNTIME_DIR=%s %s\n' "${XDG_RUNTIME_DIR:-}" "$*" >> "$CALL_LOG"
if [ "${1:-}" = "status" ] && [ "${WPCTL_STATUS_EMPTY:-}" = "1" ]; then
    exit 0
fi
if [ "${1:-}" = "status" ] && [ "${WPCTL_STATUS_FAIL:-}" = "1" ]; then
    exit 1
fi
# Stateful configured-default model, per owner: the state file
# $SANDBOX/wpctl-configured/<key>.state (key = basename of
# XDG_RUNTIME_DIR when numeric, else "invoker") holds three lines
# "Audio/Sink=<name>", "Audio/Source=<name>", "Video/Source=<name>"
# (empty = unset). When a state file exists, `status` prints the
# base sinks/sources (fixture resolution as in the legacy branch
# below) with any Settings section stripped, then a generated
# Settings section from the state — so tests can assert end state
# through the installer's own capture path. With no state file the
# legacy fixture/env-driven output is byte-for-byte unchanged and
# `status` never creates the file. The first validated mutation
# lazily creates the file from the effective base Settings.
# Rewriting status fixtures to simulate a new WirePlumber session
# must be paired with clear_wpctl_stub_state (see the harness
# helpers) or going through write_wpctl_default_fixtures, which
# clears it. clear-default models upstream: 0/1/2 and the
# media-class names select one kind, anything else (a live node id
# such as 45, 3, garbage, extra args) is rejected unmutated, and
# the bare form clears all three kinds (faithfully modelled, not
# rejected, so a regression to it is caught by state assertions).
# set-default takes a live node id: it is resolved in the
# effective base (Audio/Video x Sinks/Sources) to its kind+name;
# Video/Sinks has no Settings index and never matches.
cfg_key="${XDG_RUNTIME_DIR:-}"
cfg_key="${cfg_key##*/}"
case "$cfg_key" in
    '' | *[!0-9]*) cfg_key="invoker" ;;
esac
cfg_dir="$SANDBOX/wpctl-configured"
cfg_file="$cfg_dir/$cfg_key.state"
cfg_get() {
    [ -f "$cfg_file" ] || return 0
    CFG_KIND="$1" awk '
        {
            eq = index($0, "=")
            if (eq > 0 && substr($0, 1, eq - 1) == ENVIRON["CFG_KIND"]) {
                print substr($0, eq + 1)
                exit
            }
        }' "$cfg_file"
}
cfg_set() {
    cfg_tmp="$cfg_file.tmp.$$"
    CFG_KIND="$1" CFG_VALUE="$2" awk '
        BEGIN {
            kind = ENVIRON["CFG_KIND"]
            value = ENVIRON["CFG_VALUE"]
            done = 0
        }
        {
            eq = index($0, "=")
            if (eq > 0 && substr($0, 1, eq - 1) == kind) {
                print kind "=" value
                done = 1
            } else {
                print
            }
        }
        END {
            if (!done) {
                print kind "=" value
            }
        }' "$cfg_file" > "$cfg_tmp" || return 1
    mv "$cfg_tmp" "$cfg_file"
}
cfg_base() {
    if [ -f "$SANDBOX/wpctl-status-n.txt" ]; then
        cat "$SANDBOX/wpctl-status-n.txt"
    elif [ -f "$SANDBOX/wpctl-status.txt" ]; then
        cat "$SANDBOX/wpctl-status.txt"
    else
        printf '%s\n' \
            'Audio' \
            ' ├─ Sinks:' \
            ' │  *   41. Built-in Audio Analog Stereo [vol: 0.40]' \
            ' │      45. SSM4567 HiFi [vol: 0.70]' \
            ' ├─ Sources:' \
            ' │  *   46. Built-in Audio Mic [vol: 0.50]'
        if [ "${WPCTL_CONFIGURED_ABSENT:-}" != "1" ]; then
            printf '%s\n' \
                'Settings' \
                ' └─ Default Configured Devices:'
            if [ "${WPCTL_CONFIGURED_UNSET:-}" = "1" ]; then
                printf '%s\n' '         1. Audio/Source    alsa_input.test-mic'
            elif [ -n "${WPCTL_CONFIGURED_NAME:-}" ]; then
                printf '         0. Audio/Sink    %s\n' "$WPCTL_CONFIGURED_NAME"
            else
                printf '%s\n' '         0. Audio/Sink    alsa_output.test-analog-stereo'
            fi
        fi
    fi
}
cfg_ensure() {
    [ -f "$cfg_file" ] && return 0
    mkdir -p "$cfg_dir" || return 1
    cfg_tmp="$cfg_file.tmp.$$"
    cfg_base | awk '
        function stripped(line) {
            sub(/^[[:space:]│├└┌─|]+/, "", line)
            return line
        }
        {
            h = stripped($0)
            if (done) { next }
            if (!in_settings) {
                if (h == "Settings" || h == "Settings:") { in_settings = 1 }
                next
            }
            if (h ~ /^Default Configured Devices:[[:space:]]*$/) { in_default = 1; next }
            if (h ~ /^[A-Za-z][A-Za-z0-9_-]*(:|$)/) { done = 1; next }
            if (!in_default) { next }
            n = split(h, f, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if ((f[i] == "Audio/Sink" || f[i] == "Audio/Source" || f[i] == "Video/Source") && i < n) {
                    if (f[i] == "Audio/Sink") { sink = f[i + 1] }
                    if (f[i] == "Audio/Source") { source = f[i + 1] }
                    if (f[i] == "Video/Source") { video = f[i + 1] }
                }
            }
        }
        END {
            print "Audio/Sink=" sink
            print "Audio/Source=" source
            print "Video/Source=" video
        }' > "$cfg_tmp" || return 1
    mv "$cfg_tmp" "$cfg_file"
}
cfg_lookup() {
    cfg_base | CFG_TARGET="$1" awk '
        function stripped(line) {
            sub(/^[[:space:]│├└┌─|]+/, "", line)
            return line
        }
        function finish(name) {
            sub(/[[:space:]]*\[.*$/, "", name)
            sub(/[[:space:]]+$/, "", name)
            return name
        }
        {
            h = stripped($0)
            if (done) { next }
            if (h == "Settings" || h == "Settings:") { done = 1; next }
            if (h == "Audio") { domain = "Audio"; section = ""; next }
            if (h == "Video") { domain = "Video"; section = ""; next }
            if (h == "Sinks:") { section = "Sinks"; next }
            if (h == "Sources:") { section = "Sources"; next }
            if (h ~ /^[A-Za-z][A-Za-z0-9_-]*:$/) { section = ""; next }
            line = h
            sub(/^\*[[:space:]]*/, "", line)
            if (line !~ /^[0-9]+\./) { next }
            dot = index(line, ".")
            if ((substr(line, 1, dot - 1) + 0) != (ENVIRON["CFG_TARGET"] + 0)) { next }
            kind = ""
            if (domain == "Audio" && section == "Sinks") { kind = "Audio/Sink" }
            if (domain == "Audio" && section == "Sources") { kind = "Audio/Source" }
            if (domain == "Video" && section == "Sources") { kind = "Video/Source" }
            if (kind == "") { next }
            name = substr(line, dot + 1)
            sub(/^[[:space:]]+/, "", name)
            name = finish(name)
            if (name == "") { next }
            print kind
            print name
            exit
        }'
}
cfg_strip_settings() {
    awk '
        function stripped(line) {
            sub(/^[[:space:]│├└┌─|]+/, "", line)
            return line
        }
        {
            h = stripped($0)
            if (done) { next }
            if (h == "Settings" || h == "Settings:") { done = 1; next }
            print
        }'
}
if [ "${1:-}" = "status" ]; then
    if [ "${2:-}" = "-n" ] && [ "${WPCTL_FAIL_NAMES:-0}" = 1 ]; then
        cat "$SANDBOX/wpctl-status-n.txt"
        exit 1
    fi
    if [ -f "$cfg_file" ]; then
        if [ "${2:-}" = "-n" ] && [ -f "$SANDBOX/wpctl-status-n.txt" ]; then
            cfg_strip_settings < "$SANDBOX/wpctl-status-n.txt"
        elif [ -f "$SANDBOX/wpctl-status.txt" ]; then
            cfg_strip_settings < "$SANDBOX/wpctl-status.txt"
        else
            printf '%s\n' \
                'Audio' \
                ' ├─ Sinks:' \
                ' │  *   41. Built-in Audio Analog Stereo [vol: 0.40]' \
                ' │      45. SSM4567 HiFi [vol: 0.70]' \
                ' ├─ Sources:' \
                ' │  *   46. Built-in Audio Mic [vol: 0.50]'
        fi
        printf '%s\n' \
            'Settings' \
            ' └─ Default Configured Devices:'
        cfg_sink="$(cfg_get "Audio/Sink")"
        cfg_source="$(cfg_get "Audio/Source")"
        cfg_video="$(cfg_get "Video/Source")"
        if [ -n "$cfg_sink" ]; then
            printf '         0. Audio/Sink    %s\n' "$cfg_sink"
        fi
        if [ -n "$cfg_source" ]; then
            printf '         1. Audio/Source    %s\n' "$cfg_source"
        fi
        if [ -n "$cfg_video" ]; then
            printf '         2. Video/Source    %s\n' "$cfg_video"
        fi
    else
        # Legacy branch (no state file): byte-for-byte the old
        # fixture/env-driven output. Tests may point the stub at
        # renumbered status output via wpctl-status.txt (friendly)
        # / wpctl-status-n.txt (node names) to simulate a new
        # WirePlumber session. Fixture files carry their own
        # Settings section where relevant. The built-in default
        # output appends a Settings section driven by
        # WPCTL_CONFIGURED_NAME (default: the *-marked analog
        # sink), WPCTL_CONFIGURED_UNSET=1 (section present, only an
        # Audio/Source entry), or WPCTL_CONFIGURED_ABSENT=1 (no
        # Settings section at all).
        if [ "${2:-}" = "-n" ] && [ -f "$SANDBOX/wpctl-status-n.txt" ]; then
            cat "$SANDBOX/wpctl-status-n.txt"
        elif [ -f "$SANDBOX/wpctl-status.txt" ]; then
            cat "$SANDBOX/wpctl-status.txt"
        else
            printf '%s\n' \
                'Audio' \
                ' ├─ Sinks:' \
                ' │  *   41. Built-in Audio Analog Stereo [vol: 0.40]' \
                ' │      45. SSM4567 HiFi [vol: 0.70]' \
                ' ├─ Sources:' \
                ' │  *   46. Built-in Audio Mic [vol: 0.50]'
            if [ "${WPCTL_CONFIGURED_ABSENT:-}" != "1" ]; then
                printf '%s\n' \
                    'Settings' \
                    ' └─ Default Configured Devices:'
                if [ "${WPCTL_CONFIGURED_UNSET:-}" = "1" ]; then
                    printf '%s\n' '         1. Audio/Source    alsa_input.test-mic'
                elif [ -n "${WPCTL_CONFIGURED_NAME:-}" ]; then
                    printf '         0. Audio/Sink    %s\n' "$WPCTL_CONFIGURED_NAME"
                else
                    printf '%s\n' '         0. Audio/Sink    alsa_output.test-analog-stereo'
                fi
            fi
        fi
    fi
    exit 0
fi
if [ "${1:-}" = "clear-default" ]; then
    if [ "$#" -gt 2 ]; then
        echo "stub wpctl: clear-default takes at most one argument" >&2
        exit 1
    fi
    cfg_kind=""
    if [ "$#" -eq 2 ]; then
        case "$2" in
            0 | Audio/Sink) cfg_kind="Audio/Sink" ;;
            1 | Audio/Source) cfg_kind="Audio/Source" ;;
            2 | Video/Source) cfg_kind="Video/Source" ;;
            *)
                echo "stub wpctl: invalid clear-default setting id '$2'" >&2
                exit 1
                ;;
        esac
    fi
    if [ "${WPCTL_FAIL_CLEAR_DEFAULT:-}" = "1" ]; then
        exit 1
    fi
    cfg_ensure || exit 1
    if [ -z "$cfg_kind" ]; then
        cfg_set "Audio/Sink" "" || exit 1
        cfg_set "Audio/Source" "" || exit 1
        cfg_set "Video/Source" "" || exit 1
    else
        cfg_set "$cfg_kind" "" || exit 1
    fi
    exit 0
fi
if [ "${1:-}" = "set-default" ]; then
    if [ "$#" -ne 2 ]; then
        exit 1
    fi
    case "$2" in
        '' | *[!0-9]*) exit 1 ;;
    esac
    [ "$2" -gt 0 ] || exit 1
    if [ "${WPCTL_FAIL_SET_DEFAULT:-}" = "1" ]; then
        exit 1
    fi
    cfg_found="$(cfg_lookup "$2")"
    if [ -z "$cfg_found" ]; then
        exit 1
    fi
    cfg_kind="$(printf '%s\n' "$cfg_found" | sed -n '1p')"
    cfg_name="$(printf '%s\n' "$cfg_found" | sed -n '2p')"
    cfg_ensure || exit 1
    cfg_set "$cfg_kind" "$cfg_name" || exit 1
    exit 0
fi
exit 0
EOF
chmod +x "$SANDBOX/bin/sudo" \
    "$SANDBOX/bin/systemctl" "$SANDBOX/bin/alsactl" "$SANDBOX/bin/wpctl" \
    "$SANDBOX/bin/aplay" "$SANDBOX/bin/amixer" "$SANDBOX/bin/sleep"
export SANDBOX
export PATH="$SANDBOX/bin:$PATH"

# shellcheck source=../audio/install-audio.sh
source "$INSTALLER"
set +e

INFO_LOG="$SANDBOX/info.log"
log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
log_success() { :; }
log_error() { echo "ERROR: $*" >&2; }
WARN_LOG="$SANDBOX/warn.log"
log_warn() { printf '%s\n' "$*" >> "$WARN_LOG"; }
: > "$INFO_LOG"
DRYRUN_LOG="$SANDBOX/dryrun.log"
log_dryrun() { printf '%s\n' "$*" >> "$DRYRUN_LOG"; }

# Fake real users "alice"/"bob" whose homes are inside the sandbox.
# getent is a shell function here, so deploy_wireplumber's passwd
# lookup resolves to the fake homes without touching real accounts.
# Scenarios override the effective real user via TEST_REAL_USER
# (unset = alice; set-but-empty stays empty for the root/empty skip
# scenarios, hence ${TEST_REAL_USER-alice} without the colon).
FAKE_USER="alice"
FAKE_HOME="$SANDBOX/home/alice"
FAKE_HOME_BOB="$SANDBOX/home/bob"
get_real_user() { printf '%s\n' "${TEST_REAL_USER-alice}"; }
get_real_user_uid() {
    case "${TEST_REAL_USER-alice}" in
        alice) printf '%s\n' "1000" ;;
        bob) printf '%s\n' "1001" ;;
        root) printf '%s\n' "0" ;;
        *) printf '%s\n' "1000" ;;
    esac
}
getent() {
    case "${2:-}" in
        alice) printf 'alice:x:1000:1000::%s:/bin/bash\n' "$FAKE_HOME" ;;
        bob) printf 'bob:x:1001:1001::%s:/bin/bash\n' "$FAKE_HOME_BOB" ;;
        *) return 2 ;;
    esac
}
# The strict wpctl helpers resolve the sidecar owner's uid/gid with
# `id -u`/`id -g` and require $CROS_RUNTIME_DIR_BASE/<uid> to exist;
# alice/bob are fake, so map them to fixed hermetic ids (1000/1001,
# matching the sandbox runtime dirs) and pass everything else
# (id -u for the runner, id -un, id alice existence probes) through
# to the real id. Hermeticity: no dependence on the runner's uid or
# on a real /run/user/<runner-uid> directory.
id() {
    case "${1:-}:${2:-}" in
        "-u:alice") printf '%s\n' "1000" ;;
        "-u:bob") printf '%s\n' "1001" ;;
        "-g:alice") printf '%s\n' "1000" ;;
        "-g:bob") printf '%s\n' "1001" ;;
        *) command id "$@" ;;
    esac
}

# E2E install_audio overrides (T1): mutation gate allows audio, the
# UCM steps are marker stubs logged to CALL_LOG, and sleep is a noop
# (also logged). Everything else install_audio calls stays real:
# snapshot_asound_state, deploy_wireplumber, fix_mixers (against the
# amixer stub), alsactl/wpctl/systemctl stubs.
syscheck_require_mutation_allowed() { [[ ${1:-} == audio ]]; }
fix_ucm_fallbacks() {
    printf '%s\n' "fix_ucm_fallbacks" >> "$CALL_LOG"
    return 0
}
fix_ucm_pcm_index() {
    printf '%s\n' "fix_ucm_pcm_index" >> "$CALL_LOG"
    return 0
}
fix_ucm_ssm4567_bootsequence() {
    printf '%s\n' "fix_ucm_ssm4567_bootsequence" >> "$CALL_LOG"
    return 0
}
sleep() {
    printf 'sleep %s\n' "$*" >> "$CALL_LOG"
}

UCM_DST="$SANDBOX/ucm"
WP_DST="$SANDBOX/etc/wireplumber/wireplumber.conf.d"
LEGACY_DIR="$FAKE_HOME/.config/wireplumber/wireplumber.conf.d"
LEGACY_RULES="$LEGACY_DIR/50-avs-rules.conf"
LEGACY_CHELL="$LEGACY_DIR/50-avs-chell.conf"
SIDECAR="$SANDBOX/backups/wpctl-default-alice.txt"
SIDECAR_BOB="$SANDBOX/backups/wpctl-default-bob.txt"
ALSA_LIVE="$SANDBOX/backups/alsa-live-preinstall.state"
ALSA_MARKER="$SANDBOX/backups/alsa-reapply-pending"
ALSA_SENTINEL="$SANDBOX/backups/alsa-live-capture-unavailable"
STUB_LIVE="$SANDBOX/stub-live.state"
STUB_APPLIED="$SANDBOX/stub-applied.state"
LEGACY_DIR_BOB="$FAKE_HOME_BOB/.config/wireplumber/wireplumber.conf.d"
LEGACY_CHELL_BOB="$LEGACY_DIR_BOB/50-avs-chell.conf"
LEGACY_RULES_BOB="$LEGACY_DIR_BOB/50-avs-rules.conf"

reset_sandbox() {
    rm -rf "${SANDBOX:?}/backups" "${SANDBOX:?}/manifest" "${SANDBOX:?}/home" \
        "${SANDBOX:?}/alsa" "${SANDBOX:?}/etc" "${SANDBOX:?}/ucm" \
        "${SANDBOX:?}/run-user" "${SANDBOX:?}/amixer-sw"
    mkdir -p "$SANDBOX/backups" "$SANDBOX/manifest" "$SANDBOX/alsa" "$WP_DST" "$UCM_DST" \
        "$SANDBOX/amixer-sw" \
        "$CROS_RUNTIME_DIR_BASE/1000" "$CROS_RUNTIME_DIR_BASE/1001" "$CROS_RUNTIME_DIR_BASE/0"
    chmod 755 "$SANDBOX/backups"
    cat > "$CROS_ASOUND_CARDS_FILE" << 'CARDS_EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
CARDS_EOF
    rm -f "$SANDBOX/wpctl-status.txt" "$SANDBOX/wpctl-status-n.txt"
    clear_wpctl_stub_state
    rm -f "$SANDBOX/show-environment-queried"
    rm -f "$SANDBOX/alsactl-applied.state" "$SANDBOX/stub-live.state" "$SANDBOX/stub-applied.state"
    : > "$SANDBOX/wpctl.log"
    : > "$SANDBOX/alsactl.log"
    : > "$SANDBOX/systemctl.log"
    : > "$SANDBOX/amixer.log"
    : > "$WARN_LOG"
    : > "$INFO_LOG"
    : > "$DRYRUN_LOG"
    : > "$CALL_LOG"
    # Failure-mode / user-override env must never leak between scenarios.
    unset ALSACTL_FAIL ALSACTL_FAIL_STORE ALSACTL_FAIL_STORE_PARTIAL ALSACTL_FAIL_RESTORE \
        AMIXER_EMPTY_CGET CROS_ASOUND_SYSFS_DIR \
        STUB_LIVE_STATE STUB_APPLIED_STATE WPCTL_FAIL_SET_DEFAULT WPCTL_FAIL_CLEAR_DEFAULT \
        WPCTL_CONFIGURED_NAME WPCTL_CONFIGURED_UNSET WPCTL_CONFIGURED_ABSENT \
        WPCTL_STATUS_EMPTY \
        WPCTL_STATUS_FAIL SYSTEMCTL_FAIL SUDO_CP_FAIL SUDO_RM_FAIL \
        SUDO_TEE_FAIL MANIFEST_PY_FAIL EDIT_AFTER_CP \
        TEST_XDG_CONFIG_HOME TEST_REAL_USER
    DRY_RUN=0
}

# Stateful wpctl stub configured-default helpers. State is keyed
# by runtime-dir basename (1000=alice, 1001=bob, 0=root), matching
# the stub's XDG_RUNTIME_DIR keying. Rule: rewriting status
# fixtures mid-test to simulate a new WirePlumber session must be
# paired with clear_wpctl_stub_state (or go through
# write_wpctl_default_fixtures, which clears it), otherwise the
# stub's generated Settings overlay the fresh fixture.
wpctl_stub_state_path() {
    # $1=runtime key -> prints the stub state file path
    printf '%s\n' "$SANDBOX/wpctl-configured/${1:-invoker}.state"
}

seed_wpctl_configured_state() {
    # $1=runtime key $2=Audio/Sink $3=Audio/Source $4=Video/Source
    # (node names, or "" for unset)
    local state_path
    state_path="$(wpctl_stub_state_path "$1")"
    mkdir -p "$(dirname "$state_path")"
    printf 'Audio/Sink=%s\nAudio/Source=%s\nVideo/Source=%s\n' "${2:-}" "${3:-}" "${4:-}" > "$state_path"
}

wpctl_stub_configured() {
    # $1=runtime key $2=kind ("Audio/Sink"|"Audio/Source"|"Video/Source");
    # prints the currently configured value ("" when unset / no state)
    local state_path value=""
    state_path="$(wpctl_stub_state_path "$1")"
    if [ -f "$state_path" ]; then
        value="$(sed -n "s|^$2=||p" "$state_path" | head -n 1)"
    fi
    printf '%s\n' "$value"
}

clear_wpctl_stub_state() {
    rm -rf "$SANDBOX/wpctl-configured"
}

write_wpctl_default_fixtures() {
    # $1=default id $2=node name $3=friendly description; SSM4567 sink
    # is id 45 in both views (used by the E2E install pin scenarios).
    # Both views carry a Settings section whose Default Configured
    # Devices Audio/Sink entry is $2 (the node.name, as real wpctl
    # prints it in plain and -n status alike).
    # Models a new session: any prior stub configured state must not
    # overlay the freshly written fixture Settings.
    clear_wpctl_stub_state
    printf '%s\n' \
        'Audio' \
        ' ├─ Sinks:' \
        " │  *   $1. $2 [vol: 0.40]" \
        ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
        ' ├─ Sources:' \
        ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
        'Settings' \
        ' └─ Default Configured Devices:' \
        "         0. Audio/Sink    $2" \
        > "$SANDBOX/wpctl-status-n.txt"
    printf '%s\n' \
        'Audio' \
        ' ├─ Sinks:' \
        " │  *   $1. $3 [vol: 0.40]" \
        ' │      45. SSM4567 HiFi [vol: 0.70]' \
        ' ├─ Sources:' \
        ' │  *   46. Built-in Audio Mic [vol: 0.50]' \
        'Settings' \
        ' └─ Default Configured Devices:' \
        "         0. Audio/Sink    $2" \
        > "$SANDBOX/wpctl-status.txt"
}

manifest_field() {
    # $1=target $2=field; prints the value, NORECORD, <absent>, or
    # CORRUPT when the manifest exists but cannot be parsed (never
    # silently mask corruption as NORECORD/empty).
    python3 -c '
import json, os, sys
mp, target, field = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(mp):
    print("NORECORD")
    raise SystemExit
try:
    records = json.load(open(mp)).get("records", [])
except Exception:
    print("CORRUPT")
    raise SystemExit
for r in records:
    if isinstance(r, dict) and r.get("target") == target:
        print(r[field] if field in r else "<absent>")
        raise SystemExit
print("NORECORD")
' "$SANDBOX/manifest/install-manifest.json" "$1" "$2"
}

manifest_count() {
    # Record count, "0" when no manifest exists, or CORRUPT when a
    # present manifest cannot be parsed (asserts comparing against a
    # number therefore fail loudly on corruption instead of passing).
    if [ ! -f "$SANDBOX/manifest/install-manifest.json" ]; then
        printf '%s\n' "0"
        return 0
    fi
    python3 -c '
import json, sys
try:
    print(len(json.load(open(sys.argv[1])).get("records", [])))
except Exception:
    print("CORRUPT")
' "$SANDBOX/manifest/install-manifest.json"
}

# User restores publish a pinned regular file or a symlink. A directory
# at the destination must survive and leave its record available for retry.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'ORIGINAL\n' > "$LEGACY_RULES"
chmod 0640 "$LEGACY_RULES"
touch -m -d @1609459200 "$LEGACY_RULES"
ln -s missing.conf "$LEGACY_CHELL"
assert_success backup_file_manifest_aware "$LEGACY_RULES" audio 0 alice
assert_success backup_file_manifest_aware "$LEGACY_CHELL" audio 0 alice
rm "$LEGACY_RULES" "$LEGACY_CHELL"
mkdir "$LEGACY_RULES"
printf 'KEEP\n' > "$LEGACY_RULES/child"
if rollback_component audio > "$SANDBOX/fd-first.log" 2>&1; then fail "user directory conflict must fail"; else ok; fi
assert_eq "KEEP" "$(cat "$LEGACY_RULES/child")" "user directory preserved"
assert_eq "alice" "$(manifest_field "$LEGACY_RULES" user)" "user restore record retained"
assert_eq "missing.conf" "$(readlink "$LEGACY_CHELL")" "dangling link restored independently"
rm "$LEGACY_RULES/child"
rmdir "$LEGACY_RULES"
assert_success rollback_component audio
assert_eq "ORIGINAL" "$(cat "$LEGACY_RULES")" "regular file restored after retry"
assert_eq "640" "$(stat -c %a "$LEGACY_RULES")" "regular restore preserves mode"
assert_eq "1609459200" "$(stat -c %Y "$LEGACY_RULES")" "regular restore preserves mtime"
assert_eq "" "$(find "$LEGACY_DIR" -name '.rollback-*' -print)" "private staging directories cleaned"

# With no original, remove only the installed leaf. Never follow a
# replacement link or recursively delete a replacement directory.
reset_sandbox
mkdir -p "$LEGACY_DIR"
assert_success backup_file_manifest_aware "$LEGACY_RULES" audio 0 alice
assert_success backup_file_manifest_aware "$LEGACY_CHELL" audio 0 alice
printf 'KEEP\n' > "$SANDBOX/outside"
ln -s "$SANDBOX/outside" "$LEGACY_RULES"
mkdir "$LEGACY_CHELL"
printf 'CHILD\n' > "$LEGACY_CHELL/child"
if rollback_component audio > "$SANDBOX/fd-remove.log" 2>&1; then fail "directory replacement blocks removal"; else ok; fi
assert_eq "KEEP" "$(cat "$SANDBOX/outside")" "user unlink preserves link referent"
if [ ! -L "$LEGACY_RULES" ]; then ok; else fail "installed symlink not removed"; fi
assert_eq "CHILD" "$(cat "$LEGACY_CHELL/child")" "user unlink never removes a directory"
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "directory conflict keeps removal record"
mv "$LEGACY_CHELL" "$LEGACY_DIR/saved"
printf 'INSTALLED\n' > "$LEGACY_CHELL"
assert_success rollback_component audio
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "installed user file not removed"; fi
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "successful retry releases removal record"

# Recovery diagnostics: malformed restart markers must not silently clear
# the obligation or allow a policy change, even without a manifest.
for marker_type in file symlink nonempty-directory; do
    reset_sandbox
    restart_marker="$BACKUP_BASE_DIR/audio-restart-alice.pending"
    case "$marker_type" in
        file) printf 'unexpected\n' > "$restart_marker" ;;
        symlink)
            ln -s missing "$restart_marker"
            printf '%s\n' configured alsa_output.test-analog-stereo > "$SIDECAR"
            ;;
        nonempty-directory)
            mkdir "$restart_marker"
            printf 'unexpected\n' > "$restart_marker/inspect-me"
            printf '%s\n' configured alsa_output.test-analog-stereo > "$SIDECAR"
            ;;
    esac
    uninstall_audio > "$SANDBOX/invalid-marker.out" 2>&1
    assert_eq 1 "$?" "$marker_type marker: incomplete uninstall"
    assert_contains "recreate an empty marker directory" "$WARN_LOG" "$marker_type marker: manual recovery guidance"
    assert_eq alice "$(pending_override_owners)" "$marker_type marker: retained for inspection"
    if [ "$marker_type" = nonempty-directory ]; then
        assert_eq unexpected "$(cat "$restart_marker/inspect-me")" "nonempty marker contents are preserved"
    fi
    assert_no_call "set-default" "$marker_type marker: no policy change"
    assert_no_call "systemctl --user restart" "$marker_type marker: no restart"
done

if ((EUID != 0)); then
    reset_sandbox
    mkdir "$BACKUP_BASE_DIR/audio-restart-alice.pending"
    chmod 000 "$BACKUP_BASE_DIR"
    uninstall_audio > "$SANDBOX/hidden-marker.out" 2>&1
    hidden_marker_rc=$?
    chmod 755 "$BACKUP_BASE_DIR"
    assert_eq 1 "$hidden_marker_rc" "hidden marker directory blocks sourced uninstall"
    assert_contains "Cannot enumerate recovery markers" "$WARN_LOG" "hidden marker access guidance"
    assert_eq alice "$(pending_override_owners)" "hidden marker retained"
fi

# A directory visible to this process is insufficient without a successful
# privileged lstat. An inconclusive probe must retain the obligation.
reset_sandbox
restart_marker="$BACKUP_BASE_DIR/audio-restart-alice.pending"
mkdir "$restart_marker"
(
    audio_read_probe() { return 2; }
    restart_pw_for_users alice
)
assert_eq 1 "$?" "unknown restart marker blocks session work"
assert_contains "Cannot verify restart marker" "$WARN_LOG" "unknown marker explains access recovery"
assert_no_call "systemctl --user restart" "unknown marker defers restart"
assert_success test -d "$restart_marker"
assert_success clear_override_restart_owner alice
assert_call_present "os.lstat(sys.argv[1]).st_mode" "marker type verified by privileged lstat before clearing"

reset_sandbox
printf 'BASELINE\n' > "$ASOUND_STATE"
FAIL_SYNC_FS=1 snapshot_asound_state > "$SANDBOX/fs-sync.out" 2>&1
assert_eq 1 "$?" "failed snapshot filesystem sync blocks install"
assert_contains "Verify the original against a trusted copy" "$SANDBOX/fs-sync.out" "filesystem sync error explains recovery"
assert_eq BASELINE "$(cat "$ASOUND_STATE")" "sync error leaves ALSA baseline intact"

# Simulate a candidate vanishing between enumeration and the final lstat.
printf '{"records":[{"target":"%s","component":"audio","was_existing":true}]}\n' "$ASOUND_STATE" > "$MANIFEST_FILE"
vanished_evidence="$(
    _MANIFEST_PY_HELPERS+=$'\ndef legacy_backup_candidates(base, target):\n    return [os.path.join(base, "vanished")]\n'
    manifest_asound_tolerant_evidence "$ASOUND_STATE"
)"
assert_eq $'true\ntrue' "$vanished_evidence" "vanished backup preserves ownership evidence without a replay path"

# Canonical aliases must agree with the rollback manifest key.
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{"version":"2.0","records":[{"target":"$(dirname "$ASOUND_STATE")/./$(basename "$ASOUND_STATE")","component":"audio","components":["audio"],"was_existing":true,"backup_path":"$SANDBOX/backups/asound-backup.state"}],"services":[],"groups":[]}
SEED_EOF
assert_eq "absent" "$(manifest_record_was_existing "")" "empty query is never a target alias"
assert_eq "absent false absent false" "$(manifest_asound_pre_read "")" "empty ALSA query has no match"
assert_eq "true" "$(manifest_record_was_existing "$ASOUND_STATE")" "canonical ALSA alias finds existing baseline"
assert_eq "true true absent false" "$(manifest_asound_pre_read "$ASOUND_STATE")" "canonical ALSA alias finds audio ownership"
assert_eq "true" "$(manifest_asound_tolerant_evidence "$ASOUND_STATE" | head -1)" "canonical ALSA alias retains tolerant evidence"
DRY_RUN=0 uninstall_audio > "$SANDBOX/alias-uninstall.out" 2>&1
alias_rc=$?
assert_eq "0" "$alias_rc" "canonical ALSA alias uninstalls"
assert_call_present "alsactl -I -f $SANDBOX/backups/asound-backup.state restore" "canonical ALSA alias reapplies restored mixer"

# A private timestamp root must not make an inaccessible legacy snapshot
# look absent to either evidence collection or a read-only rollback preview.
if [ "$(id -u)" -ne 0 ]; then
    reset_sandbox
    mkdir -p "$SANDBOX/backups/private$(dirname "$ASOUND_STATE")"
    printf 'baseline\n' > "$SANDBOX/backups/private$ASOUND_STATE"
    cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{"version":"2.0","records":[{"target":"$ASOUND_STATE","component":"audio","was_existing":true}],"services":[],"groups":[]}
SEED_EOF
    chmod 000 "$SANDBOX/backups/private"
    assert_eq "unknown" "$(manifest_asound_tolerant_evidence "$ASOUND_STATE" | head -1)" "private legacy backup leaves evidence unknown"
    DRY_RUN=1 rollback_component audio > "$SANDBOX/private-preview.out" 2>&1
    assert_contains "outcome for this record is unknown" "$SANDBOX/private-preview.out" "private legacy backup leaves preview unknown"
    chmod 700 "$SANDBOX/backups/private"
fi

# R6: both journal preparation and rollback must skip an older escape.
reset_sandbox
outside="$SANDBOX/escaped"
good="$BACKUP_BASE_DIR/20260102_000000"
mkdir -p "$outside$(dirname "$ASOUND_STATE")" "$good$(dirname "$ASOUND_STATE")"
ln -s "$outside" "$BACKUP_BASE_DIR/20260101_000000"
mkfifo "$outside$ASOUND_STATE"
printf 'saved\n' > "$good$ASOUND_STATE"
printf 'current\n' > "$ASOUND_STATE"
printf '{"records":[{"target":"%s","component":"audio","was_existing":true}]}\n' "$ASOUND_STATE" > "$MANIFEST_FILE"
assert_eq "$good$ASOUND_STATE" "$(manifest_asound_tolerant_evidence "$ASOUND_STATE" | sed -n '3p')" "R6 journal skips outside candidate"
ALSACTL_FAIL_RESTORE=1 uninstall_audio > "$SANDBOX/legacy-r6.out" 2>&1
assert_eq 1 "$?" "R6 injected mixer failure keeps the journal"
assert_eq saved "$(cat "$ASOUND_STATE")" "R6 rollback selects the same confined file"
assert_eq "$good$ASOUND_STATE" "$(alsa_journal_source read)" "R6 retry journal uses the restored original"
assert_success test -p "$outside$ASOUND_STATE"

# A dry-run without privilege must not label a private original as lost,
# promise to remove the marker, or schedule an unverified mixer replay.
if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$good"
    DRY_RUN=1 uninstall_audio > "$SANDBOX/indeterminate.out" 2>&1
    assert_eq 0 "$?" "R6 private journal preview remains nonfatal"
    assert_contains "indeterminate" "$DRYRUN_LOG" "R6 private journal preview reports uncertainty"
    assert_success test -s "$ALSA_MARKER"
    chmod 700 "$good"
    DRY_RUN=1 uninstall_audio > "$SANDBOX/verified.out" 2>&1
    assert_eq 0 "$?" "R6 readable journal preview succeeds"
    assert_contains "Would run alsactl -I -f $good$ASOUND_STATE" "$DRYRUN_LOG" "R6 readable journal names the exact source"
fi

reset_sandbox
mkdir -p "$good$(dirname "$ASOUND_STATE")"
: > "$good$ASOUND_STATE"
printf 'current\n' > "$ASOUND_STATE"
printf '{"records":[{"target":"%s","component":"audio","was_existing":true}]}\n' "$ASOUND_STATE" > "$MANIFEST_FILE"
uninstall_audio > "$SANDBOX/file-only.out" 2>&1
assert_eq 1 "$?" "R6 unavailable mixer replay is reported"
assert_success test -f "$ASOUND_STATE"
assert_success test ! -s "$ASOUND_STATE"
assert_contains "file rollback only" "$WARN_LOG" "R6 legacy empty baseline supports file restoration"
assert_no_call "alsactl -I" "R6 no mixer replay from empty file"

# A tracked, already removed override must never prompt during preview.
reset_sandbox
printf 'saved override\n' > "$BACKUP_BASE_DIR/override"
printf '{"records":[{"target":"%s","component":"audio","user":"alice","removed":true,"was_existing":true,"backup_path":"%s"}]}\n' "$LEGACY_CHELL" "$BACKUP_BASE_DIR/override" > "$MANIFEST_FILE"
DRY_RUN=1 deploy_wireplumber > "$SANDBOX/legacy-preview.out" 2>&1
assert_eq 0 "$?" "R6 absent override can be previewed"
assert_call_present "sudo -n python3 -I -c" "R6 saved override verification uses noninteractive credentials"
assert_no_call "sudo python3 -I -c" "R6 saved override preview cannot prompt"

# A type change after validation cannot publish an invalid snapshot.
reset_sandbox
: > "$ASOUND_STATE"
backup_file_manifest_aware "$ASOUND_STATE" audio 0 "" "" "" regular > "$SANDBOX/stage.out" 2>&1
assert_eq 1 "$?" "R6 invalid staged content rejected"
assert_success test ! -e "$MANIFEST_FILE"
assert_eq "" "$(ls -A "$BACKUP_BASE_DIR")" "R6 refused snapshot leaves no timestamp or staging copy"

# Legacy preview must match real rollback's non-hidden timestamp glob: a
# hidden staging directory is not a complete backup candidate.
reset_sandbox
mkdir -p "$SANDBOX/backups/.staging$(dirname "$ASOUND_STATE")"
printf 'baseline\n' > "$SANDBOX/backups/.staging$ASOUND_STATE"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{"version":"2.0","records":[{"target":"$ASOUND_STATE","component":"audio","was_existing":true}],"services":[],"groups":[]}
SEED_EOF
assert_eq "" "$(manifest_asound_tolerant_evidence "$ASOUND_STATE" | sed -n '3p')" "hidden staging backup is not audio evidence"
DRY_RUN=1 rollback_component audio > "$SANDBOX/hidden-preview.out" 2>&1
assert_eq "0" "$?" "hidden staging preview completes"
assert_contains "no usable backup was found" "$SANDBOX/hidden-preview.out" "hidden staging path is excluded from preview candidates"

# ---------------------------------------------------------------------------
# Scenario A: legacy overrides + pre-existing asound.state + wpctl pin
# install -> dry-run uninstall (no mutation) -> uninstall restores all
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-RULES\n' > "$LEGACY_RULES"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'ORIGINAL-STATE\n' > "$ASOUND_STATE"

printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    > "$SANDBOX/wpctl-status-n.txt"
wpctl_status_out="$(wpctl status)"
assert_eq "configured" "$(wpctl_configured_parse "$wpctl_status_out" | sed -n '1p')" "configured parser reads the Settings state (not the *-marked effective sink)"
assert_eq "alsa_output.test-analog-stereo" "$(wpctl_configured_parse "$wpctl_status_out" | sed -n '2p')" "configured parser reads the Settings Audio/Sink node name"
assert_eq "" "$(wpctl_configured_parse "$(printf 'Audio\n ├─ Sources:\n │  *   46. Mic\n')")" "configured parser is unavailable without a Settings section"
assert_eq "" "$(wpctl_configured_parse "")" "configured parser is unavailable on empty status"
assert_eq "" "$(wpctl_sink_entries "$(printf 'Audio\n ├─ Sources:\n │  *   46. Mic\n')")" "sink entries ignore a *-marked Source (no Sinks section)"
wpctl_names_out="$(wpctl status -n)"
renumbered_status="$(printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │      88. alsa_output.test-analog-stereo-surround [vol: 0.40]' \
    ' │      77. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' │  *   63. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' ├─ Sources:' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.test-analog-stereo')"
wpctl_sink_entries "$renumbered_status" > "$SANDBOX/sink-entries.txt"
assert_contains "$(printf '88\t%s' 'alsa_output.test-analog-stereo-surround')" "$SANDBOX/sink-entries.txt" "sink entries list every sink as id<TAB>name"
assert_eq "63" "$(wpctl_unique_sink_id_for_name "$renumbered_status" "alsa_output.test-analog-stereo")" "name resolution is exact: superstring sink listed first does not shadow the renumbered exact node"
unique_rc=0
unique_out="$(wpctl_unique_sink_id_for_name "$renumbered_status" "alsa_output.no-such-node")" || unique_rc=$?
assert_eq "" "$unique_out" "name resolution misses unknown nodes (no id printed)"
assert_eq "1" "$unique_rc" "name resolution of an unknown node returns rc 1"
dup_status="$(printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │      51. alsa_output.dup [vol: 0.40]' \
    ' │  *   63. alsa_output.dup [vol: 0.40]' \
    ' ├─ Sources:')"
unique_rc=0
unique_out="$(wpctl_unique_sink_id_for_name "$dup_status" "alsa_output.dup")" || unique_rc=$?
assert_eq "" "$unique_out" "ambiguous name resolution prints no id"
assert_eq "2" "$unique_rc" "ambiguous name resolution returns rc 2"
# Audio anchor: a Video section (with its own Sinks:) printed BEFORE
# Audio must be skipped — the Audio Sinks: block is the one resolved,
# and the *-marked video sink never masquerades as an audio sink.
video_first_status="$(printf '%s\n' \
    'Video' \
    ' ├─ Sinks:' \
    ' │  *   99. video.example-sink [vol: 0.40]' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │      77. alsa_output.test-analog-stereo [vol: 0.70]' \
    ' │  *   63. alsa_output.test-ssm4567 [vol: 0.40]' \
    ' ├─ Sources:')"
assert_eq "63" "$(wpctl_unique_sink_id_for_name "$video_first_status" "alsa_output.test-ssm4567")" "Audio anchor: Video-before-Audio status resolves the audio sink, not the video sink"
assert_eq "77" "$(wpctl_unique_sink_id_for_name "$video_first_status" "alsa_output.test-analog-stereo")" "Audio anchor: every audio sink in the post-Audio Sinks section resolves"
unique_rc=0
unique_out="$(wpctl_unique_sink_id_for_name "$video_first_status" "video.example-sink")" || unique_rc=$?
assert_eq "" "$unique_out" "Audio anchor: the pre-Audio Video sink is not resolvable as an audio sink"
assert_eq "1" "$unique_rc" "Audio anchor: video sink lookup misses (rc 1)"
# Legacy fragment: no top-level header at all before Sinks: still
# enters the first Sinks: block (old behaviour for header-less inputs).
legacy_fragment_status="$(printf '%s\n' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.legacy-fragment [vol: 0.40]' \
    ' │      46. alsa_input.test-mic [vol: 0.50]')"
assert_eq "41" "$(wpctl_unique_sink_id_for_name "$legacy_fragment_status" "alsa_output.legacy-fragment")" "Audio anchor: header-less fragment keeps legacy Sinks entry"
: > "$SANDBOX/wpctl.log"

assert_success snapshot_asound_state
assert_eq "LIVE-STATE" "$(cat "$ALSA_LIVE")" "A: live snapshot captured via alsactl -f store holds the simulated live controls"
assert_success deploy_wireplumber

if [ ! -e "$LEGACY_RULES" ] && [ ! -e "$LEGACY_CHELL" ]; then
    ok
else
    fail "legacy per-user configs should be removed at install"
fi
if [ -f "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "system WirePlumber config should be deployed"; fi
assert_file_cmp "$WP_SRC_AVS" "$WP_DST/50-avs-chell.conf" "deployed AVS WirePlumber config is byte-identical to its source"
assert_file_cmp "$WP_SRC_DISABLE" "$WP_DST/50-disable-suspend.conf" "deployed disable-suspend WirePlumber config is byte-identical to its source"

assert_eq "alice" "$(manifest_field "$LEGACY_RULES" user)" "legacy rules record carries user=alice"
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "legacy chell record carries user=alice"
rules_backup="$(manifest_field "$LEGACY_RULES" backup_path)"
chell_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "LEGACY-RULES" "$(cat "$rules_backup")" "legacy rules backup_path points at the timestamped copy"
assert_eq "LEGACY-CHELL" "$(cat "$chell_backup")" "legacy chell backup_path points at the timestamped copy"
assert_eq "audio" "$(manifest_field "$LEGACY_RULES" component)" "legacy record component is audio"
assert_eq "True" "$(manifest_field "$LEGACY_RULES" removed)" "legacy rules record carries removed=true after the successful rm"
assert_eq "True" "$(manifest_field "$LEGACY_CHELL" removed)" "legacy chell record carries removed=true after the successful rm"
assert_eq "True" "$(manifest_field "$ASOUND_STATE" was_existing)" "asound record: was_existing for a pre-existing state file"
assert_eq "<absent>" "$(manifest_field "$ASOUND_STATE" user)" "asound record is a system record (no user field)"
asound_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
assert_eq "ORIGINAL-STATE" "$(cat "$asound_backup")" "asound backup holds the pre-install bytes"

# Simulate the install-time mutations, incl. the wpctl default pin.
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
cap_out="$(capture_wpctl_configured "alice")"
assert_eq "configured" "$(printf '%s\n' "$cap_out" | sed -n '1p')" "install-top capture reads the configured state from Settings"
cap_name="$(printf '%s\n' "$cap_out" | sed -n '2p')"
assert_eq "alsa_output.test-analog-stereo" "$cap_name" "install-top capture reads the configured node name"
: > "$SANDBOX/wpctl.log"
assert_success snapshot_wpctl_default "configured" "$cap_name" "alice"
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "wpctl sidecar v2 line 1 captures the configured state"
assert_eq "alsa_output.test-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "wpctl sidecar line 2 captures the configured node name"
assert_eq "" "$(sed -n '3p' "$SIDECAR")" "wpctl sidecar v2 has no id/description line"
assert_success snapshot_wpctl_default "configured" "alsa_output.test-ssm4567" "alice"
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "wpctl sidecar is first-wins (reinstall keeps the pre-install policy)"
assert_eq "alsa_output.test-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "wpctl sidecar keeps the first captured node name"
assert_success wpctl_set_default_for_user "alice" "45"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "install pin calls wpctl set-default"

# Dry-run uninstall must mutate nothing.
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"
cp "$SANDBOX/systemctl.log" "$SANDBOX/systemctl.before"
set_default_count_before="$(grep -c '^set-default' "$SANDBOX/wpctl.log" || true)"
DRY_RUN=1 uninstall_audio > "$SANDBOX/uninstall-dry.out" 2>&1
dry_rc=$?
assert_eq "0" "$dry_rc" "dry-run uninstall succeeds as a preview"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "dry-run uninstall leaves asound.state untouched"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "dry-run uninstall must not resurrect the legacy file"; fi
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "dry-run uninstall keeps the wpctl sidecar"
assert_eq "alsa_output.test-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "dry-run uninstall leaves sidecar line 2 unchanged"
assert_contains "Would set configured default to alsa_output.test-analog-stereo" "$DRYRUN_LOG" "dry-run uninstall previews the configured-default restore by name"
assert_file_cmp "$SANDBOX/systemctl.before" "$SANDBOX/systemctl.log" "dry-run uninstall does not call systemctl (restart log unchanged)"
if cmp -s "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"; then
    ok
else
    fail "dry-run uninstall leaves the manifest untouched"
fi
assert_eq "$set_default_count_before" "$(grep -c '^set-default' "$SANDBOX/wpctl.log" || true)" "dry-run uninstall does not call wpctl set-default"
if grep -qx "restore" "$SANDBOX/alsactl.log"; then
    fail "dry-run uninstall must not run alsactl restore"
else
    ok
fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "A dry-run: no pending-reapply marker written in dry-run"; fi
assert_contains "Would run alsactl -I -f $ALSA_LIVE restore" "$DRYRUN_LOG" "A dry-run: preview names the -I live restore it would run"

# Real uninstall restores everything. First simulate a new
# WirePlumber session renumbering node ids (prior default 41 -> 63),
# with a superstring sink (...-analog-stereo-surround, id 88) listed
# FIRST: exact-name resolution must still pick 63, not 88.
# New session: drop any stub configured state the install pin
# created so the renumbered fixture is read verbatim.
clear_wpctl_stub_state
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │      88. alsa_output.test-analog-stereo-surround [vol: 0.40]' \
    ' │      77. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' │  *   63. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.test-analog-stereo' \
    > "$SANDBOX/wpctl-status-n.txt"
rules_backup_uid="$(stat -c %u "$rules_backup")"
rules_backup_gid="$(stat -c %g "$rules_backup")"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall.out" 2>&1
uninstall_rc=$?
assert_eq "0" "$uninstall_rc" "uninstall succeeds"
assert_eq "LEGACY-RULES" "$(cat "$LEGACY_RULES")" "uninstall restores the legacy rules file"
assert_eq "LEGACY-CHELL" "$(cat "$LEGACY_CHELL")" "uninstall restores the legacy chell file"
if [ "$(id -u)" = "0" ]; then
    # Rollback lchowns from the backup counterpart ONLY (#48 finding
    # 6): the restored file carries the backup's uid/gid exactly —
    # a root-owned backup stays root-owned even for a user-scoped
    # record; the record user is a fallback only when the counterpart
    # is missing/unstatable.
    assert_eq "$rules_backup_uid" "$(stat -c %u "$LEGACY_RULES")" "restored legacy file carries the backup counterpart uid"
    assert_eq "$rules_backup_gid" "$(stat -c %g "$LEGACY_RULES")" "T17: restored legacy file carries the backup counterpart gid"
else
    echo "SKIP: ownership assertions require root"
fi
assert_eq "ORIGINAL-STATE" "$(cat "$ASOUND_STATE")" "uninstall restores the pre-install asound.state"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "A: uninstall reapplies via alsactl -I -f <live snapshot> restore (-I always, explicit -f)"
assert_eq "LIVE-STATE" "$(cat "$SANDBOX/alsactl-applied.state")" "A: applied live state is the pre-install live snapshot (preferred over the persisted file)"
assert_no_call "alsactl restore" "A: never a bare plain alsactl restore (no -I)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "A: pending-reapply marker removed after successful alsactl restore"; fi
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "uninstall resolves the captured configured node name to its renumbered id and restores it"
assert_eq "alsa_output.test-analog-stereo" "$(wpctl_stub_configured "1000" "Audio/Sink")" "A: stub modeled set-default records the captured configured sink"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "uninstall of a configured policy never bare-clears (or clears at all)"
if grep -qx "set-default 41" "$SANDBOX/wpctl.log"; then
    fail "uninstall must not pin the stale session-scoped id 41 when the name resolves"
else
    ok
fi
if grep -qx "set-default 88" "$SANDBOX/wpctl.log"; then
    fail "uninstall must not pin the superstring sink id 88 listed before the exact node"
else
    ok
fi
if [ ! -e "$SIDECAR" ]; then ok; else fail "wpctl sidecar removed after the restore attempt"; fi
assert_eq "0" "$(manifest_count)" "uninstall drops all audio manifest records"
assert_exact_line "--user restart pipewire wireplumber" "$SANDBOX/systemctl.log" "uninstall restarts PipeWire/WirePlumber"
if [ ! -e "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "post-uninstall deployed system WirePlumber config should be gone"; fi

# ---------------------------------------------------------------------------
# Scenario B: asound.state absent at install -> uninstall removes the
# file alsactl created
# ---------------------------------------------------------------------------
reset_sandbox
assert_success snapshot_asound_state
assert_eq "False" "$(manifest_field "$ASOUND_STATE" was_existing)" "asound record: was_existing=false when absent"
printf 'CREATED-BY-INSTALL\n' > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-absent.out" 2>&1
absent_rc=$?
assert_eq "0" "$absent_rc" "uninstall with an absent-before asound.state succeeds"
if [ ! -e "$ASOUND_STATE" ]; then ok; else fail "uninstall removes the asound.state alsactl created"; fi
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "B: live controls existed even though no persisted file did — uninstall reapplies the live snapshot with -I -f"
assert_eq "LIVE-STATE" "$(cat "$SANDBOX/alsactl-applied.state")" "B: applied state is the captured live snapshot (persisted file removed by rollback)"
assert_no_call "alsactl -I -f $ASOUND_STATE restore" "B: persisted file is NOT restored/reapplied (it never existed before install)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "B: was_existing=false writes/keeps no pending marker"; fi
assert_eq "0" "$(manifest_count)" "absent-state record dropped after uninstall"
assert_exact_line "--user restart pipewire wireplumber" "$SANDBOX/systemctl.log" "uninstall with audio manifest records restarts the session (affected-session gating)"

# ---------------------------------------------------------------------------
# Scenario C: legacy backup failure (cp fails) leaves the legacy file
# in place and records nothing for it (pre-existing failure posture)
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
(
    export SUDO_CP_FAIL=1
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/deploy-failcp.out" 2>&1
c_rc=$?
assert_eq "1" "$c_rc" "Scenario C: deploy rc=1 when the legacy cp fails"
assert_eq "LEGACY-CHELL" "$(cat "$LEGACY_CHELL")" "failed legacy backup leaves the legacy file in place"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "failed legacy backup records no manifest entry"
assert_contains "Backup failed; leaving" "$WARN_LOG" "failed legacy backup is warned about"

# ---------------------------------------------------------------------------
# Scenario D: legacy reinstall handling. A user-recreated override with
# NEW content must refresh the recorded backup before removal (else the
# rm deletes it unrestored); an identical recreate keeps the first
# backup; an absent-at-reinstall file leaves the record untouched.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "D1: first install removes the legacy file"; fi
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "D1: reinstall removes the recreated legacy file"; fi
v2_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V2-RECREATED" "$(cat "$v2_backup")" "D1: recreated V2 refreshes the recorded backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-d1.out" 2>&1
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "D1: uninstall restores recreated V2, not stale V1"

reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'SAME\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
first_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
printf 'SAME\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
assert_eq "$first_backup" "$(manifest_field "$LEGACY_CHELL" backup_path)" "D2: identical recreate keeps the first backup_path"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-d2.out" 2>&1
assert_eq "SAME" "$(cat "$LEGACY_CHELL")" "D2: uninstall restores the identical legacy file"

reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "D3: absent-at-reinstall legacy file stays absent"; fi
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "D3: absent-at-reinstall keeps the original record"
d3_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V1" "$(cat "$d3_backup")" "D3: absent-at-reinstall keeps the original backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/uninstall-d3.out" 2>&1
assert_eq "V1" "$(cat "$LEGACY_CHELL")" "D3: uninstall restores the original legacy file"

# ---------------------------------------------------------------------------
# Scenario E2E (T1): real install_audio() end-to-end (UCM/DMI/sleep
# stubbed by the overrides above; snapshot/deploy/fix_mixers real
# against the alsactl/amixer/wpctl/systemctl stubs). CALL_LOG index
# ordering proves backup-before-mutate sequencing on the real path.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
DRY_RUN=0 install_audio > "$SANDBOX/e2e-install.out" 2>&1
e2e_rc=$?
assert_eq "0" "$e2e_rc" "E2E: install_audio succeeds against stubs"
assert_call_present "fix_ucm_fallbacks" "E2E: UCM fallback stub ran inside install_audio"
assert_call_present "fix_ucm_pcm_index" "E2E: UCM PCM-index stub ran inside install_audio"
assert_call_present "fix_ucm_ssm4567_bootsequence" "E2E: SSM4567 BootSequence stub ran inside install_audio"
assert_call_before "cp -a $ASOUND_STATE" "alsactl init" "E2E: asound snapshot cp precedes alsactl init"
assert_call_before "cp -a $ASOUND_STATE" "alsa-live-preinstall.state store" "E2E: persisted snapshot precedes the live alsactl -f store (persisted abort-gate first)"
assert_call_before "alsa-live-preinstall.state store" "alsactl init" "E2E: live alsactl -f store precedes alsactl init (captured before any mutation)"
assert_call_present "alsactl -f $ALSA_LIVE store" "E2E: live capture passes the explicit -f live snapshot path to alsactl store"
assert_call_before "cp -a $ASOUND_STATE" "fix_ucm_fallbacks" "E2E: asound snapshot cp precedes the UCM fallback step (snapshot before any mutation)"
assert_call_before "cp -a $ASOUND_STATE" "fix_ucm_ssm4567_bootsequence" "E2E: asound snapshot cp precedes fix_ucm_ssm4567_bootsequence"
assert_call_before "wpctl-default-alice.txt" "fix_ucm_ssm4567_bootsequence" "E2E: sidecar is written BEFORE fix_ucm_ssm4567_bootsequence"
assert_call_before "fix_ucm_pcm_index" "fix_ucm_ssm4567_bootsequence" "E2E: fix_ucm_pcm_index precedes fix_ucm_ssm4567_bootsequence"
assert_call_before "fix_ucm_ssm4567_bootsequence" "50-avs-chell.conf" "E2E: fix_ucm_ssm4567_bootsequence precedes deploy_wireplumber"
assert_call_before "fix_ucm_ssm4567_bootsequence" "alsactl init" "E2E: fix_ucm_ssm4567_bootsequence precedes alsactl init"
assert_call_before "fix_ucm_ssm4567_bootsequence" "amixer" "E2E: fix_ucm_ssm4567_bootsequence precedes amixer"
assert_call_before "alsactl init SSM4567" "amixer" "E2E: amixer calls happen after card-scoped alsactl init"
assert_call_before "amixer" "alsactl store SSM4567" "E2E: card-scoped alsactl store follows the amixer calls"
assert_call_present "cset name=DSP Volume 1500000000" "E2E: fix_mixers applies the SSM4567 DSP Volume cset"
assert_call_before "cset name=Left Speaker Switch off" "cget name=Left Speaker Switch" "E2E: pre-mute Left Speaker off precedes readback"
assert_call_before "cset name=Right Speaker Switch off" "cget name=Right Speaker Switch" "E2E: pre-mute Right Speaker off precedes readback"
assert_call_before "cset name=Left Amplifier Boost Switch off" "cget name=Left Amplifier Boost Switch" "E2E: pre-mute Left Boost off precedes readback"
assert_call_before "cset name=Right Amplifier Boost Switch off" "cget name=Right Amplifier Boost Switch" "E2E: pre-mute Right Boost off precedes readback"
assert_call_before "cget name=Left Speaker Switch" "cset name=Left Master Playback Volume 191" "E2E: pre-mute Left Speaker readback precedes Master cset"
assert_call_before "cget name=Right Speaker Switch" "cset name=Left Master Playback Volume 191" "E2E: pre-mute Right Speaker readback precedes Master cset"
assert_call_before "cget name=Left Amplifier Boost Switch" "cset name=Left Master Playback Volume 191" "E2E: pre-mute Left Boost readback precedes Master cset"
assert_call_before "cget name=Right Amplifier Boost Switch" "cset name=Left Master Playback Volume 191" "E2E: pre-mute Right Boost readback precedes Master cset"
assert_call_before "cset name=Left Master Playback Volume 191" "cget name=Left Master Playback Volume" "E2E: fix_mixers reads back Left Master after setting 191"
assert_call_before "cset name=Right Master Playback Volume 191" "cget name=Right Master Playback Volume" "E2E: fix_mixers reads back Right Master after setting 191"
assert_call_before "cget name=Left Master Playback Volume" "cset name=DSP Volume 1500000000" "E2E: Left Master readback precedes DSP Volume raise"
assert_call_before "cget name=Right Master Playback Volume" "cset name=DSP Volume 1500000000" "E2E: Right Master readback precedes DSP Volume raise"
assert_call_before "cset name=DSP Volume 1500000000" "cget name=DSP Volume" "E2E: DSP Volume raise precedes DSP readback"
assert_call_before "cget name=DSP Volume" "cset name=Left Speaker Switch on" "E2E: DSP Volume readback precedes Left Speaker Switch on"
assert_call_before "cget name=DSP Volume" "cset name=Right Speaker Switch on" "E2E: DSP Volume readback precedes Right Speaker Switch on"
assert_call_before "cget name=DSP Volume" "cset name=Left Amplifier Boost Switch on" "E2E: DSP Volume readback precedes Left Amplifier Boost Switch on"
assert_call_before "cget name=DSP Volume" "cset name=Right Amplifier Boost Switch on" "E2E: DSP Volume readback precedes Right Amplifier Boost Switch on"
assert_call_before "cset name=Left Speaker Switch on" "alsactl store SSM4567" "E2E: Left Speaker Switch on precedes alsactl store SSM4567"
assert_call_before "cset name=Right Speaker Switch on" "alsactl store SSM4567" "E2E: Right Speaker Switch on precedes alsactl store SSM4567"
assert_call_before "cset name=Left Amplifier Boost Switch on" "alsactl store SSM4567" "E2E: Left Amplifier Boost Switch on precedes alsactl store SSM4567"
assert_call_before "cset name=Right Amplifier Boost Switch on" "alsactl store SSM4567" "E2E: Right Amplifier Boost Switch on precedes alsactl store SSM4567"
assert_call_before "alsactl store SSM4567" "systemctl --user restart pipewire wireplumber" "E2E: alsactl store SSM4567 precedes PipeWire/WirePlumber restart"
assert_call_before "status -n" "set-default 45" "E2E: wpctl status snapshot precedes the set-default pin"
assert_call_before "wpctl-default-alice.txt" "set-default 45" "E2E: sidecar snapshot write (sudo mv to wpctl-default-alice.txt) precedes the set-default pin"
assert_call_before "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000 status" "fix_ucm_fallbacks" "E2E: configured-default capture status read happens BEFORE the UCM fallback step (capture at install top)"
assert_call_before "wpctl-default-alice.txt" "fix_ucm_fallbacks" "E2E: sidecar is written BEFORE the UCM fallback step (capture at install top)"
assert_call_present "systemctl --user restart pipewire wireplumber" "E2E: install restarts PipeWire/WirePlumber for the real user via restart_pw_for_user"
e2e_restart_line="$(call_first_line "systemctl --user restart pipewire wireplumber")"
e2e_pin_line="$(call_first_line "set-default 45")"
if [ -n "$e2e_restart_line" ] && [ -n "$e2e_pin_line" ]; then
    e2e_post_reverify_left="$(awk -v start="$e2e_restart_line" 'NR > start && index($0, "cget name=Left Master Playback Volume") { print NR; exit }' "$CALL_LOG")"
    e2e_post_reverify_right="$(awk -v start="$e2e_restart_line" 'NR > start && index($0, "cget name=Right Master Playback Volume") { print NR; exit }' "$CALL_LOG")"
else
    e2e_post_reverify_left=""
    e2e_post_reverify_right=""
fi
if [ -n "$e2e_restart_line" ] && [ -n "$e2e_pin_line" ] \
    && [ -n "$e2e_post_reverify_left" ] && [ "$e2e_post_reverify_left" -lt "$e2e_pin_line" ] \
    && [ -n "$e2e_post_reverify_right" ] && [ "$e2e_post_reverify_right" -lt "$e2e_pin_line" ]; then
    ok
else
    fail "E2E: post-restart Left and Right Master re-verify must run between restart@${e2e_restart_line:-none} and set-default@${e2e_pin_line:-none} (got Left=${e2e_post_reverify_left:-none}, Right=${e2e_post_reverify_right:-none})"
fi
assert_call_before "alsactl store SSM4567" "set-default 45" "E2E: pin happens after mixer store"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000 set-default 45" "E2E: pin ran in alice's sandbox runtime session"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "E2E: install pins the SSM4567 sink"
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "E2E: sidecar v2 line 1 captures the pre-install configured state"
assert_eq "alsa_output.old-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "E2E: sidecar line 2 captures the pre-install configured node name"
assert_eq "" "$(sed -n '3p' "$SIDECAR")" "E2E: sidecar v2 has no description line"
assert_contains "speaker-test -D plughw:SSM4567,0" "$INFO_LOG" "E2E: step 5 prints speaker-test -D plughw:SSM4567,0 when Master readback is 191 and install succeeds"
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "E2E: legacy config removed by install_audio"; fi
assert_file_cmp "$WP_SRC_AVS" "$WP_DST/50-avs-chell.conf" "E2E: deployed AVS config byte-identical to source"
assert_file_cmp "$WP_SRC_DISABLE" "$WP_DST/50-disable-suspend.conf" "E2E: deployed disable-suspend config byte-identical to source"

# E2E-empty-cget: when amixer cget returns empty (rc=2), fix_mixers() must
# keep DSP Volume unraised, defensively mute Speaker/Boost switches, skip
# alsactl store, return 1, and step 5 must withhold speaker-test.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
AMIXER_EMPTY_CGET=1 DRY_RUN=0 install_audio > "$SANDBOX/e2e-empty-cget.out" 2>&1
e2e_empty_rc=$?
assert_eq "1" "$e2e_empty_rc" "E2E-empty-cget: install_audio returns 1 when amixer cget returns empty (rc=2)"
assert_no_call "cset name=DSP Volume" "E2E-empty-cget: DSP Volume must not be raised when Master readback is empty"
assert_no_call "cset name=Left Speaker Switch on" "E2E-empty-cget: Left Speaker Switch must stay off"
assert_no_call "cset name=Right Speaker Switch on" "E2E-empty-cget: Right Speaker Switch must stay off"
assert_no_call "cset name=Left Amplifier Boost Switch on" "E2E-empty-cget: Left Amplifier Boost Switch must stay off"
assert_no_call "cset name=Right Amplifier Boost Switch on" "E2E-empty-cget: Right Amplifier Boost Switch must stay off"
assert_call_present "cset name=Left Speaker Switch off" "E2E-empty-cget: Left Speaker Switch defensively muted"
assert_call_present "cset name=Right Speaker Switch off" "E2E-empty-cget: Right Speaker Switch defensively muted"
assert_call_present "cset name=Left Amplifier Boost Switch off" "E2E-empty-cget: Left Amplifier Boost Switch defensively muted"
assert_call_present "cset name=Right Amplifier Boost Switch off" "E2E-empty-cget: Right Amplifier Boost Switch defensively muted"
assert_no_call "alsactl store" "E2E-empty-cget: alsactl store must be skipped when SSM4567 Master readback is unsafe"
assert_no_call "systemctl --user restart" "E2E-empty-cget: PipeWire/WirePlumber restart must be skipped when SSM4567 safety is unverified"
assert_no_call "set-default" "E2E-empty-cget: wpctl set-default pin must be skipped when SSM4567 safety is unverified"
assert_contains "Playback test recommendation withheld" "$WARN_LOG" "E2E-empty-cget: step 5 withholds playback recommendation when amixer cget returns empty (rc=2)"
if grep -qF "speaker-test" "$INFO_LOG" "$SANDBOX/e2e-empty-cget.out"; then
    fail "E2E-empty-cget: step 5 must not print speaker-test when amixer cget returns empty (rc=2)"
else
    ok
fi

# E2E-fail: the asound snapshot cp fails (only cps touching the asound
# path) -> install_audio aborts at its first step with no mutations.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-RULES\n' > "$LEGACY_RULES"
printf 'S0\n' > "$ASOUND_STATE"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export SUDO_CP_FAIL="$ASOUND_STATE"
DRY_RUN=0 install_audio > "$SANDBOX/e2e-fail.out" 2>&1
e2e_fail_rc=$?
unset SUDO_CP_FAIL
assert_eq "1" "$e2e_fail_rc" "E2E-fail: install rc=1 when the asound snapshot cp fails"
assert_call_present "cp -a $ASOUND_STATE" "E2E-fail: asound snapshot cp was attempted (and logged)"
assert_no_call "alsactl init" "E2E-fail: no alsactl init after snapshot failure"
assert_no_call "alsa-live-preinstall.state" "E2E-fail: no live alsactl -f store after the persisted snapshot abort (persisted gate first)"
assert_no_call "amixer" "E2E-fail: no amixer after snapshot failure"
assert_no_call "set-default" "E2E-fail: no wpctl pin after snapshot failure"
assert_no_call "fix_ucm_fallbacks" "E2E-fail: no UCM fallback step after snapshot failure"
assert_no_call "fix_ucm_pcm_index" "E2E-fail: no UCM PCM-index step after snapshot failure"
assert_no_call "fix_ucm_ssm4567_bootsequence" "E2E-fail: no SSM4567 BootSequence step after snapshot failure"
assert_no_call "wpctl-default-alice.txt" "E2E-fail: no configured-default capture/sidecar after the asound snapshot abort (capture runs after it)"
assert_no_call "wpctl XDG_RUNTIME_DIR=" "E2E-fail: no wpctl session read after the asound snapshot abort"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "E2E-fail: legacy WP files untouched by aborted install"
if [ ! -e "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "E2E-fail: no system WP config deployed by aborted install"; fi

# An out-of-scope system record can be skipped by generic rollback with rc=0.
# Audio uninstall must preserve the sidecar and avoid restarting the session.
reset_sandbox
printf '%s\n' "configured" "alsa_output.test-analog-stereo" > "$SIDECAR"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{"version":"2.0","records":[{"target":"/outside-audio-test/retained.conf","component":"audio","was_existing":false}],"services":[],"groups":[]}
SEED_EOF
DRY_RUN=0 uninstall_audio > "$SANDBOX/scope-skip.out" 2>&1
scope_rc=$?
if [ "$scope_rc" -ne 0 ]; then ok; else fail "scope skip must fail audio uninstall"; fi
if [ -f "$SIDECAR" ]; then ok; else fail "scope skip must retain WP sidecar"; fi
assert_eq "1" "$(manifest_count)" "scope skip retains manifest record"
assert_no_call "systemctl --user restart" "scope skip does not restart user audio"
assert_no_call "set-default" "scope skip does not consume configured default"

# ---------------------------------------------------------------------------
# Scenario T5a: sidecar present + manifest deleted -> uninstall still
# restores the wpctl default by resolved name; dry variant keeps it.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "configured" "alsa_output.test-analog-stereo" > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
DRY_RUN=1 uninstall_audio > "$SANDBOX/t5a-dry.out" 2>&1
t5a_dry_rc=$?
assert_eq "0" "$t5a_dry_rc" "T5a: dry no-manifest uninstall succeeds as a preview"
if [ -f "$SIDECAR" ]; then ok; else fail "T5a: dry run keeps the sidecar"; fi
assert_no_call "set-default" "T5a: dry run performs no set-default"
assert_no_call "clear-default" "T5a: dry run performs no clear-default"
assert_contains "Would set configured default to alsa_output.test-analog-stereo" "$DRYRUN_LOG" "T5a: dry preview names the configured sink it would pin"
: > "$SANDBOX/wpctl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t5a.out" 2>&1
t5a_rc=$?
assert_eq "0" "$t5a_rc" "T5a: no-manifest uninstall with sidecar succeeds"
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T5a: set-default resolves the sidecar node name to its renumbered id"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T5a: sidecar removed after successful restore"; fi

# A lone dangling sidecar is still recovery evidence and must surface as
# unreadable, even when there is no manifest or other recovery state.
reset_sandbox
ln -s missing-snapshot "$SIDECAR"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t5a-dangling.out" 2>&1
assert_eq 1 "$?" "T5a dangling: uninstall reports incomplete recovery"
assert_contains "unreadable wpctl default sidecar" "$WARN_LOG" "T5a dangling: recovery problem reported"
if [ -L "$SIDECAR" ]; then ok; else fail "T5a dangling: sidecar retained"; fi
assert_no_call "set-default" "T5a dangling: no policy change"

# ---------------------------------------------------------------------------
# Scenario T5b: corrupt manifest + sidecar -> uninstall fails before
# any alsactl/wpctl/systemctl mutation; sidecar intact.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "configured" "alsa_output.test-analog-stereo" > "$SIDECAR"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/expected-garbage"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
cp "$SIDECAR" "$SANDBOX/expected-sidecar"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t5b.out" 2>&1
t5b_rc=$?
if [ "$t5b_rc" -ne 0 ]; then ok; else fail "T5b: corrupt-manifest uninstall must fail"; fi
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "T5b: v2 sidecar intact after corrupt-manifest abort"
assert_file_cmp "$SANDBOX/expected-sidecar" "$SIDECAR" "T5b: sidecar intact whole-file after corrupt-manifest abort"
assert_no_call "alsactl restore" "T5b: no alsactl restore attempted"
assert_no_call "set-default" "T5b: no wpctl set-default attempted"
assert_no_call "systemctl --user restart" "T5b: no systemctl restart attempted"
assert_eq "CORRUPT" "$(manifest_count)" "T5b/T12: manifest_count reports CORRUPT instead of masking it as 0"
assert_file_cmp "$SANDBOX/expected-garbage" "$SANDBOX/manifest/install-manifest.json" "T5b: corrupt manifest left byte-identical"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "T5b: NO pending marker for corrupt-without-evidence (R3-4b: unparsable manifest, no live snapshot, no attributable record, no sentinel)"; fi
assert_contains "Cannot determine ALSA ownership" "$WARN_LOG" "T5b: corrupt-without-evidence warns ownership cannot be determined (mixer untouched, repair + retry)"

# ---------------------------------------------------------------------------
# Scenario T6: restore_wpctl_default table (direct, hand-written
# sidecars + stub fixtures).
# ---------------------------------------------------------------------------
# Configured node gone (disconnected previously-configured sink):
# rc!=0, no pin of any kind, sidecar KEPT for retry/manual recovery.
reset_sandbox
printf '%s\n' "configured" "alsa_output.gone-node" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. alsa_output.other-node [vol: 0.40]' \
    ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' \
    'Settings' ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.gone-node' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. OtherDesc [vol: 0.40]' \
    ' │      45. SSM4567 HiFi [vol: 0.70]' \
    ' ├─ Sources:' \
    'Settings' ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.gone-node' > "$SANDBOX/wpctl-status.txt"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-gone.out" 2>&1
t6_rc=$?
if [ "$t6_rc" -ne 0 ]; then ok; else fail "T6 node-gone: restore must fail when the configured sink is gone"; fi
assert_no_call "set-default" "T6 node-gone: nothing is pinned when the configured sink is gone"
assert_no_call "clear-default" "T6 node-gone: nothing is cleared when the configured sink is gone"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 node-gone: sidecar KEPT for retry"; fi
assert_contains "alsa_output.gone-node" "$WARN_LOG" "T6 node-gone: warning names the configured sink"
assert_contains "no longer present" "$WARN_LOG" "T6 node-gone: warning explains the deferral"
assert_contains "kept for retry/manual recovery" "$WARN_LOG" "T6 node-gone: warning keeps the sidecar for manual recovery"

# Description is NEVER identity: the configured node.name is gone,
# but a DIFFERENT sink now carries the old friendly description.
# The old description fallback would pin that wrong sink; the
# configured restore must fail closed instead (rc!=0, no pin, kept).
reset_sandbox
printf '%s\n' "configured" "alsa_output.old-node" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. alsa_output.other-node [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      77. Friendly Old Sink [vol: 0.40]' \
    ' │  *   63. OtherDesc [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status.txt"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-desc.out" 2>&1
t6_rc=$?
if [ "$t6_rc" -ne 0 ]; then ok; else fail "T6 desc-not-identity: restore must fail when only a description matches an absent node"; fi
assert_no_call "set-default" "T6 desc-not-identity: the description-matching sink 77 is NOT pinned"
assert_no_call "clear-default" "T6 desc-not-identity: nothing is cleared on a configured-policy failure"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 desc-not-identity: sidecar KEPT for retry"; fi

# Shared friendly description, unique node.name: pins by NAME only
# (sink B carries A's exact description but a different node.name).
reset_sandbox
printf '%s\n' "configured" "alsa_output.real-a" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      61. alsa_output.real-a [vol: 0.40]' \
    ' │  *   62. alsa_output.other-b [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      61. Built-in Audio Analog Stereo [vol: 0.40]' \
    ' │  *   62. Built-in Audio Analog Stereo [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status.txt"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-sharedesc.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 shared-desc: unique node.name restores despite a shared description"
assert_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T6 shared-desc: pins the uniquely-named sink A"
assert_no_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T6 shared-desc: same-description sink B is not pinned"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 shared-desc: sidecar removed"; fi

# Legacy named sidecar (id line + name line 2 + desc line 3): the
# name alone resolves; the description line is ignored even when it
# points at a different sink, and the stored id is never pinned.
reset_sandbox
printf '%s\n' "41" "alsa_output.legacy-node" "WrongDescPointingElsewhere" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      71. alsa_output.legacy-node [vol: 0.40]' \
    ' │  *   45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      72. WrongDescPointingElsewhere [vol: 0.40]' \
    ' │  *   71. LegacySinkDesc [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status.txt"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-legacy.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 legacy-named: restore succeeds by line-2 name only"
assert_exact_line "set-default 71" "$SANDBOX/wpctl.log" "T6 legacy-named: pins the name-resolved id"
assert_no_exact_line "set-default 72" "$SANDBOX/wpctl.log" "T6 legacy-named: description-pointed sink is not pinned"
assert_no_exact_line "set-default 41" "$SANDBOX/wpctl.log" "T6 legacy-named: stored legacy id is not pinned"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 legacy-named: sidecar removed"; fi

# Legacy id-only sidecar (single line): FAIL CLOSED — the stored
# session-scoped id may now belong to a different node; never pin
# it. rc!=0, no pin, sidecar KEPT with manual-recovery instructions.
reset_sandbox
printf '%s\n' "41" > "$SIDECAR"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-legacyid.out" 2>&1
t6_rc=$?
if [ "$t6_rc" -ne 0 ]; then ok; else fail "T6 legacy-idonly: restore must fail closed"; fi
assert_no_call "set-default" "T6 legacy-idonly: stored id is NEVER pinned"
assert_no_call "clear-default" "T6 legacy-idonly: nothing is cleared either"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 legacy-idonly: sidecar KEPT for manual recovery"; fi
assert_contains "never pinned" "$WARN_LOG" "T6 legacy-idonly: warning states the stored id is never pinned"
assert_contains "manual recovery" "$WARN_LOG" "T6 legacy-idonly: warning gives manual-recovery instructions"
assert_contains "clear-default 0" "$WARN_LOG" "T6 legacy-idonly: manual recovery teaches clear-default 0 (the Settings index, never a node id)"

# Duplicate exact node names: ambiguous — refuse (fail closed),
# never pin the first/last guess; sidecar KEPT, rc!=0.
reset_sandbox
printf '%s\n' "configured" "alsa_output.dup" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      51. alsa_output.dup [vol: 0.40]' \
    ' │  *   63. alsa_output.dup [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-dup.out" 2>&1
t6_rc=$?
if [ "$t6_rc" -ne 0 ]; then ok; else fail "T6 duplicate: ambiguous restore must fail"; fi
assert_no_call "set-default" "T6 duplicate: neither duplicate id is pinned"
assert_no_call "clear-default" "T6 duplicate: nothing is cleared on a configured-policy failure"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 duplicate: sidecar KEPT for retry"; fi
assert_contains "ambiguous" "$WARN_LOG" "T6 duplicate: warning explains the ambiguity"

# Malformed sidecars in one pass: bad state keyword, configured
# with an empty name, unset WITH a name, v2 with an extra garbage
# line 3, bad user 9bad, and an empty file — all preserved, rc=1,
# warned. Dry variant keeps the file.
reset_sandbox
printf '%s\n' "bogus" "alsa_output.x" > "$SIDECAR"
printf '%s\n' "configured" "" > "$SANDBOX/backups/wpctl-default-bob.txt"
printf '%s\n' "unset" "alsa_output.x" > "$SANDBOX/backups/wpctl-default-carol.txt"
printf '%s\n' "configured" "alsa_output.x" "garbage-line-3" > "$SANDBOX/backups/wpctl-default-dave.txt"
printf '%s\n' "configured" "alsa_output.x" > "$SANDBOX/backups/wpctl-default-9bad.txt"
: > "$SANDBOX/backups/wpctl-default-empty.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-malformed.out" 2>&1
t6_rc=$?
assert_eq "1" "$t6_rc" "T6 malformed: manual recovery required"
if [ -e "$SIDECAR" ]; then ok; else fail "T6 malformed: bad-state-keyword sidecar retained"; fi
if [ -e "$SANDBOX/backups/wpctl-default-bob.txt" ]; then ok; else fail "T6 malformed: configured-with-empty-name sidecar retained"; fi
if [ -e "$SANDBOX/backups/wpctl-default-carol.txt" ]; then ok; else fail "T6 malformed: unset-with-name sidecar retained"; fi
if [ -e "$SANDBOX/backups/wpctl-default-dave.txt" ]; then ok; else fail "T6 malformed: extra-garbage-line sidecar retained"; fi
if [ -e "$SANDBOX/backups/wpctl-default-9bad.txt" ]; then ok; else fail "T6 malformed: bad-user (9bad) sidecar retained"; fi
if [ -e "$SANDBOX/backups/wpctl-default-empty.txt" ]; then ok; else fail "T6 malformed: empty sidecar retained"; fi
assert_contains "malformed wpctl default sidecar" "$WARN_LOG" "T6 malformed: retention is warned about"

reset_sandbox
printf '%s\n' "bogus" "alsa_output.x" > "$SIDECAR"
DRY_RUN=1 restore_wpctl_default > "$SANDBOX/t6-malformed-dry.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 malformed-dry: preview succeeds"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 malformed-dry: malformed sidecar NOT removed in dry-run"; fi
assert_contains "manual recovery" "$WARN_LOG" "T6 malformed-dry: dry warning announces the need for recovery"

# Two sidecars (alice + bob hand-placed): both restored by owner.
reset_sandbox
printf '%s\n' "configured" "alsa_output.node-a" > "$SIDECAR"
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      61. alsa_output.node-a [vol: 0.40]' \
    ' │      62. alsa_output.node-b [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-two.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 two-sidecars: both owners restored in one pass"
assert_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T6 two-sidecars: alice node pinned at its resolved id"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T6 two-sidecars: bob node pinned at its resolved id"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001 set-default 62" "T6 two-sidecars: bob pin ran in bob's runtime session (1001)"
if [ ! -e "$SIDECAR" ] && [ ! -e "$SIDECAR_BOB" ]; then ok; else fail "T6 two-sidecars: both sidecars removed"; fi

# Other-user sidecar while TEST_REAL_USER=alice: still restored by
# the filename owner (bob, runtime 1001), never via alice's session.
reset_sandbox
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      62. alsa_output.node-b [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
export TEST_REAL_USER=alice
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-other.out" 2>&1
t6_rc=$?
unset TEST_REAL_USER
assert_eq "0" "$t6_rc" "T6 other-user: bob sidecar restored while real user is alice"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T6 other-user: bob node pinned at its resolved id"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001 set-default 62" "T6 other-user: pin used the filename owner's (bob) runtime dir"
if [ ! -e "$SIDECAR_BOB" ]; then ok; else fail "T6 other-user: bob sidecar removed"; fi

# UNSET policy captured; a sink is configured NOW (the install pin):
# restore clears ONLY the Audio/Sink configured entry via
# `clear-default 0` (the Settings index — never a live node id,
# never bare), rc=0, sidecar removed, sources/video intact.
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "alsa_input.test-mic" "v4l2_input.test-cam"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      41. alsa_output.test-analog-stereo [vol: 0.40]' \
    ' │  *   45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-unset-clear.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 unset-clear: restore succeeds"
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "T6 unset-clear: clears the Audio/Sink configured entry by Settings index 0"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "T6 unset-clear: NEVER passes a live node id to clear-default"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "T6 unset-clear: NEVER the bare clear-default form (would clear sources/video too)"
assert_no_call "set-default" "T6 unset-clear: no set-default for an unset policy"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "T6 unset-clear: stub Audio/Sink is now unset"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "T6 unset-clear: stub Audio/Source unchanged"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "T6 unset-clear: stub Video/Source unchanged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 unset-clear: sidecar removed"; fi
cap_out="$(capture_wpctl_configured "alice")"
assert_eq "unset" "$(printf '%s\n' "$cap_out" | sed -n '1p')" "T6 unset-clear: installer's own capture now reads unset end state"

# UNSET captured and STILL unset now: success, no clear/set at all,
# sidecar removed, stub state untouched.
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "" "alsa_input.test-mic" "v4l2_input.test-cam"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-unset-still.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 unset-still: already-unset restores successfully"
assert_no_call "clear-default" "T6 unset-still: no clear needed when already unset"
assert_no_call "set-default" "T6 unset-still: no set-default for an unset policy"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "T6 unset-still: stub Audio/Sink still unset"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "T6 unset-still: stub Audio/Source unchanged"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "T6 unset-still: stub Video/Source unchanged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 unset-still: sidecar removed"; fi

# UNSET captured, currently configured sink has DISAPPEARED from the
# sinks list (INVERTED for R3-1): clearing Settings index 0 needs
# no live node, so this now SUCCEEDS — the stale configured entry
# is removed even though its sink is gone. (The built-in-flavour
# leg of the same regression is N2 below.)
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.gone-current" "alsa_input.test-mic" "v4l2_input.test-cam"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   63. alsa_output.other-node [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-unset-gone.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 unset-gone (inverted): absent current sink still clears successfully"
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "T6 unset-gone (inverted): clears by Settings index 0 with no live node"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "T6 unset-gone (inverted): never passes a live node id"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "T6 unset-gone (inverted): NEVER the bare clear-default form"
assert_no_call "set-default" "T6 unset-gone (inverted): no set-default for an unset policy"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "T6 unset-gone (inverted): stub Audio/Sink is now unset"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "T6 unset-gone (inverted): stub Audio/Source unchanged"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "T6 unset-gone (inverted): stub Video/Source unchanged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T6 unset-gone (inverted): sidecar removed"; fi

# clear-default failure: rc!=0, sidecar kept for retry, stub state
# unmutated.
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "alsa_input.test-mic" "v4l2_input.test-cam"
export WPCTL_FAIL_CLEAR_DEFAULT=1
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t6-unset-clearfail.out" 2>&1
t6_rc=$?
unset WPCTL_FAIL_CLEAR_DEFAULT
if [ "$t6_rc" -ne 0 ]; then ok; else fail "T6 unset-clearfail: restore must fail when clear-default fails"; fi
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "T6 unset-clearfail: index-0 clear was attempted"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "T6 unset-clearfail: never passes a live node id"
if [ -f "$SIDECAR" ]; then ok; else fail "T6 unset-clearfail: sidecar KEPT for retry"; fi
assert_eq "alsa_output.test-ssm4567" "$(wpctl_stub_configured "1000" "Audio/Sink")" "T6 unset-clearfail: stub Audio/Sink unmutated on failure"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "T6 unset-clearfail: stub Audio/Source unmutated on failure"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "T6 unset-clearfail: stub Video/Source unmutated on failure"
assert_contains "sidecar kept" "$WARN_LOG" "T6 unset-clearfail: deferral is warned about"

# Dry-run previews (one pass, three owners): configured-unique,
# unset-currently-configured, and configured-gone. Accurate wording,
# no mutation, no removal.
reset_sandbox
printf '%s\n' "configured" "alsa_output.node-a" > "$SIDECAR"
printf '%s\n' "unset" "" > "$SIDECAR_BOB"
printf '%s\n' "configured" "alsa_output.gone-node" > "$SANDBOX/backups/wpctl-default-carol.txt"
seed_wpctl_configured_state "1001" "alsa_output.node-b-current" "alsa_input.bob-mic" "v4l2_input.bob-cam"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      61. alsa_output.node-a [vol: 0.40]' \
    ' │      62. alsa_output.node-b-current [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   62. CurrentSink [vol: 0.40]' \
    ' ├─ Sources:' \
    'Settings' ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.node-b-current' > "$SANDBOX/wpctl-status.txt"
DRY_RUN=1 restore_wpctl_default > "$SANDBOX/t6-dry-previews.out" 2>&1
t6_rc=$?
assert_eq "0" "$t6_rc" "T6 dry-previews: preview pass succeeds"
assert_contains "Would set configured default to alsa_output.node-a" "$DRYRUN_LOG" "T6 dry-previews: configured preview wording"
assert_contains "Would clear wpctl configured Audio/Sink default for bob (currently 'alsa_output.node-b-current') via clear-default 0" "$DRYRUN_LOG" "T6 dry-previews: unset preview wording"
assert_contains "Would fail" "$DRYRUN_LOG" "T6 dry-previews: unresolvable preview announces failure"
assert_contains "kept for retry" "$DRYRUN_LOG" "T6 dry-previews: failure preview keeps the sidecar"
assert_no_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T6 dry-previews: dry run performs no set-default"
assert_no_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "T6 dry-previews: dry run performs no clear-default"
assert_eq "alsa_output.node-b-current" "$(wpctl_stub_configured "1001" "Audio/Sink")" "T6 dry-previews: bob stub Audio/Sink unchanged by dry run"
assert_eq "alsa_input.bob-mic" "$(wpctl_stub_configured "1001" "Audio/Source")" "T6 dry-previews: bob stub Audio/Source unchanged by dry run"
assert_eq "v4l2_input.bob-cam" "$(wpctl_stub_configured "1001" "Video/Source")" "T6 dry-previews: bob stub Video/Source unchanged by dry run"
if [ -f "$SIDECAR" ] && [ -f "$SIDECAR_BOB" ] && [ -f "$SANDBOX/backups/wpctl-default-carol.txt" ]; then ok; else fail "T6 dry-previews: dry run removes no sidecar"; fi

# ---------------------------------------------------------------------------
# Scenario N1: wpctl stub validation table (direct stub calls).
# clear-default accepts only the Settings indices 0/1/2 (and the
# media-class names, modelling current upstream); a live node id,
# out-of-range/garbage values and extra args are rejected with no
# mutation. The bare form clears all three kinds on real wpctl and
# is modelled faithfully so state assertions catch a regression to
# it. set-default takes a live node id and records that node's
# kind+name in the stub state.
# ---------------------------------------------------------------------------
reset_sandbox
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
for n1_bad in 45 3 -1 foo 0junk; do
    n1_rc=0
    XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default "$n1_bad" 2> /dev/null || n1_rc=$?
    if [ "$n1_rc" -ne 0 ]; then ok; else fail "N1 stub-validation: clear-default $n1_bad must be rejected"; fi
done
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default 0 1 2> /dev/null || n1_rc=$?
if [ "$n1_rc" -ne 0 ]; then ok; else fail "N1 stub-validation: clear-default with extra args must be rejected"; fi
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: rejected clears leave Audio/Sink untouched"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: rejected clears leave Audio/Source untouched"
assert_eq "v4l2_input.stub-video0" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: rejected clears leave Video/Source untouched"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default 0 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: clear-default 0 succeeds"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: clear-default 0 clears Audio/Sink"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: clear-default 0 leaves Audio/Source"
assert_eq "v4l2_input.stub-video0" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: clear-default 0 leaves Video/Source"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default 1 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: clear-default 1 succeeds"
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: clear-default 1 leaves Audio/Sink"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: clear-default 1 clears Audio/Source"
assert_eq "v4l2_input.stub-video0" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: clear-default 1 leaves Video/Source"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default 2 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: clear-default 2 succeeds"
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: clear-default 2 leaves Audio/Sink"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: clear-default 2 leaves Audio/Source"
assert_eq "" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: clear-default 2 clears Video/Source"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default Audio/Sink 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: clear-default Audio/Sink (name form) succeeds"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: name form clears Audio/Sink only"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: Audio/Sink name form leaves Audio/Source"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default Audio/Source 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: clear-default Audio/Source (name form) succeeds"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: name form clears Audio/Source only"
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: Audio/Source name form leaves Audio/Sink"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default Video/Source 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: clear-default Video/Source (name form) succeeds"
assert_eq "" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: name form clears Video/Source only"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: Video/Source name form leaves Audio/Source"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl clear-default 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: bare clear-default succeeds in the stub (faithful model)"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: bare clear-default clears Audio/Sink too"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: bare clear-default clears Audio/Source too"
assert_eq "" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: bare clear-default clears Video/Source too"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default 45 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: set-default 45 (known built-in sink) succeeds"
assert_eq "SSM4567 HiFi" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: set-default 45 records that sink as Audio/Sink"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: set-default 45 leaves Audio/Source"
assert_eq "v4l2_input.stub-video0" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: set-default 45 leaves Video/Source"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default 46 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: set-default 46 (known built-in source) succeeds"
assert_eq "Built-in Audio Mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: set-default 46 records that source as Audio/Source"
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: set-default 46 leaves Audio/Sink"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default 999 2> /dev/null || n1_rc=$?
if [ "$n1_rc" -ne 0 ]; then ok; else fail "N1 stub-validation: set-default 999 (unknown node) must be rejected"; fi
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: rejected set-default leaves Audio/Sink untouched"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default 2> /dev/null || n1_rc=$?
if [ "$n1_rc" -ne 0 ]; then ok; else fail "N1 stub-validation: set-default with no argument must be rejected"; fi
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default abc 2> /dev/null || n1_rc=$?
if [ "$n1_rc" -ne 0 ]; then ok; else fail "N1 stub-validation: set-default abc must be rejected"; fi
assert_eq "Built-in Audio Mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: rejected set-defaults leave Audio/Source untouched"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   45. alsa_output.test-ssm4567 [vol: 0.70]' \
    'Video' ' ├─ Sinks:' \
    ' │      98. video.example-sink [vol: 0.40]' \
    ' ├─ Sources:' \
    ' │      99. v4l2_input.test-cam [vol: 0.40]' > "$SANDBOX/wpctl-status-n.txt"
seed_wpctl_configured_state "1000" "alsa_output.stub-sink0" "alsa_input.stub-source0" "v4l2_input.stub-video0"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default 99 2> /dev/null || n1_rc=$?
assert_eq "0" "$n1_rc" "N1 stub-validation: set-default 99 (video source) succeeds"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: set-default 99 records the camera as Video/Source"
assert_eq "alsa_output.stub-sink0" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N1 stub-validation: set-default 99 leaves Audio/Sink"
assert_eq "alsa_input.stub-source0" "$(wpctl_stub_configured "1000" "Audio/Source")" "N1 stub-validation: set-default 99 leaves Audio/Source"
n1_rc=0
XDG_RUNTIME_DIR="$CROS_RUNTIME_DIR_BASE/1000" wpctl set-default 98 2> /dev/null || n1_rc=$?
if [ "$n1_rc" -ne 0 ]; then ok; else fail "N1 stub-validation: set-default 98 (video sink, no Settings index) must be rejected"; fi
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "N1 stub-validation: rejected video-sink set-default leaves Video/Source untouched"

# ---------------------------------------------------------------------------
# Scenario N2: unset restore, current configured node absent from
# live sinks (core R3-1 regression): the stale configured entry
# still clears via index 0, in the sidecar owner's session.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.gone-current" "alsa_input.test-mic" "v4l2_input.test-cam"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/n2-unset-absent.out" 2>&1
n2_rc=$?
assert_eq "0" "$n2_rc" "N2 unset-absent-node: restore succeeds with no live sink for the configured entry"
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "N2 unset-absent-node: clears by Settings index 0"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000 clear-default 0" "N2 unset-absent-node: clear ran in alice's runtime session (1000)"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "N2 unset-absent-node: never passes a live node id"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "N2 unset-absent-node: NEVER the bare clear-default form"
assert_no_call "set-default" "N2 unset-absent-node: no set-default for an unset policy"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N2 unset-absent-node: stub Audio/Sink is now unset"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "N2 unset-absent-node: stub Audio/Source unchanged"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "N2 unset-absent-node: stub Video/Source unchanged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "N2 unset-absent-node: sidecar removed"; fi

# ---------------------------------------------------------------------------
# Scenario N3: unset restore with duplicate live sink names: the
# old unique-resolution refused ambiguously; clearing by index
# does not consult live names at all and succeeds.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.dup" "alsa_input.test-mic" "v4l2_input.test-cam"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      51. alsa_output.dup [vol: 0.40]' \
    ' │  *   63. alsa_output.dup [vol: 0.40]' \
    ' │      77. alsa_output.other-sink [vol: 0.70]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/n3-unset-dup.out" 2>&1
n3_rc=$?
assert_eq "0" "$n3_rc" "N3 unset-duplicate-names: restore succeeds despite duplicate live sink names"
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "N3 unset-duplicate-names: clears by Settings index 0"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "N3 unset-duplicate-names: never passes a live node id"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "N3 unset-duplicate-names: NEVER the bare clear-default form"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N3 unset-duplicate-names: stub Audio/Sink is now unset"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "N3 unset-duplicate-names: stub Audio/Source unchanged"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "N3 unset-duplicate-names: stub Video/Source unchanged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "N3 unset-duplicate-names: sidecar removed"; fi

# ---------------------------------------------------------------------------
# Scenario N4: unset restore, session unavailable: fail closed
# (sidecar kept, no clear attempted, stub state untouched). Leg 1
# is an empty/unparseable status; leg 2 is the owner's runtime
# dir missing entirely.
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "alsa_input.test-mic" "v4l2_input.test-cam"
export WPCTL_STATUS_EMPTY=1
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/n4-empty.out" 2>&1
n4_rc=$?
unset WPCTL_STATUS_EMPTY
if [ "$n4_rc" -ne 0 ]; then ok; else fail "N4 session-missing (empty status): restore must fail closed"; fi
assert_no_call "clear-default" "N4 session-missing (empty status): no clear-default attempted"
assert_eq "alsa_output.test-ssm4567" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N4 session-missing (empty status): stub Audio/Sink untouched"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "N4 session-missing (empty status): stub Audio/Source untouched"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "N4 session-missing (empty status): stub Video/Source untouched"
if [ -f "$SIDECAR" ]; then ok; else fail "N4 session-missing (empty status): sidecar KEPT for retry"; fi

reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "alsa_input.test-mic" "v4l2_input.test-cam"
rm -rf "$CROS_RUNTIME_DIR_BASE/1000"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/n4-noruntime.out" 2>&1
n4_rc=$?
if [ "$n4_rc" -ne 0 ]; then ok; else fail "N4 session-missing (no runtime dir): restore must fail closed"; fi
assert_no_call "clear-default" "N4 session-missing (no runtime dir): no clear-default attempted"
assert_eq "alsa_output.test-ssm4567" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N4 session-missing (no runtime dir): stub Audio/Sink untouched"
if [ -f "$SIDECAR" ]; then ok; else fail "N4 session-missing (no runtime dir): sidecar KEPT for retry"; fi

# ---------------------------------------------------------------------------
# Scenario N5: other-owner unset restore: bob's entry clears in
# bob's session (runtime 1001); alice's stub state is fully
# untouched (per-owner state keying).
# ---------------------------------------------------------------------------
reset_sandbox
printf '%s\n' "unset" "" > "$SIDECAR_BOB"
seed_wpctl_configured_state "1000" "alsa_output.alice-sink" "alsa_input.alice-mic" "v4l2_input.alice-cam"
seed_wpctl_configured_state "1001" "alsa_output.bob-current" "alsa_input.bob-mic" "v4l2_input.bob-cam"
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/n5-other-owner.out" 2>&1
n5_rc=$?
assert_eq "0" "$n5_rc" "N5 other-owner unset: restore succeeds for bob"
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "N5 other-owner unset: clears by Settings index 0"
assert_call_present "wpctl XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001 clear-default 0" "N5 other-owner unset: clear ran in bob's runtime session (1001)"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "N5 other-owner unset: never passes a live node id"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "N5 other-owner unset: NEVER the bare clear-default form"
assert_no_call "set-default" "N5 other-owner unset: no set-default for an unset policy"
assert_eq "" "$(wpctl_stub_configured "1001" "Audio/Sink")" "N5 other-owner unset: bob stub Audio/Sink is now unset"
assert_eq "alsa_input.bob-mic" "$(wpctl_stub_configured "1001" "Audio/Source")" "N5 other-owner unset: bob stub Audio/Source unchanged"
assert_eq "v4l2_input.bob-cam" "$(wpctl_stub_configured "1001" "Video/Source")" "N5 other-owner unset: bob stub Video/Source unchanged"
assert_eq "alsa_output.alice-sink" "$(wpctl_stub_configured "1000" "Audio/Sink")" "N5 other-owner unset: alice stub Audio/Sink untouched"
assert_eq "alsa_input.alice-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "N5 other-owner unset: alice stub Audio/Source untouched"
assert_eq "v4l2_input.alice-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "N5 other-owner unset: alice stub Video/Source untouched"
if [ ! -e "$SIDECAR_BOB" ]; then ok; else fail "N5 other-owner unset: bob sidecar removed"; fi
if [ ! -e "$SIDECAR" ]; then ok; else fail "N5 other-owner unset: alice has no sidecar to remove"; fi

# ---------------------------------------------------------------------------
# Scenario T8: dry-run deploy/snapshot variants create nothing.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-RULES\n' > "$LEGACY_RULES"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
DRY_RUN=1 deploy_wireplumber > "$SANDBOX/t8-deploy.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry deploy succeeds as a preview"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T8: dry deploy leaves the legacy chell file in place"
if [ -f "$LEGACY_RULES" ]; then ok; else fail "T8: dry deploy leaves the legacy rules file in place"; fi
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T8: dry deploy creates no backup entries"
if [ ! -e "$SANDBOX/manifest/install-manifest.json" ]; then ok; else fail "T8: dry deploy creates no manifest"; fi
if [ ! -e "$WP_DST/50-avs-chell.conf" ]; then ok; else fail "T8: dry deploy installs no system WP config"; fi

reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'S0\n' > "$SANDBOX/expected-s0"
DRY_RUN=1 snapshot_asound_state > "$SANDBOX/t8-snap-asound.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry asound snapshot succeeds as a preview"
assert_file_cmp "$SANDBOX/expected-s0" "$ASOUND_STATE" "T8: dry asound snapshot leaves the state file untouched"
DRY_RUN=1 snapshot_wpctl_default "configured" "alsa_output.old-analog-stereo" "alice" > "$SANDBOX/t8-snap-wpctl.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry wpctl snapshot succeeds as a preview"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T8: dry wpctl snapshot creates no sidecar"; fi
assert_contains "Would snapshot wpctl configured default sink 'alsa_output.old-analog-stereo'" "$DRYRUN_LOG" "T8: dry configured snapshot preview wording"
DRY_RUN=1 snapshot_wpctl_default "unset" "" "alice" > "$SANDBOX/t8-snap-wpctl-unset.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8: dry unset wpctl snapshot succeeds as a preview"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T8: dry unset wpctl snapshot creates no sidecar"; fi
assert_contains "Would snapshot wpctl configured default for alice as unset" "$DRYRUN_LOG" "T8: dry unset snapshot preview wording"
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T8: dry snapshots create no backup entries"
assert_no_call "alsactl" "T8: dry asound snapshot makes no alsactl call (live capture previewed only)"
assert_contains "Would capture live ALSA mixer state with sudo alsactl -f $ALSA_LIVE store" "$DRYRUN_LOG" "T8: dry live-capture preview wording names the -f store"
if [ ! -e "$SANDBOX/manifest/install-manifest.json" ]; then ok; else fail "T8: dry snapshots create no manifest"; fi

# Dry snapshot with a corrupt manifest: preview warns "would abort"
# and continues rc=0; the real run still aborts rc!=0 unchanged.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/expected-garbage"
DRY_RUN=1 snapshot_asound_state > "$SANDBOX/t8-snap-corrupt.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8 dry corrupt snapshot: preview continues rc=0 despite the corrupt manifest"
assert_contains "would abort" "$WARN_LOG" "T8 dry corrupt snapshot: warns a real install would abort here"
DRY_RUN=0 snapshot_asound_state > "$SANDBOX/t8-snap-corrupt-real.out" 2>&1
t8_rc=$?
if [ "$t8_rc" -ne 0 ]; then ok; else fail "T8 dry corrupt snapshot: real run still aborts rc!=0 on the corrupt manifest"; fi
assert_file_cmp "$SANDBOX/expected-garbage" "$SANDBOX/manifest/install-manifest.json" "T8 dry corrupt snapshot: corrupt manifest left byte-identical by both runs"

# Dry snapshot with a recorded-but-missing backup (B3): a valid
# was_existing=true record whose backup_path no longer exists —
# preview warns "would abort" and continues rc=0; the real run
# aborts rc!=0.
# B2 (recorded_rc=2) is statically unreachable by construction: a "true" pre-read already proved this manifest parses cleanly.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'S0\n' > "$SANDBOX/expected-s0"
missing_asound_backup="$SANDBOX/backups/missing-asound-backup"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$missing_asound_backup"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=1 snapshot_asound_state > "$SANDBOX/t8-snap-missing.out" 2>&1
t8_rc=$?
assert_eq "0" "$t8_rc" "T8 dry missing-backup snapshot: preview continues rc=0 despite the missing recorded backup"
assert_contains "would abort" "$WARN_LOG" "T8 dry missing-backup snapshot: warns a real install would abort here"
assert_file_cmp "$SANDBOX/expected-s0" "$ASOUND_STATE" "T8 dry missing-backup snapshot: dry run leaves the state file untouched"
DRY_RUN=0 snapshot_asound_state > "$SANDBOX/t8-snap-missing-real.out" 2>&1
t8_rc=$?
if [ "$t8_rc" -ne 0 ]; then ok; else fail "T8 dry missing-backup snapshot: real run still aborts rc!=0 when the recorded backup is missing"; fi

# ---------------------------------------------------------------------------
# Scenario T9: failure switches.
# ---------------------------------------------------------------------------
# (i) MANIFEST_PY_FAIL during legacy deploy: legacy left, orphan
# backup cleaned (no new backup-base entries), warned.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
export MANIFEST_PY_FAIL=1 MANIFEST_PY_FAIL_TARGET="$LEGACY_CHELL"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-manifestpy.out" 2>&1
t9_rc=$?
unset MANIFEST_PY_FAIL MANIFEST_PY_FAIL_TARGET
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9(i): deploy fails when the manifest writer fails"; fi
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T9(i): legacy file left in place"
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T9(i): orphaned backup cleaned (no new backup-base entries)"
assert_call_present "cp -a $LEGACY_CHELL" "T9(i): legacy cp happened before the manifest failure (orphan was created, not never-created)"
assert_call_present "rm -f -- $SANDBOX/backups/" "T9(i): orphaned regular-file timestamped backup under backups/ was rm -f cleaned after the manifest failure (non-dir deletion)"
assert_contains "Backup failed; leaving" "$WARN_LOG" "T9(i): legacy backup failure is warned about"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "T9(i): no record created on first install when the manifest writer fails"

# (i-symlink) MANIFEST_PY_FAIL with a dangling outside-pointing
# legacy symlink: cp -a preserves the link, so the orphan backup is
# a symlink whose strict realpath escapes the backup base. Deletion
# confinement is by the link's parent-resolved location, so the
# orphan link (and its timestamp tree) is unlinked with rm -f and
# removed, the outside target stays untouched, and the legacy link
# is left in place.
reset_sandbox
mkdir -p "$LEGACY_DIR"
outside_target="$SANDBOX/outside-target.conf"
ln -s "$outside_target" "$LEGACY_CHELL"
export MANIFEST_PY_FAIL=1 MANIFEST_PY_FAIL_TARGET="$LEGACY_CHELL"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-manifestpy-link.out" 2>&1
t9_link_rc=$?
unset MANIFEST_PY_FAIL MANIFEST_PY_FAIL_TARGET
if [ "$t9_link_rc" -ne 0 ]; then ok; else fail "T9(i-symlink): deploy fails when the manifest writer fails"; fi
if [ -L "$LEGACY_CHELL" ]; then ok; else fail "T9(i-symlink): legacy symlink left in place"; fi
assert_eq "$outside_target" "$(readlink "$LEGACY_CHELL")" "T9(i-symlink): legacy link target unchanged"
if [ ! -e "$outside_target" ] && [ ! -L "$outside_target" ]; then ok; else fail "T9(i-symlink): outside link target untouched (still absent)"; fi
backup_entries="$(find "$SANDBOX/backups" -mindepth 1 -print | wc -l | tr -d '[:space:]')"
assert_eq "0" "$backup_entries" "T9(i-symlink): orphan symlink backup and its timestamp tree removed from the backup base"
assert_call_present "cp -a $LEGACY_CHELL" "T9(i-symlink): legacy cp happened before the manifest failure (orphan link was created, not never-created)"
assert_call_present "rm -f -- $SANDBOX/backups/" "T9(i-symlink): orphaned symlink backup under backups/ was rm -f unlinked after the manifest failure"
if grep -qF "Refusing to remove orphaned backup" "$WARN_LOG"; then fail "T9(i-symlink): no outside-base refusal warning for an in-base symlink orphan"; else ok; fi
assert_contains "Backup failed; leaving" "$WARN_LOG" "T9(i-symlink): legacy backup failure is warned about"

# (ii) Corrupt manifest legacy deploy: left in place, rc!=0, and the
# strengthened manifest helpers report CORRUPT rather than 0/NORECORD.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/expected-garbage"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-corrupt.out" 2>&1
t9_rc=$?
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9(ii): deploy fails on a corrupt manifest"; fi
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T9(ii): legacy file left in place"
assert_eq "CORRUPT" "$(manifest_count)" "T9(ii)/T12: manifest_count reports CORRUPT"
assert_eq "CORRUPT" "$(manifest_field "$LEGACY_CHELL" user)" "T9(ii)/T12: manifest_field reports CORRUPT"
assert_file_cmp "$SANDBOX/expected-garbage" "$SANDBOX/manifest/install-manifest.json" "T9(ii): corrupt manifest left byte-identical"
assert_contains "Failed to back up" "$SANDBOX/t9-corrupt.out" "T9(ii): corrupt manifest aborts system deployment before legacy cleanup"
assert_no_call "cp -a $LEGACY_CHELL" "T9(ii): corrupt manifest prevents legacy backup"

# (iii) SUDO_RM_FAIL on legacy remove: warn, file left, record exists.
# Folded into this same deploy (T10 dir): a directory at the rules
# legacy path is skipped rc!=0 in the same pass, intact, no record.
reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_RULES"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
export SUDO_RM_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t9-rm.out" 2>&1
t9_rc=$?
unset SUDO_RM_FAIL
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9(iii): deploy fails when the legacy rm fails"; fi
assert_contains "could not remove" "$WARN_LOG" "T9(iii): rm failure is warned about"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T9(iii): legacy file left in place"
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "T9(iii): manifest record exists despite the rm failure"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "T9(iii): removed flag stays false when the legacy rm fails"
if [ -d "$LEGACY_RULES" ] && [ ! -L "$LEGACY_RULES" ]; then ok; else fail "T10 dir: directory left intact"; fi
assert_contains "is a directory" "$WARN_LOG" "T10 dir: directory skip is warned about"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_RULES" user)" "T10 dir: no manifest record for the directory path"

# (iv) SUDO_TEE_FAIL via the REAL install_audio step-4 guard: the
# sidecar tee fails, so the production guard skips the pin (no
# hand-replicated pin logic here), install still completes rc=0,
# and no sidecar is left behind.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export SUDO_TEE_FAIL=1
DRY_RUN=0 install_audio > "$SANDBOX/t9-tee-install.out" 2>&1
t9_rc=$?
unset SUDO_TEE_FAIL
assert_eq "0" "$t9_rc" "T9(iv): install completes rc=0 when the sidecar tee fails (pin skipped, install continues)"
assert_no_call "set-default" "T9(iv): real install_audio skips the pin after snapshot tee failure"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9(iv): no sidecar left by the failed snapshot in real install"; fi
assert_contains "will NOT be pinned" "$WARN_LOG" "T9(iv): snapshot failure warns the pin is skipped"

# (v) WPCTL_STATUS_EMPTY (and the FAIL variant) via the REAL
# install_audio: an empty/failing status capture yields no Sinks
# section and no SSM sink, so step 4 skips the pin, install still
# completes rc=0, and the pin-skip warning fires in WARN_LOG.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export WPCTL_STATUS_EMPTY=1
DRY_RUN=0 install_audio > "$SANDBOX/t9-empty-install.out" 2>&1
t9_rc=$?
unset WPCTL_STATUS_EMPTY
assert_eq "0" "$t9_rc" "T9(v): install completes rc=0 when wpctl status is empty (pin skipped)"
assert_no_call "set-default" "T9(v): real install_audio does not pin after an empty status capture"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9(v): no sidecar from an empty capture in real install"; fi
assert_contains "will NOT be pinned" "$WARN_LOG" "T9(v): unavailable configured capture warns the pin is skipped"

reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export WPCTL_STATUS_FAIL=1
DRY_RUN=0 install_audio > "$SANDBOX/t9-statusfail-install.out" 2>&1
t9_rc=$?
unset WPCTL_STATUS_FAIL
assert_eq "0" "$t9_rc" "T9(v): install completes rc=0 when wpctl status fails (pin skipped)"
assert_no_call "set-default" "T9(v): real install_audio does not pin after a failing status capture"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9(v): no sidecar from a failing capture in real install"; fi
assert_contains "will NOT be pinned" "$WARN_LOG" "T9(v): failing capture warns the pin is skipped"

# ALSACTL_FAIL is exercised folded into T11 cycle 1's uninstall
# (honest rc=1 + marker kept, S0/wpctl restores still succeed).

# SYSTEMCTL_FAIL on uninstall: restart warned about, wpctl restore
# still runs and succeeds.
reset_sandbox
printf '%s\n' "configured" "alsa_output.test-analog-stereo" > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
export SYSTEMCTL_FAIL=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/t9-systemctl.out" 2>&1
t9_rc=$?
unset SYSTEMCTL_FAIL
assert_eq "0" "$t9_rc" "T9 systemctl-fail: uninstall still completes the wpctl restore"
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T9 systemctl-fail: default restored despite restart failure"
assert_contains "Could not restart PipeWire" "$WARN_LOG" "T9 systemctl-fail: restart failure is warned about"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T9 systemctl-fail: sidecar removed after successful restore"; fi

# WPCTL_FAIL_SET_DEFAULT on restore: rc!=0, sidecar kept for retry.
reset_sandbox
printf '%s\n' "configured" "alsa_output.test-analog-stereo" > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
export WPCTL_FAIL_SET_DEFAULT=1
DRY_RUN=0 restore_wpctl_default > "$SANDBOX/t9-setdefault.out" 2>&1
t9_rc=$?
unset WPCTL_FAIL_SET_DEFAULT
if [ "$t9_rc" -ne 0 ]; then ok; else fail "T9 set-default-fail: restore must fail when wpctl set-default fails"; fi
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "T9 set-default-fail: pin was attempted at the resolved id"
if [ -f "$SIDECAR" ]; then ok; else fail "T9 set-default-fail: sidecar KEPT for retry"; fi
assert_contains "sidecar kept" "$WARN_LOG" "T9 set-default-fail: deferral is warned about"

# ---------------------------------------------------------------------------
# Scenario T10: recreate+ (backup deleted, mode change, symlinks,
# directory at the legacy path).
# ---------------------------------------------------------------------------
# D4 (backup deleted, chell) + mode-only recreate (rules, chmod 600)
# share one reinstall cycle: the legacy loop handles each file's
# refresh reason independently in a single deploy pass. The recorded
# first-install state is seeded directly (manifest + backup files in
# writer format; the setup deploy itself is covered by D1/D2/D3), and
# the single real deploy under test is the reinstall.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
printf 'MODE-V1\n' > "$LEGACY_RULES"
chmod 600 "$LEGACY_RULES"
printf 'V2-RECREATED\n' > "$SANDBOX/expected-v2"
printf 'MODE-V1\n' > "$SANDBOX/expected-mode"
d4_first_backup="$SANDBOX/backups/seed$LEGACY_CHELL"
mode_first_backup="$SANDBOX/backups/seed$LEGACY_RULES"
mkdir -p "$(dirname "$d4_first_backup")" "$(dirname "$mode_first_backup")"
printf 'V1\n' > "$d4_first_backup"
printf 'MODE-V1\n' > "$mode_first_backup"
chmod 644 "$mode_first_backup"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$LEGACY_CHELL",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$d4_first_backup",
      "user": "alice"
    },
    {
      "target": "$LEGACY_RULES",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$mode_first_backup",
      "user": "alice"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
rm -f "$d4_first_backup"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ] && [ ! -e "$LEGACY_RULES" ]; then ok; else fail "T10 D4/mode: recreated files removed after refresh"; fi
d4_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_file_cmp "$SANDBOX/expected-v2" "$d4_backup" "T10 D4: refreshed backup holds V2 (first backup was deleted)"
mode_backup="$(manifest_field "$LEGACY_RULES" backup_path)"
if [ "$mode_backup" != "$mode_first_backup" ]; then ok; else fail "T10 mode: mode-only recreate records a fresh backup_path"; fi
assert_eq "600" "$(stat -c %a "$mode_backup")" "T10 mode: mode-only recreate force-refreshes to a mode-600 backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t10-d4-mode.out" 2>&1
t10_rc=$?
assert_eq "0" "$t10_rc" "T10 D4/mode: uninstall succeeds"
assert_file_cmp "$SANDBOX/expected-v2" "$LEGACY_CHELL" "T10 D4: uninstall restores V2"
assert_file_cmp "$SANDBOX/expected-mode" "$LEGACY_RULES" "T10 mode: uninstall restores the content"
assert_eq "600" "$(stat -c %a "$LEGACY_RULES")" "T10 mode: uninstall restores mode 600"

# Symlink legacies share one cycle (rules = valid in-home link,
# chell = dangling relative link): both recorded as links, removed
# as links (target never touched), restored as links.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LINK-TARGET\n' > "$FAKE_HOME/real-target.conf"
printf 'LINK-TARGET\n' > "$SANDBOX/expected-target"
ln -s "$FAKE_HOME/real-target.conf" "$LEGACY_RULES"
ln -s "nonexistent-relative.conf" "$LEGACY_CHELL"
assert_success deploy_wireplumber
if [ ! -L "$LEGACY_RULES" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "T10 symlink/dangling: legacy links removed at install"; fi
assert_file_cmp "$SANDBOX/expected-target" "$FAKE_HOME/real-target.conf" "T10 symlink: link target untouched by install"
link_backup="$(manifest_field "$LEGACY_RULES" backup_path)"
if [ -L "$link_backup" ]; then ok; else fail "T10 symlink: recorded backup preserves the symlink"; fi
dangling_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
if [ -L "$dangling_backup" ]; then ok; else fail "T10 dangling: recorded backup preserves the dangling link"; fi
DRY_RUN=0 uninstall_audio > "$SANDBOX/t10-symlinks.out" 2>&1
t10_rc=$?
assert_eq "0" "$t10_rc" "T10 symlink/dangling: uninstall succeeds"
if [ -L "$LEGACY_RULES" ]; then ok; else fail "T10 symlink: restored as a symlink"; fi
assert_eq "$FAKE_HOME/real-target.conf" "$(readlink "$LEGACY_RULES")" "T10 symlink: restored link points at the in-home target"
if [ -L "$LEGACY_CHELL" ] && [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "T10 dangling: restored as a dangling link"; fi
assert_eq "nonexistent-relative.conf" "$(readlink "$LEGACY_CHELL")" "T10 dangling: restored link target unchanged"
assert_file_cmp "$SANDBOX/expected-target" "$FAKE_HOME/real-target.conf" "T10 symlink: link target untouched by uninstall"

# (The directory-at-legacy-path case is folded into T9(iii) above.)

# ---------------------------------------------------------------------------
# Scenario T11: second install->uninstall cycle. Cycle 1 restores
# S0/default-A; cycle 2 (asound since changed to S1, default-B
# fixtures) snapshots the new baselines and restores S1/B.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'S0\n' > "$SANDBOX/expected-s0"
write_wpctl_default_fixtures "41" "alsa_output.a-analog-stereo" "ASink"
(
    set -e
    DRY_RUN=0 install_audio
) > "$SANDBOX/t11-install1.out" 2>&1
t11_rc=$?
assert_eq "0" "$t11_rc" "T11 cycle1/L9: install succeeds under a set -e subshell"
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "T11 cycle1: sidecar captures configured state for default A"
printf 'MUT1\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "71" "alsa_output.a-analog-stereo" "ASink"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
: > "$SANDBOX/wpctl.log"
# Cycle-1 uninstall folds in ALSACTL_FAIL: the reapply failure is
# now HONEST (rc=1, pending marker kept for retry) but must not
# block the S0/wpctl restores in the same run.
export ALSACTL_FAIL=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/t11-uninstall1.out" 2>&1
t11_rc=$?
unset ALSACTL_FAIL
assert_eq "1" "$t11_rc" "T11 cycle1: uninstall fails rc=1 when alsactl restore fails (honest failure, no longer best-effort rc=0)"
assert_file_cmp "$SANDBOX/expected-s0" "$ASOUND_STATE" "T11 cycle1: S0 restored"
assert_exact_line "set-default 71" "$SANDBOX/wpctl.log" "T11 cycle1: default A restored at its renumbered id"
assert_contains "restore failed" "$WARN_LOG" "T11 cycle1/T9: alsactl failure warned about"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "T11 cycle1/T9: alsactl -I -f <live> restore was attempted"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "T11 cycle1: pending marker KEPT after alsactl failure for retry"; fi

assert_success uninstall_audio
# Cycle 2 without a full sandbox reset: the manifest is empty and the
# sidecar gone after cycle 1, exactly like a real second run. Only
# the logs/fixtures are reset between cycles.
: > "$SANDBOX/wpctl.log"
: > "$SANDBOX/alsactl.log"
: > "$SANDBOX/amixer.log"
: > "$CALL_LOG"
printf 'S1\n' > "$ASOUND_STATE"
printf 'S1\n' > "$SANDBOX/expected-s1"
write_wpctl_default_fixtures "52" "alsa_output.b-analog-stereo" "BSink"
DRY_RUN=0 install_audio > "$SANDBOX/t11-install2.out" 2>&1
t11_rc=$?
assert_eq "0" "$t11_rc" "T11 cycle2: second install succeeds"
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "T11 cycle2: sidecar recaptures the configured state for default B"
assert_eq "alsa_output.b-analog-stereo" "$(sed -n '2p' "$SIDECAR")" "T11 cycle2: sidecar captures B's node name (stale A not kept)"
printf 'MUT2\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "72" "alsa_output.b-analog-stereo" "BSink"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
: > "$SANDBOX/wpctl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t11-uninstall2.out" 2>&1
t11_rc=$?
assert_eq "0" "$t11_rc" "T11 cycle2: second uninstall succeeds"
assert_file_cmp "$SANDBOX/expected-s1" "$ASOUND_STATE" "T11 cycle2: S1 (not S0) restored"
assert_exact_line "set-default 72" "$SANDBOX/wpctl.log" "T11 cycle2: default B restored at its renumbered id"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T11 cycle2: sidecar removed"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "T11 cycle2: no marker after second cycle"; fi

# ---------------------------------------------------------------------------
# Scenario T14a: automatic priority selection (NO configured sink
# before install). Install still pins SSM4567 (that is its purpose),
# and uninstall must CLEAR that pin by Settings index 0 instead of
# acquiring/keeping an explicit permanent default. The stub model
# gives state continuity: the install pin itself records the
# configured sink, and the uninstall clears that same entry.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
seed_wpctl_configured_state "1000" "" "alsa_input.test-mic" "v4l2_input.test-cam"
DRY_RUN=0 install_audio > "$SANDBOX/t14a-install.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14a: install succeeds under automatic policy"
assert_eq "unset" "$(sed -n '1p' "$SIDECAR")" "T14a: sidecar captures the observed UNSET configured policy"
assert_eq "" "$(sed -n '2p' "$SIDECAR")" "T14a: unset sidecar has no node name"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "T14a: install pins SSM4567 even when previously unset"
assert_eq "SSM4567 HiFi" "$(wpctl_stub_configured "1000" "Audio/Sink")" "T14a: stub modeled install pin records SSM4567 as the configured sink"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "T14a: stub Audio/Source preserved across the install pin"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "T14a: stub Video/Source preserved across the install pin"
# State continuity replaces the old manual uninstall fixture
# rewrite: the session the uninstall sees IS the pinned state.
: > "$SANDBOX/wpctl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14a-uninstall.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14a: uninstall succeeds restoring automatic policy"
assert_exact_line "clear-default 0" "$SANDBOX/wpctl.log" "T14a: uninstall clears the install pin by Settings index 0"
assert_no_exact_line "clear-default 45" "$SANDBOX/wpctl.log" "T14a: never passes the pin's live node id to clear-default"
assert_no_exact_line "clear-default" "$SANDBOX/wpctl.log" "T14a: NEVER a bare clear-default (sources/video untouched)"
assert_no_call "set-default" "T14a: uninstall does not pin anything for an unset policy"
assert_eq "" "$(wpctl_stub_configured "1000" "Audio/Sink")" "T14a: stub Audio/Sink is now unset after uninstall"
assert_eq "alsa_input.test-mic" "$(wpctl_stub_configured "1000" "Audio/Source")" "T14a: stub Audio/Source unchanged by uninstall"
assert_eq "v4l2_input.test-cam" "$(wpctl_stub_configured "1000" "Video/Source")" "T14a: stub Video/Source unchanged by uninstall"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T14a: sidecar removed after the clear"; fi
assert_eq "0" "$(manifest_count)" "T14a: manifest drained after uninstall"

# ---------------------------------------------------------------------------
# Scenario T14b: the configured default CHANGES during the install
# restart (capture-time X, current configured Y at uninstall).
# Restore must reinstate the CAPTURED X, not the current Y.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.x-node" "XSink"
DRY_RUN=0 install_audio > "$SANDBOX/t14b-install.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14b: install succeeds"
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "T14b: sidecar captures X as configured"
assert_eq "alsa_output.x-node" "$(sed -n '2p' "$SIDECAR")" "T14b: sidecar captures X (capture-time policy)"
# New session fixtures: drop stub state the install pin created.
clear_wpctl_stub_state
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │      81. alsa_output.x-node [vol: 0.40]' \
    ' │  *   82. alsa_output.y-node [vol: 0.40]' \
    ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' ├─ Sources:' \
    'Settings' ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.y-node' > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   82. YSink [vol: 0.40]' \
    ' ├─ Sources:' \
    'Settings' ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.y-node' > "$SANDBOX/wpctl-status.txt"
: > "$SANDBOX/wpctl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14b-uninstall.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14b: uninstall succeeds"
assert_exact_line "set-default 81" "$SANDBOX/wpctl.log" "T14b: restore reinstates captured X at its new id, not current Y"
assert_no_exact_line "set-default 82" "$SANDBOX/wpctl.log" "T14b: current configured Y is not re-pinned"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T14b: sidecar removed"; fi

# ---------------------------------------------------------------------------
# Scenario T14c: restart gating. A manifest holding ONLY another
# component's record, with no wpctl sidecar, must NOT restart the
# caller's PipeWire session; a pending sidecar DOES restart it (and
# still restores), while the other component's record stays put.
# ---------------------------------------------------------------------------
seed_power_manifest() {
    printf 'POWER-CONF\n' > "$SANDBOX/etc/power.conf"
    printf 'POWER-CONF\n' > "$SANDBOX/backups/power-backup.conf"
    cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$SANDBOX/etc/power.conf",
      "component": "power",
      "components": ["power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/power-backup.conf"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
}
reset_sandbox
seed_power_manifest
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14c-norestart.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14c no-sidecar: audio uninstall on a power-only manifest succeeds as a no-op"
if grep -qx -- "--user restart pipewire wireplumber" "$SANDBOX/systemctl.log"; then
    fail "T14c no-sidecar: unrelated-component manifest must NOT restart the audio session"
else
    ok
fi
assert_eq "POWER-CONF" "$(cat "$SANDBOX/etc/power.conf")" "T14c no-sidecar: power-owned file untouched"
assert_eq "1" "$(manifest_count)" "T14c no-sidecar: power record kept"

reset_sandbox
seed_power_manifest
printf '%s\n' "configured" "alsa_output.node-a" > "$SIDECAR"
printf '%s\n' \
    'Audio' ' ├─ Sinks:' \
    ' │  *   61. alsa_output.node-a [vol: 0.40]' \
    ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14c-restart.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14c sidecar: uninstall with a pending sidecar succeeds on a power-only manifest"
assert_exact_line "--user restart pipewire wireplumber" "$SANDBOX/systemctl.log" "T14c sidecar: a pending wpctl sidecar DOES restart the session"
assert_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T14c sidecar: configured default restored after the restart"
assert_eq "POWER-CONF" "$(cat "$SANDBOX/etc/power.conf")" "T14c sidecar: power-owned file still untouched"
assert_eq "1" "$(manifest_count)" "T14c sidecar: power record still kept"

# ---------------------------------------------------------------------------
# Scenario T14d: restart-owner gating. Each valid wpctl sidecar
# owner's session is restarted in THEIR OWN runtime dir; the
# invoking user joins only when audio records also roll back.
# Restart identity is read from CALL_LOG's trailing
# XDG_RUNTIME_DIR= (added by the systemctl stub) so direct and
# sudo-routed restarts are both attributable. Invoker is alice
# (1000) throughout unless stated.
# ---------------------------------------------------------------------------
seed_two_sink_fixture() {
    printf '%s\n' \
        'Audio' ' ├─ Sinks:' \
        ' │  *   61. alsa_output.node-a [vol: 0.40]' \
        ' │      62. alsa_output.node-b [vol: 0.40]' \
        ' ├─ Sources:' > "$SANDBOX/wpctl-status-n.txt"
}
restart_count() {
    # $1=runtime dir suffix (1000/1001); prints restart call count
    grep -cF -- "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/$1" "$CALL_LOG" || true
}

# (1) Manifest path, power-only manifest (no audio trigger):
# alice+bob sidecars both restart their own sessions; an
# invalid-owner sidecar is skipped+warned (and removed by the
# restore), restarting nobody extra.
reset_sandbox
seed_power_manifest
seed_two_sink_fixture
printf '%s\n' "configured" "alsa_output.node-a" > "$SIDECAR"
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
printf '%s\n' "configured" "alsa_output.node-a" > "$SANDBOX/backups/wpctl-default-9bad.txt"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14d1.out" 2>&1
t14_rc=$?
assert_eq "1" "$t14_rc" "T14d1 multi-owner: invalid owner requires recovery"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000" "T14d1: alice session restarted (runtime 1000)"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001" "T14d1: bob session restarted (runtime 1001)"
assert_eq "1" "$(restart_count 1000)" "T14d1: alice restarted exactly once"
assert_eq "1" "$(restart_count 1001)" "T14d1: bob restarted exactly once"
assert_contains "invalid wpctl sidecar owner '9bad'" "$WARN_LOG" "T14d1: invalid-owner sidecar skipped with a warning"
assert_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T14d1: alice default restored"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T14d1: bob default restored"
if [ -e "$SANDBOX/backups/wpctl-default-9bad.txt" ]; then ok; else fail "T14d1: invalid-owner sidecar retained by the restore"; fi
assert_eq "1" "$(manifest_count)" "T14d1: power record still kept"

# (2) Sidecar-only-bob while invoking alice (no audio records):
# bob restarted, alice NOT (core regression: the invoker's session
# must never be bounced on another owner's behalf).
reset_sandbox
seed_power_manifest
seed_two_sink_fixture
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14d2.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14d2 bob-only: uninstall succeeds"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001" "T14d2: bob session restarted (runtime 1001)"
assert_no_call "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000" "T14d2: invoker alice session NOT restarted for bob's sidecar"
assert_eq "0" "$(restart_count 1000)" "T14d2: alice restart count is zero"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T14d2: bob default restored after his restart"

# (3) Bob-only sidecar PLUS audio records (asound snapshot):
# the audio trigger unions the invoker in — both restart.
reset_sandbox
seed_two_sink_fixture
printf 'S0\n' > "$ASOUND_STATE"
assert_success snapshot_asound_state
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14d3.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14d3 bob+audio-records: uninstall succeeds"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001" "T14d3: bob session restarted (sidecar owner)"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000" "T14d3: invoker alice also restarted (audio-records trigger)"
assert_eq "1" "$(restart_count 1000)" "T14d3: alice restarted exactly once"
assert_eq "1" "$(restart_count 1001)" "T14d3: bob restarted exactly once"

# (4) Audio records but NO sidecars: invoker only (pre-existing
# affected-session behavior preserved).
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
assert_success snapshot_asound_state
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14d4.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14d4 audio-records-only: uninstall succeeds"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000" "T14d4: invoker alice restarted (audio-records trigger)"
assert_eq "0" "$(restart_count 1001)" "T14d4: no other session restarted"

# (5) No-manifest path, alice+bob sidecars: owners collected and
# restarted before the restore, exactly as on the manifest path.
reset_sandbox
seed_two_sink_fixture
printf '%s\n' "configured" "alsa_output.node-a" > "$SIDECAR"
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t14d5.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14d5 no-manifest multi-owner: uninstall succeeds"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000" "T14d5: alice session restarted (runtime 1000)"
assert_call_present "systemctl --user restart pipewire wireplumber XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1001" "T14d5: bob session restarted (runtime 1001)"
assert_eq "1" "$(restart_count 1000)" "T14d5: alice restarted exactly once"
assert_eq "1" "$(restart_count 1001)" "T14d5: bob restarted exactly once"
assert_exact_line "set-default 61" "$SANDBOX/wpctl.log" "T14d5: alice default restored"
assert_exact_line "set-default 62" "$SANDBOX/wpctl.log" "T14d5: bob default restored"

# (6) Dry-run preview (manifest path, power-only): one preview line
# per affected owner, invalid owner still warned, nothing called,
# no sidecar removed.
reset_sandbox
seed_power_manifest
seed_two_sink_fixture
printf '%s\n' "configured" "alsa_output.node-a" > "$SIDECAR"
printf '%s\n' "configured" "alsa_output.node-b" > "$SIDECAR_BOB"
printf '%s\n' "configured" "alsa_output.node-a" > "$SANDBOX/backups/wpctl-default-9bad.txt"
DRY_RUN=1 uninstall_audio > "$SANDBOX/t14d6.out" 2>&1
t14_rc=$?
assert_eq "0" "$t14_rc" "T14d6 dry multi-owner: preview succeeds"
assert_contains "Would restart PipeWire/WirePlumber for alice" "$DRYRUN_LOG" "T14d6: dry preview names alice's restart"
assert_contains "Would restart PipeWire/WirePlumber for bob" "$DRYRUN_LOG" "T14d6: dry preview names bob's restart"
assert_contains "invalid wpctl sidecar owner '9bad'" "$WARN_LOG" "T14d6: invalid owner warned in dry-run too"
assert_no_call "systemctl --user restart" "T14d6: dry-run calls no restart"
if [ -f "$SIDECAR" ] && [ -f "$SIDECAR_BOB" ] && [ -f "$SANDBOX/backups/wpctl-default-9bad.txt" ]; then ok; else fail "T14d6: dry-run keeps all sidecars"; fi

# ---------------------------------------------------------------------------
# Scenario T13: other-user / root / empty real-user legacy handling.
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_DIR_BOB"
printf 'ALICE-V\n' > "$LEGACY_CHELL"
printf 'ALICE-V\n' > "$SANDBOX/expected-alice"
printf 'BOB-V\n' > "$LEGACY_CHELL_BOB"
printf 'BOB-V\n' > "$SANDBOX/expected-bob"
export TEST_REAL_USER=bob
# Folded in (XDG /etc): an out-of-home XDG_CONFIG_HOME is rejected
# and neither user's default directory is changed.
export TEST_XDG_CONFIG_HOME=/etc
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t13-bob.out" 2>&1
t13_rc=$?
unset TEST_REAL_USER TEST_XDG_CONFIG_HOME
assert_eq "1" "$t13_rc" "T13 bob: out-of-home XDG reports partial failure"
assert_contains "Leaving per-user overrides untouched" "$WARN_LOG" "XDG /etc: out-of-home rejection is warned about (folded into T13 bob)"
assert_file_cmp "$SANDBOX/expected-bob" "$LEGACY_CHELL_BOB" "T13 bob: bob legacy untouched"
assert_file_cmp "$SANDBOX/expected-alice" "$LEGACY_CHELL" "T13 bob: alice legacy untouched"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL_BOB" user)" "T13 bob: no guessed record"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "T13 bob: no alice record created"
# One getent assert documenting the stub passwd format the deploy
# code parses (field 6 = home); bob/ghost variants added no coverage
# beyond this format contract.
assert_eq "alice:x:1000:1000::$FAKE_HOME:/bin/bash" "$(getent passwd alice)" "T13 getent: alice resolves to the sandbox alice home (stub passwd format)"

reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_DIR_BOB"
printf 'ALICE-V\n' > "$LEGACY_CHELL"
printf 'ALICE-V\n' > "$SANDBOX/expected-alice"
printf 'BOB-V\n' > "$LEGACY_CHELL_BOB"
printf 'BOB-V\n' > "$SANDBOX/expected-bob"
export TEST_REAL_USER=root
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t13-root.out" 2>&1
t13_rc=$?
unset TEST_REAL_USER
assert_eq "0" "$t13_rc" "T13 root: legacy cleanup skipped rc=0"
assert_contains "Skipping legacy per-user WirePlumber cleanup" "$WARN_LOG" "T13 root: skip is warned about"
assert_file_cmp "$SANDBOX/expected-alice" "$LEGACY_CHELL" "T13 root: alice legacy untouched"
assert_file_cmp "$SANDBOX/expected-bob" "$LEGACY_CHELL_BOB" "T13 root: bob legacy untouched"

reset_sandbox
mkdir -p "$LEGACY_DIR" "$LEGACY_DIR_BOB"
printf 'ALICE-V\n' > "$LEGACY_CHELL"
printf 'ALICE-V\n' > "$SANDBOX/expected-alice"
printf 'BOB-V\n' > "$LEGACY_CHELL_BOB"
printf 'BOB-V\n' > "$SANDBOX/expected-bob"
export TEST_REAL_USER=
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/t13-empty.out" 2>&1
t13_rc=$?
unset TEST_REAL_USER
assert_eq "0" "$t13_rc" "T13 empty: legacy cleanup skipped rc=0"
assert_contains "Skipping legacy per-user WirePlumber cleanup" "$WARN_LOG" "T13 empty: skip is warned about"
assert_file_cmp "$SANDBOX/expected-alice" "$LEGACY_CHELL" "T13 empty: alice legacy untouched"
assert_file_cmp "$SANDBOX/expected-bob" "$LEGACY_CHELL_BOB" "T13 empty: bob legacy untouched"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "T13 empty: no alice record created"

# ---------------------------------------------------------------------------
# Scenario XDG: a custom in-home XDG_CONFIG_HOME is migrated. (The
# out-of-home /etc rejection case is folded into T13 bob above.)
# ---------------------------------------------------------------------------
reset_sandbox
XDG_FAKE_HOME="$FAKE_HOME/xdg-config"
mkdir -p "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d" "$LEGACY_DIR"
printf 'XDG-V\n' > "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf"
printf 'XDG-V\n' > "$SANDBOX/expected-xdg"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
export DBUS_SESSION_BUS_ADDRESS=wrong-session
export TEST_XDG_CONFIG_HOME="$XDG_FAKE_HOME"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg.out" 2>&1
xdg_rc=$?
unset TEST_XDG_CONFIG_HOME
unset DBUS_SESSION_BUS_ADDRESS
assert_eq "0" "$xdg_rc" "XDG: deploy succeeds with an in-home XDG_CONFIG_HOME"
if [ -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG: systemctl --user show-environment stub path was queried (stub touched the marker file)"; fi
assert_call_present "systemctl --user show-environment" "XDG: show-environment queried through the sudo stub (CALL_LOG)"
if [ ! -e "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" ]; then ok; else fail "XDG: XDG legacy file migrated"; fi
assert_file_cmp "$SANDBOX/expected-config" "$LEGACY_CHELL" "XDG: ~/.config legacy file untouched"
assert_eq "alice" "$(manifest_field "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" user)" "XDG: XDG record carries user=alice"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "XDG: no ~/.config record created"

# Scenario XDG unset: show-environment succeeds with no
# XDG_CONFIG_HOME line (TEST_XDG_CONFIG_HOME unset, so the stub
# omits it) — legitimately unset, so ~/.config is migrated with NO
# fallback warning.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-unset.out" 2>&1
xdg_unset_rc=$?
assert_eq "0" "$xdg_unset_rc" "XDG unset: deploy succeeds when show-environment carries no XDG_CONFIG_HOME line"
if [ -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG unset: show-environment was queried (stub touched the marker file)"; fi
if grep -qF "Could not determine" "$WARN_LOG"; then fail "XDG unset: no fallback warning when XDG_CONFIG_HOME is legitimately unset"; else ok; fi
if [ ! -e "$LEGACY_CHELL" ]; then ok; else fail "XDG unset: ~/.config legacy file migrated"; fi
assert_eq "alice" "$(manifest_field "$LEGACY_CHELL" user)" "XDG unset: ~/.config record carries user=alice"

reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
export TEST_XDG_CONFIG_HOME=relative
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-relative.out" 2>&1
assert_eq "1" "$?" "XDG relative: reports partial failure"
assert_eq "CONFIG-V" "$(cat "$LEGACY_CHELL")" "XDG relative: default file untouched"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "XDG relative: no guessed record"
unset TEST_XDG_CONFIG_HOME

# Scenario XDG runtime-absent: the strict uid/runtime gating skips
# the query entirely and defers per-user migration with a warning, and
# the show-environment marker is never touched.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
rm -rf "$CROS_RUNTIME_DIR_BASE/1000"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-noruntime.out" 2>&1
xdg_noruntime_rc=$?
assert_eq "0" "$xdg_noruntime_rc" "XDG runtime-absent: offline deployment succeeds"
if [ ! -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG runtime-absent: unexpected session query"; fi
assert_contains "Deferring per-user" "$WARN_LOG" "XDG runtime-absent: migration deferred"
assert_file_cmp "$SANDBOX/expected-config" "$LEGACY_CHELL" "offline override untouched"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "offline override not recorded"

# Scenario XDG systemctl-fail: the show-environment query itself fails
# (SYSTEMCTL_FAIL=1) — the stub touches the marker on attempt before
# failing. Both possible configuration locations must remain intact.
reset_sandbox
XDG_FAKE_HOME="$FAKE_HOME/xdg-config"
mkdir -p "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d" "$LEGACY_DIR"
printf 'XDG-V\n' > "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf"
printf 'XDG-V\n' > "$SANDBOX/expected-xdg"
printf 'CONFIG-V\n' > "$LEGACY_CHELL"
printf 'CONFIG-V\n' > "$SANDBOX/expected-config"
export TEST_XDG_CONFIG_HOME="$XDG_FAKE_HOME"
export SYSTEMCTL_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/xdg-sysfail.out" 2>&1
xdg_sysfail_rc=$?
unset TEST_XDG_CONFIG_HOME SYSTEMCTL_FAIL
assert_eq "1" "$xdg_sysfail_rc" "XDG systemctl-fail: deploy reports partial failure when show-environment fails"
if [ -f "$SANDBOX/show-environment-queried" ]; then ok; else fail "XDG systemctl-fail: show-environment was queried (stub touched the marker file on attempt, before failing)"; fi
assert_contains "Leaving per-user overrides untouched" "$WARN_LOG" "XDG systemctl-fail: deferred migration explained"
assert_file_cmp "$SANDBOX/expected-config" "$LEGACY_CHELL" "XDG systemctl-fail: default override preserved"
assert_file_cmp "$SANDBOX/expected-xdg" "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" "XDG systemctl-fail: custom XDG legacy file NOT migrated (left in place)"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" user)" "XDG systemctl-fail: no guessed record"
assert_eq "NORECORD" "$(manifest_field "$XDG_FAKE_HOME/wireplumber/wireplumber.conf.d/50-avs-chell.conf" user)" "XDG systemctl-fail: no XDG record created"

# ---------------------------------------------------------------------------
# Scenario RACE: the legacy file is edited AFTER the backup cp but
# before the race guard (EDIT_AFTER_CP stub hook). Deploy must refuse
# the removal (rc=1, file left as V2, removed flag false), and a
# following uninstall must PRESERVE V2 instead of overwriting it with
# the V1 backup (#48 finding 3 transaction).
# ---------------------------------------------------------------------------
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
printf 'V2-EDITED-AFTER-BACKUP\n' > "$SANDBOX/expected-v2edit"
export EDIT_AFTER_CP="$LEGACY_CHELL"
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/race-deploy.out" 2>&1
race_rc=$?
unset EDIT_AFTER_CP
assert_eq "1" "$race_rc" "race guard: deploy fails when the legacy file changes after the backup cp"
assert_file_cmp "$SANDBOX/expected-v2edit" "$LEGACY_CHELL" "race guard: edited legacy file left in place"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "race guard: removed flag stays false after the guard refusal"
race_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V1" "$(cat "$race_backup")" "race guard: removed=false was committed together with the V1 baseline (atomic aware write)"
assert_contains "changed during backup" "$WARN_LOG" "race guard: drift is warned about"
DRY_RUN=0 uninstall_audio > "$SANDBOX/race-uninstall.out" 2>&1
race_rc=$?
assert_eq "0" "$race_rc" "race guard: uninstall succeeds preserving the never-removed file"
assert_file_cmp "$SANDBOX/expected-v2edit" "$LEGACY_CHELL" "race guard: uninstall preserves V2 (does not overwrite it with the V1 backup)"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "race guard: record dropped by uninstall without touching the file"

# ---------------------------------------------------------------------------
# Scenario R3-2: legacy removal transaction recoverability. Selective
# failure injection wraps the manifest writers/readers by name inside
# a subshell (the production code calls them in the same shell), so
# each boundary — pre-mark, aware commit, read-back, rm, mark-true —
# can fail or crash (exit 137) with the on-disk state asserted after.
# The wrappers never leak: they are defined only in the subshell.
# ---------------------------------------------------------------------------
# (1) Post-removal mark-true failure (former W4): the file is gone,
# removed=false + baseline remain, and uninstall reconciles by
# restoring the absent original instead of orphaning the backup.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
(
    _r32_orig="$(declare -f manifest_set_removed_flag)"
    # shellcheck disable=SC2091 # renamed copy of the production helper, by design
    eval "${_r32_orig/manifest_set_removed_flag/_r32_orig_manifest_set_removed_flag}"
    manifest_set_removed_flag() {
        if [ "${3:-}" = "true" ]; then return 1; fi
        _r32_orig_manifest_set_removed_flag "$@"
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-w4-deploy.out" 2>&1
r32_rc=$?
assert_eq "1" "$r32_rc" "R3-2(1): deploy rc=1 when the post-rm mark-true fails"
if [ ! -e "$LEGACY_CHELL" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "R3-2(1): legacy file was removed before the failed mark-true"; fi
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(1): record stays removed=false after the failed mark-true"
r32_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V1" "$(cat "$r32_backup")" "R3-2(1): recorded backup still holds the original"
assert_contains "uninstall will restore from the recorded backup" "$WARN_LOG" "R3-2(1): failure warning states the automatic recovery"
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before"
DRY_RUN=1 uninstall_audio > "$SANDBOX/r32-w4-dry.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(1): dry-run uninstall rc=0"
assert_contains "reconciling against recorded backup" "$SANDBOX/r32-w4-dry.out" "R3-2(1): dry-run preview states the reconciliation restore"
if [ ! -e "$LEGACY_CHELL" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "R3-2(1): dry-run uninstall leaves the legacy file absent"; fi
assert_file_cmp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.before" "R3-2(1): dry-run uninstall leaves the manifest byte-identical"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-w4-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(1): uninstall rc=0"
assert_eq "V1" "$(cat "$LEGACY_CHELL")" "R3-2(1): uninstall restores the absent original from the backup"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(1): record dropped after the reconciled restore"

# (2) W4 + recorded backup deleted before uninstall: rc=1, record
# KEPT with removed=false; recreating the backup makes the retry
# succeed (the kept record is the recovery path).
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
(
    _r32_orig="$(declare -f manifest_set_removed_flag)"
    # shellcheck disable=SC2091 # renamed copy of the production helper, by design
    eval "${_r32_orig/manifest_set_removed_flag/_r32_orig_manifest_set_removed_flag}"
    manifest_set_removed_flag() {
        if [ "${3:-}" = "true" ]; then return 1; fi
        _r32_orig_manifest_set_removed_flag "$@"
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-w4nb-deploy.out" 2>&1
r32_rc=$?
assert_eq "1" "$r32_rc" "R3-2(2): deploy rc=1 when the post-rm mark-true fails"
r32_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
rm -f "$r32_backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-w4nb-uninstall.out" 2>&1
r32_rc=$?
assert_eq "1" "$r32_rc" "R3-2(2): uninstall rc=1 with the recorded backup missing"
assert_contains "keeping record" "$SANDBOX/r32-w4nb-uninstall.out" "R3-2(2): uninstall states the record is kept"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(2): record kept with removed=false for manual recovery"
if [ ! -e "$LEGACY_CHELL" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "R3-2(2): target still absent after the failed uninstall"; fi
printf 'V1\n' > "$r32_backup"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-w4nb-retry.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(2): retry rc=0 once the backup is recreated at the recorded path"
assert_eq "V1" "$(cat "$LEGACY_CHELL")" "R3-2(2): retry restores the original"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(2): record dropped by the retry"

# (3) Crash after rm (subshell exit at the mark-true call): same
# on-disk state as (1), and uninstall restores the original.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
(
    manifest_set_removed_flag() {
        if [ "${3:-}" = "true" ]; then exit 137; fi
        return 0
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-crash-deploy.out" 2>&1
r32_rc=$?
assert_eq "137" "$r32_rc" "R3-2(3): deploy subshell dies at the mark-true boundary"
if [ ! -e "$LEGACY_CHELL" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "R3-2(3): legacy file was removed before the crash"; fi
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(3): flag stays removed=false after the crash"
r32_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V1" "$(cat "$r32_backup")" "R3-2(3): recorded backup holds the original after the crash"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-crash-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(3): uninstall rc=0"
assert_eq "V1" "$(cat "$LEGACY_CHELL")" "R3-2(3): uninstall restores the original after the crash"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(3): record dropped after the restore"

# (4a) Failed fail-closed pre-mark on reinstall: deploy aborts the
# entry before any backup/rm, the prior baseline is retained, and
# the prior true flag is left as-is (documented residual). A retry
# without the failure refreshes, removes, and uninstall restores V2.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
r32_first_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
: > "$CALL_LOG"
(
    _r32_orig="$(declare -f manifest_set_removed_flag)"
    # shellcheck disable=SC2091 # renamed copy of the production helper, by design
    eval "${_r32_orig/manifest_set_removed_flag/_r32_orig_manifest_set_removed_flag}"
    manifest_set_removed_flag() {
        if [ "${3:-}" = "false" ]; then return 1; fi
        _r32_orig_manifest_set_removed_flag "$@"
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-premark-deploy.out" 2>&1
r32_rc=$?
assert_eq "1" "$r32_rc" "R3-2(4a): deploy rc=1 when the pre-mark journal write fails"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(4a): recreated legacy file left untouched"
assert_no_call "cp -a $LEGACY_CHELL" "R3-2(4a): aware backup never entered after the failed pre-mark"
assert_no_call "rm -f $LEGACY_CHELL" "R3-2(4a): no removal attempted after the failed pre-mark"
assert_eq "$r32_first_backup" "$(manifest_field "$LEGACY_CHELL" backup_path)" "R3-2(4a): prior recorded baseline retained"
assert_eq "V1" "$(cat "$r32_first_backup")" "R3-2(4a): prior baseline contents intact"
assert_eq "True" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(4a): prior true flag retained as-is (documented residual)"
assert_contains "aborting this entry without backing up or removing it" "$WARN_LOG" "R3-2(4a): fail-closed abort is warned about"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "R3-2(4a): retry removes the recreated legacy file"; fi
r32_v2_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V2-RECREATED" "$(cat "$r32_v2_backup")" "R3-2(4a): retry refreshes the baseline to V2"
assert_eq "True" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(4a): retry commits removed=true"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-premark-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(4a): uninstall rc=0"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(4a): uninstall restores V2"

# (5a) Crash before the aware delegate on reinstall (pre-mark already
# committed false): a post-crash edit survives uninstall.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
r32_first_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
(
    _r32_orig="$(declare -f backup_file_manifest_aware)"
    # shellcheck disable=SC2091 # renamed copy of the production helper, by design
    eval "${_r32_orig/backup_file_manifest_aware/_r32_orig_backup_file_manifest_aware}"
    backup_file_manifest_aware() {
        if [ "${1:-}" = "$LEGACY_CHELL" ]; then exit 137; fi
        _r32_orig_backup_file_manifest_aware "$@"
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-beforeaware-deploy.out" 2>&1
r32_rc=$?
assert_eq "137" "$r32_rc" "R3-2(5a): deploy subshell dies before the aware call"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(5a): legacy file left in place by the crash"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(5a): pre-mark removed=false committed before the crash"
assert_eq "$r32_first_backup" "$(manifest_field "$LEGACY_CHELL" backup_path)" "R3-2(5a): prior baseline retained"
printf 'V3-AFTER-CRASH\n' > "$LEGACY_CHELL"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-beforeaware-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(5a): uninstall rc=0"
assert_eq "V3-AFTER-CRASH" "$(cat "$LEGACY_CHELL")" "R3-2(5a): uninstall preserves the post-crash edit"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(5a): record dropped by uninstall"

# (5b) Crash after the aware delegate returns (false + refreshed
# baseline committed, file still present): later edits survive.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
(
    _r32_orig="$(declare -f backup_file_manifest_aware)"
    # shellcheck disable=SC2091 # renamed copy of the production helper, by design
    eval "${_r32_orig/backup_file_manifest_aware/_r32_orig_backup_file_manifest_aware}"
    backup_file_manifest_aware() {
        _r32_orig_backup_file_manifest_aware "$@"
        if [ "${1:-}" = "$LEGACY_CHELL" ]; then exit 137; fi
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-afteraware-deploy.out" 2>&1
r32_rc=$?
assert_eq "137" "$r32_rc" "R3-2(5b): deploy subshell dies after the aware call"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(5b): legacy file left in place by the crash"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(5b): removed=false committed with the baseline before the crash"
r32_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
assert_eq "V2-RECREATED" "$(cat "$r32_backup")" "R3-2(5b): refreshed V2 baseline committed before the crash"
printf 'V3-AFTER-CRASH\n' > "$LEGACY_CHELL"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-afteraware-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(5b): uninstall rc=0"
assert_eq "V3-AFTER-CRASH" "$(cat "$LEGACY_CHELL")" "R3-2(5b): uninstall preserves the present file and its later edits"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(5b): record dropped by uninstall"

# (5c) rm failure + uninstall (extends the T9(iii) pattern): the
# still-present file (plus later edits) is preserved, record dropped.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
export SUDO_RM_FAIL=1
DRY_RUN=0 deploy_wireplumber > "$SANDBOX/r32-rmfail-deploy.out" 2>&1
r32_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$r32_rc" "R3-2(5c): deploy rc=1 when the legacy rm fails"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(5c): removed flag stays false when the rm fails"
printf 'V-EDITED-AFTER-RMFAIL\n' > "$LEGACY_CHELL"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-rmfail-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(5c): uninstall rc=0"
assert_eq "V-EDITED-AFTER-RMFAIL" "$(cat "$LEGACY_CHELL")" "R3-2(5c): uninstall preserves the never-removed file and its edits"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(5c): record dropped by uninstall"

# (6) Failed reinstall retains the prior baseline: the aware add
# fails after its cp (orphan cleaned by the aware writer), so the
# recorded V1 baseline and the pre-marked false survive; uninstall
# preserves V2, and a fresh deploy+uninstall cycle round-trips it.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
r32_first_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
printf 'V2-RECREATED\n' > "$LEGACY_CHELL"
(
    _r32_orig="$(declare -f manifest_add_entry)"
    # shellcheck disable=SC2091 # renamed copy of the production helper, by design
    eval "${_r32_orig/manifest_add_entry/_r32_orig_manifest_add_entry}"
    manifest_add_entry() {
        if [ "${1:-}" = "$LEGACY_CHELL" ]; then return 1; fi
        _r32_orig_manifest_add_entry "$@"
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-addfail-deploy.out" 2>&1
r32_rc=$?
assert_eq "1" "$r32_rc" "R3-2(6): deploy rc=1 when the aware manifest add fails"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(6): legacy file left in place"
assert_eq "$r32_first_backup" "$(manifest_field "$LEGACY_CHELL" backup_path)" "R3-2(6): prior baseline path retained after the failed add"
assert_eq "V1" "$(cat "$r32_first_backup")" "R3-2(6): prior baseline contents intact"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(6): pre-mark removed=false landed"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-addfail-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(6): uninstall rc=0"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(6): uninstall preserves the never-removed V2"
assert_success deploy_wireplumber
if [ ! -e "$LEGACY_CHELL" ] && [ ! -L "$LEGACY_CHELL" ]; then ok; else fail "R3-2(6): retry without the wrapper removes the legacy file"; fi
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-addfail-retry.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(6): retry uninstall rc=0"
assert_eq "V2-RECREATED" "$(cat "$LEGACY_CHELL")" "R3-2(6): retry uninstall restores V2"

# (7) Read-back verification refusal: the reader reports true after
# the aware commit, so deploy aborts with no removal attempted; the
# atomically committed false in the manifest makes uninstall
# preserve the file.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'V1\n' > "$LEGACY_CHELL"
: > "$CALL_LOG"
(
    manifest_recorded_removed_flag() {
        printf 'true\n'
        return 0
    }
    DRY_RUN=0 deploy_wireplumber
) > "$SANDBOX/r32-readback-deploy.out" 2>&1
r32_rc=$?
assert_eq "1" "$r32_rc" "R3-2(7): deploy rc=1 when the read-back does not verify removed=false"
assert_eq "V1" "$(cat "$LEGACY_CHELL")" "R3-2(7): legacy file left in place"
assert_no_call "rm -f $LEGACY_CHELL" "R3-2(7): no removal attempted after the read-back refusal"
assert_eq "False" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(7): manifest itself carries the committed removed=false"
assert_contains "could not verify removed=false" "$WARN_LOG" "R3-2(7): read-back refusal is warned about"
printf 'V-EDITED-AFTER-READBACK\n' > "$LEGACY_CHELL"
DRY_RUN=0 uninstall_audio > "$SANDBOX/r32-readback-uninstall.out" 2>&1
r32_rc=$?
assert_eq "0" "$r32_rc" "R3-2(7): uninstall rc=0"
assert_eq "V-EDITED-AFTER-READBACK" "$(cat "$LEGACY_CHELL")" "R3-2(7): uninstall preserves the file and its edits"
assert_eq "NORECORD" "$(manifest_field "$LEGACY_CHELL" removed)" "R3-2(7): record dropped by uninstall"

# ---------------------------------------------------------------------------
# Scenario T15: a just-created sidecar must not linger when the pin
# never happens on a COMPLETED install (SSM-not-found, restart-
# refused, pin failure): the final "uninstall will not restore"
# banner is then true and no later uninstall restores over a
# default this run never replaced. Early aborts (steps 1-2) keep
# the sidecar by design (partial install; see installer comment).
# Also folded in: no-volume sink-name right-trim, the duplicate-
# SSM4567 warning (choice unchanged), and rc=2 restart gating in
# uninstall.
# ---------------------------------------------------------------------------
# No-volume sink line (trailing blanks, no [vol] bracket): the
# candidate name must be right-trimmed so exact resolution works.
reset_sandbox
novol_status="$(printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    $' │      99. alsa_output.no-vol\t  ' \
    ' ├─ Sources:')"
wpctl_sink_entries "$novol_status" > "$SANDBOX/novol-entries.txt"
assert_contains "$(printf '99\t%s' 'alsa_output.no-vol')" "$SANDBOX/novol-entries.txt" "T15 no-vol: sink entries right-trim trailing blanks when there is no [vol] bracket"
assert_eq "99" "$(wpctl_unique_sink_id_for_name "$novol_status" "alsa_output.no-vol")" "T15 no-vol: exact trimmed name resolves to its id"

bracket_status=$'Audio\n  Sinks:\n  31. blue[usb] [vol: 0.90]\n  32. blue [vol: 0.85]'
assert_eq "31" "$(wpctl_unique_sink_id_for_name "$bracket_status" 'blue[usb]')" "T15 preserves brackets in sink names"
assert_eq "32" "$(wpctl_unique_sink_id_for_name "$bracket_status" blue)" "T15 bracket suffix distinguishes sinks"
# Model a stalled status request that emitted apparently valid Settings.
reset_sandbox
mkdir -p "$SANDBOX/timeout-bin"
cat > "$SANDBOX/timeout-bin/timeout" << 'EOF'
#!/bin/sh
if [ "$*" = "-k 1s 3s sudo -n -u alice env XDG_RUNTIME_DIR=$CROS_RUNTIME_DIR_BASE/1000 wpctl status" ] ||
    [ "$*" = "-k 1s 3s wpctl status" ]; then
    printf 'Settings\n  Default Configured Devices:\n'
    : > "$SANDBOX/timeout-observed"
    exit 124
fi
exit 2
EOF
chmod +x "$SANDBOX/timeout-bin/timeout"
printf 'unset\n\n' > "$SIDECAR"
if PATH="$SANDBOX/timeout-bin:$PATH" restore_wpctl_default; then
    fail "T15 a timeout with partial output cannot establish unset policy"
else
    ok
fi
assert_success test -e "$SANDBOX/timeout-observed"
assert_success test -f "$SIDECAR"
assert_no_call "clear-default" "T15 timed-out status preserves policy"
# Exercise the real timeout against a hung client with partial output.
mkdir -p "$SANDBOX/hung-bin"
cat > "$SANDBOX/hung-bin/wpctl" << 'EOF'
#!/bin/sh
printf 'Settings\n  Default Configured Devices:\n'
: > "$SANDBOX/hung-started"
exec /bin/sleep 8
EOF
chmod +x "$SANDBOX/hung-bin/wpctl"
if PATH="$SANDBOX/hung-bin:$PATH" capture_wpctl_configured ""; then
    fail "T15 stalled wpctl must not return an unset policy"
else
    ok
fi
assert_success test -e "$SANDBOX/hung-started"
if (
    sleep() { :; }
    capture_wpctl_configured() {
        if [ -e "$SANDBOX/propagated" ]; then
            printf 'configured\nblue[usb]\n'
        else
            touch "$SANDBOX/propagated"
            printf 'unset\n'
        fi
    }
    wpctl_wait_configured "" $'configured\nblue[usb]'
); then
    ok
else
    fail "T15 verify policy after delayed settings propagation"
fi

# T15a: SSM-not-found (Sinks section exists, no SSM sink). Capture
# succeeds and the sidecar is written at install top, then step 4
# discards it: install rc=0, sidecar ABSENT, pin-skipped banner,
# and uninstall performs no set/clear at all.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.old-analog-stereo [vol: 0.40]' \
    ' │      42. alsa_output.other-sink [vol: 0.70]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.old-analog-stereo' \
    > "$SANDBOX/wpctl-status-n.txt"
cp "$SANDBOX/wpctl-status-n.txt" "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 install_audio > "$SANDBOX/t15-ssmnotfound-install.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15a SSM-not-found: install completes rc=0"
assert_call_present "wpctl-default-alice.txt" "T15a SSM-not-found: sidecar was created at install top (capture succeeded)"
assert_no_call "set-default" "T15a SSM-not-found: no pin attempted without an SSM sink"
assert_contains "SSM4567 sink not found" "$INFO_LOG" "T15a SSM-not-found: SSM-not-found is info-logged"
assert_contains "Removed the just-snapshotted wpctl default sidecar" "$INFO_LOG" "T15a SSM-not-found: just-created sidecar discard is info-logged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T15a SSM-not-found: just-created sidecar removed (no lingering restore trap)"; fi
assert_contains "SSM4567 default sink was not pinned this run" "$WARN_LOG" "T15a SSM-not-found: pin-skipped banner present (now true)"
assert_contains "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run." "$WARN_LOG" "T15a SSM-not-found: discarded-case banner text unchanged (exact)"
: > "$SANDBOX/wpctl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t15-ssmnotfound-uninstall.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15a SSM-not-found: uninstall succeeds"
assert_no_call "set-default" "T15a SSM-not-found: uninstall performs no set-default (no lingering sidecar)"
assert_no_call "clear-default" "T15a SSM-not-found: uninstall performs no clear-default"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T15a SSM-not-found: sidecar still absent after uninstall"; fi

# T15b: restart-refused (restarted=0). Capture succeeds first
# (runtime dir present), then the step-1 hook removes alice's
# runtime dir — CROS_RUNTIME_DIR_BASE/<uid> is absent at step 4, so
# restart_pw_for_user confirms no session (rc=3) and the pin is skipped: the
# just-created sidecar must be discarded, not linger.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
(
    fix_ucm_fallbacks() {
        printf '%s\n' "fix_ucm_fallbacks" >> "$CALL_LOG"
        rm -rf "$CROS_RUNTIME_DIR_BASE/1000"
        return 0
    }
    DRY_RUN=0 install_audio
) > "$SANDBOX/t15-restartrefused-install.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15b restart-refused: install completes rc=0"
assert_call_present "wpctl-default-alice.txt" "T15b restart-refused: sidecar was created at install top (capture succeeded before the runtime dir vanished)"
assert_no_call "set-default" "T15b restart-refused: no pin attempted when the restart is refused"
assert_contains "No usable PipeWire session" "$WARN_LOG" "T15b restart-refused: restart refusal is warned about"
assert_contains "Removed the just-snapshotted wpctl default sidecar" "$INFO_LOG" "T15b restart-refused: just-created sidecar discard is info-logged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T15b restart-refused: just-created sidecar removed (no lingering restore trap)"; fi
assert_contains "SSM4567 default sink was not pinned this run" "$WARN_LOG" "T15b restart-refused: pin-skipped banner present (now true)"
assert_contains "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run." "$WARN_LOG" "T15b restart-refused: discarded-case banner text unchanged (exact)"

# A failed node listing may still print convincing partial output.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export WPCTL_FAIL_NAMES=1
DRY_RUN=0 install_audio > "$SANDBOX/t15-partial-names.out" 2>&1
unset WPCTL_FAIL_NAMES
assert_no_call "set-default" "T15 failed name listing cannot authorize a pin"
assert_success test ! -e "$SIDECAR"

# T15c: install pin failure (set-default fails): the pin WAS
# attempted, and the just-created sidecar is discarded via the
# shared helper (pin-failure behavior preserved from T9-era code).
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export WPCTL_FAIL_SET_DEFAULT=1
DRY_RUN=0 install_audio > "$SANDBOX/t15-pinfail-install.out" 2>&1
t15_rc=$?
unset WPCTL_FAIL_SET_DEFAULT
assert_eq "1" "$t15_rc" "T15c pin-failure: install reports the set-default failure"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "T15c pin-failure: pin was attempted on the SSM sink"
assert_contains "SSM4567 sink 45 found, but set-default failed" "$WARN_LOG" "T15c pin-failure: pin failure is warned about"
assert_contains "Removed the just-snapshotted wpctl default sidecar" "$INFO_LOG" "T15c pin-failure: just-created sidecar discard is info-logged"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T15c pin-failure: just-created sidecar removed"; fi
assert_contains "SSM4567 default sink was not pinned this run" "$WARN_LOG" "T15c pin-failure: pin-skipped banner present (now true)"

# T15d: early-abort retention (deploy failure at step 2). The
# legacy backup cp fails (pattern-scoped to the legacy path so the
# earlier asound snapshot and sidecar capture succeed): install
# aborts rc=1 BEFORE the pin, and the just-captured sidecar is
# KEPT by design — a partially-applied install may be rolled back
# and the sidecar is the captured pre-install policy. No final
# pin-skipped banner prints on this rc=1 path.
reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'LEGACY-CHELL\n' > "$LEGACY_CHELL"
printf 'LEGACY-CHELL\n' > "$SANDBOX/expected-legacy-chell"
printf 'S0\n' > "$ASOUND_STATE"
write_wpctl_default_fixtures "41" "alsa_output.old-analog-stereo" "OldSink"
export SUDO_CP_FAIL="$LEGACY_CHELL"
DRY_RUN=0 install_audio > "$SANDBOX/t15-deployfail-install.out" 2>&1
t15_rc=$?
unset SUDO_CP_FAIL
assert_eq "1" "$t15_rc" "T15d deploy-failure: install aborts rc=1 at the deploy step"
assert_no_call "set-default" "T15d deploy-failure: pin never attempted on the abort path"
if [ -f "$SIDECAR" ]; then ok; else fail "T15d deploy-failure: sidecar RETAINED on early abort (partial install may be rolled back)"; fi
assert_eq "configured" "$(sed -n '1p' "$SIDECAR")" "T15d deploy-failure: retained sidecar holds the captured pre-install policy"
assert_contains "Previous configured default was captured to $SIDECAR; uninstall will restore it" "$INFO_LOG" "T15d deploy-failure: sidecar retention for rollback is info-logged"
assert_file_cmp "$SANDBOX/expected-legacy-chell" "$LEGACY_CHELL" "T15d deploy-failure: legacy file left in place by the failed backup"

# T15e: duplicate SSM4567 sinks. Step 4 warns with the count
# before pinning, but the pin choice (first match) is unchanged.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.old-analog-stereo [vol: 0.40]' \
    ' │      45. alsa_output.test-ssm4567 [vol: 0.70]' \
    ' │      46. alsa_output.test-ssm4567-hdmi [vol: 0.70]' \
    ' ├─ Sources:' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.old-analog-stereo' \
    > "$SANDBOX/wpctl-status-n.txt"
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. OldSink [vol: 0.40]' \
    ' │      45. SSM4567 HiFi [vol: 0.70]' \
    ' │      46. SSM4567 HDMI [vol: 0.70]' \
    ' ├─ Sources:' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.old-analog-stereo' \
    > "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 install_audio > "$SANDBOX/t15-dupssm-install.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15e duplicate-SSM: install succeeds"
assert_exact_line "set-default 45" "$SANDBOX/wpctl.log" "T15e duplicate-SSM: first SSM match is still pinned (choice unchanged)"
assert_no_exact_line "set-default 46" "$SANDBOX/wpctl.log" "T15e duplicate-SSM: second SSM match is not pinned"
assert_contains "Multiple SSM4567 sinks found (2); pinning first match (45)" "$WARN_LOG" "T15e duplicate-SSM: duplicate SSM sinks are warned about with count before the pin"
if [ -f "$SIDECAR" ]; then ok; else fail "T15e duplicate-SSM: sidecar kept after a successful pin"; fi

# T15f: restart gating on a corrupt-ish manifest. A malformed
# "user" on the OTHER component's record makes
# manifest_has_audio_records return rc=2, but the per-record audio
# rollback still succeeds — rc=2 must count as need-restart (the
# restart is best-effort/harmless; skipping it would lose the
# WirePlumber reload for the audio config that rolled back). The
# asound pre-read is corrupt (the malformed sibling) and the
# post-rollback read is still corrupt, so the owed reapply defers
# honestly: rc=1 with the marker kept, not an info-skip rc=0.
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'POWER-CONF\n' > "$SANDBOX/etc/power.conf"
printf 'POWER-CONF\n' > "$SANDBOX/backups/power-backup.conf"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    },
    {
      "target": "$SANDBOX/etc/power.conf",
      "component": "power",
      "components": ["power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/power-backup.conf",
      "user": "BAD USER"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
audio_rec_rc=0
manifest_has_audio_records || audio_rec_rc=$?
assert_eq "2" "$audio_rec_rc" "T15f rc2 gating: seeded manifest is corrupt-ish for manifest_has_audio_records (rc=2)"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t15-rc2-uninstall.out" 2>&1
t15_rc=$?
assert_eq "1" "$t15_rc" "T15f rc2 gating: uninstall fails rc=1 (corrupt post-read defers the owed ALSA reapply honestly)"
assert_exact_line "--user restart pipewire wireplumber" "$SANDBOX/systemctl.log" "T15f rc2 gating: rc=2 counts as need-restart (session restarted)"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "T15f rc2 gating: audio asound record rolled back"
assert_eq "POWER-CONF" "$(cat "$SANDBOX/etc/power.conf")" "T15f rc2 gating: other-component file untouched"
assert_eq "1" "$(manifest_count)" "T15f rc2 gating: other-component record kept (audio record dropped)"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "T15f rc2 gating: conservative marker kept (corrupt pre-read treated the record as still-present, alsactl deferred)"; fi
assert_no_call "alsactl" "T15f rc2 gating: no alsactl reapply while the post-rollback record state is unreadable"
assert_contains "deferring alsactl reapply and keeping the pending-reapply marker" "$WARN_LOG" "T15f rc2 gating: corrupt post-read deferral is warned (not an info-skip)"

# T15g: pin-skipped banner truth with a PRE-EXISTING first-wins
# sidecar. The asound snapshot first creates a live audio manifest
# record, so the seeded v2 sidecar is first-wins at install top
# (CREATED=0, discard is a no-op): a SSM-not-found install must keep
# the seeded sidecar, print the variant final banner (never the
# "will not restore" claim), and uninstall must restore the seeded
# name by its resolved id.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
assert_success snapshot_asound_state
printf '%s\n' "configured" "alsa_output.other-sink" > "$SIDECAR"
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.old-analog-stereo [vol: 0.40]' \
    ' │      42. alsa_output.other-sink [vol: 0.70]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.old-analog-stereo' \
    > "$SANDBOX/wpctl-status-n.txt"
cp "$SANDBOX/wpctl-status-n.txt" "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 install_audio > "$SANDBOX/t15-preexisting-install.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15g pre-existing-sidecar: install completes rc=0"
assert_contains "Keeping first wpctl default snapshot: $SIDECAR" "$INFO_LOG" "T15g pre-existing-sidecar: seeded sidecar kept first-wins at install top"
if grep -qF -- "Removed the just-snapshotted wpctl default sidecar" "$INFO_LOG"; then fail "T15g pre-existing-sidecar: discard must be a no-op for a pre-existing sidecar"; else ok; fi
assert_no_call "set-default" "T15g pre-existing-sidecar: no pin attempted without an SSM sink"
assert_contains "SSM4567 was not pinned this run; a previously captured default sidecar remains ($SIDECAR) and uninstall will restore it." "$WARN_LOG" "T15g pre-existing-sidecar: variant pin-skipped banner present"
if grep -qF -- "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run." "$WARN_LOG"; then fail "T15g pre-existing-sidecar: false 'will not restore' final banner must not print"; else ok; fi
if [ -f "$SIDECAR" ]; then ok; else fail "T15g pre-existing-sidecar: seeded sidecar survives install"; fi
assert_eq "alsa_output.other-sink" "$(sed -n '2p' "$SIDECAR")" "T15g pre-existing-sidecar: seeded sidecar content unchanged by install"
: > "$SANDBOX/wpctl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/t15-preexisting-uninstall.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15g pre-existing-sidecar: uninstall succeeds"
assert_exact_line "set-default 42" "$SANDBOX/wpctl.log" "T15g pre-existing-sidecar: uninstall restores the seeded sidecar by resolved id"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T15g pre-existing-sidecar: sidecar removed after uninstall restore"; fi

# T15h: empty-sinks section + pre-existing sidecar. Capture is
# unavailable (empty status), so no sidecar is written this run
# (CREATED=0) and the seeded sidecar remains: the empty-section
# warning and the final banner must both take their variant forms.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
assert_success snapshot_asound_state
printf '%s\n' "configured" "alsa_output.other-sink" > "$SIDECAR"
: > "$SANDBOX/wpctl-status-n.txt"
: > "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 install_audio > "$SANDBOX/t15-empty-preexisting-install.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15h empty-section-pre-existing: install completes rc=0"
assert_contains "No default sink captured (session may be unavailable or no default set); SSM4567 pin skipped — an earlier captured default remains and uninstall will restore it." "$WARN_LOG" "T15h empty-section-pre-existing: variant empty-section warning present"
if grep -qF -- "SSM4567 pin skipped — uninstall will not restore a previous default." "$WARN_LOG"; then fail "T15h empty-section-pre-existing: false 'will not restore' empty-section warning must not print"; else ok; fi
assert_contains "SSM4567 was not pinned this run; a previously captured default sidecar remains ($SIDECAR) and uninstall will restore it." "$WARN_LOG" "T15h empty-section-pre-existing: variant final banner present"
if [ -f "$SIDECAR" ]; then ok; else fail "T15h empty-section-pre-existing: seeded sidecar survives install"; fi

# T15i: discard rm FAILURE for a just-created sidecar (SSM-not-found
# install; the sudo stub fails only rm calls touching the sidecar
# path). The sidecar remains, so the final banner must take the
# variant form, not the "will not restore" claim.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf '%s\n' \
    'Audio' \
    ' ├─ Sinks:' \
    ' │  *   41. alsa_output.old-analog-stereo [vol: 0.40]' \
    ' │      42. alsa_output.other-sink [vol: 0.70]' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.old-analog-stereo' \
    > "$SANDBOX/wpctl-status-n.txt"
cp "$SANDBOX/wpctl-status-n.txt" "$SANDBOX/wpctl-status.txt"
export SUDO_RM_FAIL="$SIDECAR"
DRY_RUN=0 install_audio > "$SANDBOX/t15-discardfail-install.out" 2>&1
t15_rc=$?
unset SUDO_RM_FAIL
assert_eq "0" "$t15_rc" "T15i discard-failure: install completes rc=0 despite the failed discard rm"
assert_contains "Could not remove the just-snapshotted wpctl default sidecar $SIDECAR (SSM4567 sink not found); it remains" "$WARN_LOG" "T15i discard-failure: failed discard is warned about"
if grep -qF -- "Removed the just-snapshotted wpctl default sidecar" "$INFO_LOG"; then fail "T15i discard-failure: discard success must not be info-logged"; else ok; fi
assert_contains "SSM4567 was not pinned this run; a previously captured default sidecar remains ($SIDECAR) and uninstall will restore it." "$WARN_LOG" "T15i discard-failure: variant pin-skipped banner present"
if grep -qF -- "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run." "$WARN_LOG"; then fail "T15i discard-failure: false 'will not restore' final banner must not print"; else ok; fi
if [ -f "$SIDECAR" ]; then ok; else fail "T15i discard-failure: sidecar remains after the failed discard rm"; fi

# T15j: empty-sinks section with a just-created sidecar. Capture
# succeeds from the Settings section (no Sinks section in either
# view), so the sidecar is written at install top and discarded in
# the empty-section branch BEFORE its warning: both banners keep
# their exact "will not restore" text and the sidecar is gone.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf '%s\n' \
    'Audio' \
    ' ├─ Sources:' \
    ' │  *   46. alsa_input.test-mic [vol: 0.50]' \
    'Settings' \
    ' └─ Default Configured Devices:' \
    '         0. Audio/Sink    alsa_output.old-analog-stereo' \
    > "$SANDBOX/wpctl-status-n.txt"
cp "$SANDBOX/wpctl-status-n.txt" "$SANDBOX/wpctl-status.txt"
DRY_RUN=0 install_audio > "$SANDBOX/t15-empty-discarded-install.out" 2>&1
t15_rc=$?
assert_eq "0" "$t15_rc" "T15j empty-section-discarded: install completes rc=0"
assert_contains "Removed the just-snapshotted wpctl default sidecar $SIDECAR (no sink captured at pin time)" "$INFO_LOG" "T15j empty-section-discarded: just-created sidecar discard is info-logged"
assert_contains "No default sink captured (session may be unavailable or no default set); SSM4567 pin skipped — uninstall will not restore a previous default." "$WARN_LOG" "T15j empty-section-discarded: empty-section warning keeps the exact will-not-restore text"
assert_contains "SSM4567 default sink was not pinned this run (see warnings above); uninstall will not restore a previous default for this run." "$WARN_LOG" "T15j empty-section-discarded: final banner keeps the exact will-not-restore text"
if [ ! -e "$SIDECAR" ]; then ok; else fail "T15j empty-section-discarded: just-created sidecar removed"; fi

# ---------------------------------------------------------------------------
# Scenario C1: live snapshot preferred over the persisted file.
# Persisted baseline S0 is stale vs live L0; install mutates both;
# uninstall must reapply L0 (the actual -f live file), never S0,
# and the live snapshot is first-wins across a reinstall.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
assert_eq "L0" "$(cat "$ALSA_LIVE")" "C1: live snapshot (actual alsactl -f store target) holds the pre-install live controls L0"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C1: no live-capture-unavailable sentinel after a successful live capture"; fi
printf 'L1\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
assert_eq "L0" "$(cat "$ALSA_LIVE")" "C1: live snapshot is first-wins (reinstall keeps L0, not mutated L1)"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c1-uninstall.out" 2>&1
c1_rc=$?
assert_eq "0" "$c1_rc" "C1: uninstall succeeds"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C1: persisted file rolled back to S0"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C1: applied live state is L0 (live snapshot preferred over persisted S0)"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C1: restore argv is alsactl -I -f <live> restore"
assert_no_call "alsactl restore" "C1: never a bare plain alsactl restore"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C1: marker gone after successful reapply"; fi

# C1b: an EMPTY leftover live file (failed partial store) is removed
# and recaptured instead of being kept first-wins.
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
: > "$ALSA_LIVE"
assert_success snapshot_asound_state
assert_eq "L0" "$(cat "$ALSA_LIVE")" "C1b: empty leftover live file removed and recaptured (L0)"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C1b: no sentinel after the successful recapture of an empty leftover"; fi

# ---------------------------------------------------------------------------
# Scenario C2: live capture failure is best-effort — snapshot (the
# install first step) still succeeds with a warning, and uninstall
# falls back to the persisted-file snapshot with -I -f.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE=1
assert_success snapshot_asound_state
assert_contains "Could not capture live mixer state" "$WARN_LOG" "C2: live store failure warned"
assert_contains "uninstall will fall back to the persisted-file snapshot" "$WARN_LOG" "C2: fallback to the persisted snapshot is stated"
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C2: no live file left behind by the failed store"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C2: live-capture-unavailable sentinel PRESENT after the failed store (cycle outcome recorded)"; fi
unset ALSACTL_FAIL_STORE
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
expected_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c2-uninstall.out" 2>&1
c2_rc=$?
assert_eq "0" "$c2_rc" "C2: uninstall succeeds via the persisted fallback"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C2: applied state is the persisted S0"
assert_exact_line "-I -f $expected_backup restore" "$SANDBOX/alsactl.log" "C2: persisted restore argv is alsactl -I -f <asound.state> restore"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C2: marker gone after successful persisted reapply"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C2: sentinel gone after the successful persisted reapply (cycle ended)"; fi

# ---------------------------------------------------------------------------
# Scenarios C3/C4: pending reapply across a sibling failure
# (finding 4 core). Two audio records (asound + WP config); the WP
# backup is missing, so uninstall #1 restores asound.state (record
# dropped) but fails rc=1 with NO alsactl call and the marker kept.
# After repairing the WP backup, uninstall #2 must still reapply
# (C3: live L0; C4: persisted-only S0) and clear the marker.
# ---------------------------------------------------------------------------
seed_asound_and_wp() {
    printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
    printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
    printf 'DEPLOYED-WP\n' > "$WP_DST/50-avs-chell.conf"
    cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    },
    {
      "target": "$WP_DST/50-avs-chell.conf",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/wp-backup.conf"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
}

reset_sandbox
seed_asound_and_wp
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c3-uninstall1.out" 2>&1
c3_rc=$?
assert_eq "1" "$c3_rc" "C3: uninstall #1 fails rc=1 on the missing WP backup"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C3: asound file restored by uninstall #1 despite the sibling failure"
assert_eq "NORECORD" "$(manifest_field "$ASOUND_STATE" was_existing)" "C3: asound record already dropped by uninstall #1"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C3: pending marker PRESENT after sibling failure"; fi
assert_no_call "alsactl" "C3: no alsactl call on the deferred uninstall #1"
printf 'WP-ORIGINAL\n' > "$SANDBOX/backups/wp-backup.conf"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c3-uninstall2.out" 2>&1
c3_rc=$?
assert_eq "0" "$c3_rc" "C3: retry uninstall #2 succeeds after repairing the WP backup"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C3: retry reapplies the live snapshot L0 (pending not lost)"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C3: retry restore argv is alsactl -I -f <live> restore"
assert_eq "WP-ORIGINAL" "$(cat "$WP_DST/50-avs-chell.conf")" "C3: WP config restored by the retry"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C3: marker gone after the successful retry reapply"; fi

reset_sandbox
seed_asound_and_wp
export STUB_APPLIED_STATE="$STUB_APPLIED"
for attempt in publish retry; do
    FAIL_SYNC_PATH="$ALSA_MARKER" DRY_RUN=0 uninstall_audio > "$SANDBOX/c4-$attempt.out" 2>&1
    assert_eq "1" "$?" "C4 $attempt: sync failure blocks rollback"
    assert_contains "sync failed" "$SANDBOX/c4-$attempt.out" "C4 $attempt: durability error reported"
    assert_eq "True" "$(manifest_field "$ASOUND_STATE" was_existing)" "C4 $attempt: original record retained"
    if [ -s "$ALSA_MARKER" ]; then ok; else fail "C4 $attempt: marker kept"; fi
done
DRY_RUN=0 uninstall_audio > "$SANDBOX/c4-uninstall1.out" 2>&1
c4_rc=$?
assert_eq "1" "$c4_rc" "C4 persisted-only: uninstall #1 fails rc=1 on the missing WP backup"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C4 persisted-only: marker PRESENT after sibling failure"; fi
assert_no_call "alsactl" "C4 persisted-only: no alsactl call on uninstall #1"
printf 'WP-ORIGINAL\n' > "$SANDBOX/backups/wp-backup.conf"
printf "LATER\n" > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c4-uninstall2.out" 2>&1
c4_rc=$?
assert_eq "0" "$c4_rc" "C4 persisted-only: retry succeeds"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C4 persisted-only: retry reapplies the persisted S0 file"
assert_exact_line "-I -f $SANDBOX/backups/asound-backup.state restore" "$SANDBOX/alsactl.log" "C4 persisted-only: retry restore argv is alsactl -I -f <asound.state> restore"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C4 persisted-only: marker gone after the retry"; fi

# ---------------------------------------------------------------------------
# Scenario C5: asound record owned ONLY by power — audio uninstall
# must write no marker, call no alsactl, and leave everything alone.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "power",
      "components": ["power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=0 uninstall_audio > "$SANDBOX/c5-uninstall.out" 2>&1
c5_rc=$?
assert_eq "0" "$c5_rc" "C5 non-audio: audio uninstall on a power-only asound record succeeds as a no-op"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C5 non-audio: asound file untouched"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C5 non-audio: no marker written"; fi
assert_no_call "alsactl" "C5 non-audio: no alsactl call"
assert_eq "1" "$(manifest_count)" "C5 non-audio: power record kept"

# ---------------------------------------------------------------------------
# Scenario C6: shared record [audio, power] — audio uninstall
# RELEASES its share (file NOT restored, no alsactl, marker kept);
# after power rolls back (file restored, record dropped), a second
# audio uninstall completes the pending reapply and clears the marker.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio", "power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=0 uninstall_audio > "$SANDBOX/c6-uninstall1.out" 2>&1
c6_rc=$?
assert_eq "0" "$c6_rc" "C6 shared: audio uninstall succeeds releasing its share"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C6 shared: file NOT restored yet (power still owns it)"
assert_contains '"power"' "$SANDBOX/manifest/install-manifest.json" "C6 shared: record retained for power after audio release"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C6 shared: marker remains after audio release"; fi
assert_no_call "alsactl" "C6 shared: NO alsactl reapply while the record is still present"
rollback_component "power" > "$SANDBOX/c6-power.out" 2>&1
c6_rc=$?
assert_eq "0" "$c6_rc" "C6 shared: power rollback succeeds"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C6 shared: power rollback (last owner) restores the file"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c6-uninstall2.out" 2>&1
c6_rc=$?
assert_eq "0" "$c6_rc" "C6 shared: second audio uninstall succeeds"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C6 shared: pending reapply completes from the live snapshot"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C6 shared: alsactl -I -f <live> restore runs once the record is gone"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C6 shared: marker gone after the completed reapply"; fi

# ---------------------------------------------------------------------------
# Scenario C7: alsactl restore failure is honest — uninstall rc=1,
# marker kept; retry with the failure cleared succeeds and clears it.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L1\n' > "$STUB_LIVE"
export ALSACTL_FAIL_RESTORE=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/c7-uninstall1.out" 2>&1
c7_rc=$?
assert_eq "1" "$c7_rc" "C7 restore-fail: uninstall rc=1 when alsactl restore fails"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C7 restore-fail: marker KEPT for retry"; fi
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C7 restore-fail: nothing applied by the failed restore"; fi
assert_contains "restore failed" "$WARN_LOG" "C7 restore-fail: failure warned about"
unset ALSACTL_FAIL_RESTORE
DRY_RUN=0 uninstall_audio > "$SANDBOX/c7-uninstall2.out" 2>&1
c7_rc=$?
assert_eq "0" "$c7_rc" "C7 restore-fail: retry succeeds once alsactl works again"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C7 restore-fail: retry applies the live snapshot L0"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C7 restore-fail: marker gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C8: pending marker with NO manifest at all (manifest
# deleted manually after a deferred reapply) — the marker alone
# drives the reapply to completion.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'L0\n' > "$ALSA_LIVE"
assert_success alsa_write_reapply_marker seeded live false captured ""
export STUB_APPLIED_STATE="$STUB_APPLIED"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c8-uninstall.out" 2>&1
c8_rc=$?
assert_eq "0" "$c8_rc" "C8 no-manifest-marker: uninstall completes the pending reapply"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C8 no-manifest-marker: live snapshot applied"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C8 no-manifest-marker: marker removed"; fi

# ---------------------------------------------------------------------------
# Scenario C9: live snapshot lifetime is bound to its install cycle.
# Two full cycles WITHOUT a sandbox reset: cycle 1 installs live L0
# and uninstalls (applied L0, live file GONE); cycle 2 (persisted
# baseline S1, stub live L2) must recapture L2 and apply L2 — never
# the stale cycle-1 L0.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
assert_eq "L0" "$(cat "$ALSA_LIVE")" "C9 cycle1: install captures live L0"
printf 'MUT1\n' > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c9-uninstall1.out" 2>&1
c9_rc=$?
assert_eq "0" "$c9_rc" "C9 cycle1: uninstall succeeds"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C9 cycle1: applied live state is L0"
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C9 cycle1: live snapshot GONE after the successful reapply (lifetime bound)"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C9 cycle1: marker gone after the successful reapply"; fi
printf 'S1\n' > "$ASOUND_STATE"
printf 'L2\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
assert_eq "L2" "$(cat "$ALSA_LIVE")" "C9 cycle2: install recaptures the new live state L2"
c9_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
assert_eq "S1" "$(cat "$c9_backup")" "C9 cycle2: persisted baseline is the new S1"
printf 'MUT2\n' > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c9-uninstall2.out" 2>&1
c9_rc=$?
assert_eq "0" "$c9_rc" "C9 cycle2: uninstall succeeds"
assert_eq "L2" "$(cat "$STUB_APPLIED")" "C9 cycle2: applied live state is L2 (not stale L0)"
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C9 cycle2: live snapshot GONE after the successful reapply"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C9 cycle2: marker gone after the successful reapply"; fi

# ---------------------------------------------------------------------------
# Scenario C10: install-side stale-live guard. A non-empty live file
# with NO attributable asound record and NO pending marker is a
# stale leftover: warn, remove and recapture. A marker present (or
# a corrupt pre-read) keeps first-wins — a cycle is in progress (or
# staleness cannot be proven).
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S1\n' > "$ASOUND_STATE"
printf 'LSTALE\n' > "$ALSA_LIVE"
printf 'L2\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
assert_eq "L2" "$(cat "$ALSA_LIVE")" "C10 stale: leftover live file recaptured as L2 (not kept)"
assert_contains "Stale ALSA live snapshot" "$WARN_LOG" "C10 stale: stale leftover removal is warned about"

reset_sandbox
printf 'S1\n' > "$ASOUND_STATE"
printf 'LKEEP\n' > "$ALSA_LIVE"
assert_success alsa_write_reapply_marker seeded live false captured ""
printf 'L2\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
if snapshot_asound_state; then fail "C10 marker-keep: pending journal blocks new cycle"; else ok; fi
assert_eq "LKEEP" "$(cat "$ALSA_LIVE")" "C10 marker-keep: live file kept first-wins while a cycle is in progress (marker present)"
assert_contains "Complete --uninstall" "$WARN_LOG" "C10 pending journal: retry advice"

reset_sandbox
printf 'LKEEP\n' > "$ALSA_LIVE"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
assert_success snapshot_alsa_live_state
assert_eq "LKEEP" "$(cat "$ALSA_LIVE")" "C10 corrupt-keep: corrupt pre-read keeps the live file (conservative)"

# C10 corrupt + live-absent (direct caller, no args): the
# recapture gate forbids storing (corrupt is cycle evidence),
# writes the sentinel, and makes no store attempt at all.
reset_sandbox
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
printf 'L2\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_alsa_live_state
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C10 corrupt-absent: no live snapshot written (recapture forbidden on corrupt evidence)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C10 corrupt-absent: sentinel written on gate refusal"; fi
assert_no_call "alsactl" "C10 corrupt-absent: no alsactl store attempted"
assert_contains "not recapturing mutated live controls" "$WARN_LOG" "C10 corrupt-absent: gate refusal is warned about"

# ---------------------------------------------------------------------------
# Scenario C11 (P1 shape): was_existing=false + attributable + live
# snapshot — the marker must be written for this shape too (the live
# snapshot is the only reapply source once rollback removes the
# persisted file). A failed restore keeps the marker for retry; the
# retry applies the live snapshot and clears marker and live file.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CREATED-BY-INSTALL\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": ""
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export ALSACTL_FAIL_RESTORE=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/c11-uninstall1.out" 2>&1
c11_rc=$?
assert_eq "1" "$c11_rc" "C11 false+live: uninstall #1 fails rc=1 when the restore fails"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C11 false+live: marker PRESENT after the failed restore (false+live writes it)"; fi
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C11 false+live: live restore was attempted on run 1"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C11 false+live: nothing applied by the failed restore"; fi
if [ ! -e "$ASOUND_STATE" ]; then ok; else fail "C11 false+live: persisted file removed by the rollback (was_existing=false)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C11 false+live: live snapshot KEPT after the failed restore"; fi
unset ALSACTL_FAIL_RESTORE
DRY_RUN=0 uninstall_audio > "$SANDBOX/c11-uninstall2.out" 2>&1
c11_rc=$?
assert_eq "0" "$c11_rc" "C11 false+live: retry succeeds once alsactl works again"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C11 false+live: retry applies the live snapshot L0"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C11 false+live: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C11 false+live: live snapshot gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C12 (P1b sibling-failure false variant): was_existing=false
# + attributable + live, with a sibling WP record whose backup is
# missing. Uninstall #1 rolls back asound but fails on the sibling:
# the marker (written at uninstall start for the false+live shape)
# must be present and NO alsactl call may happen; after repairing
# the WP backup the retry applies the live snapshot.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CREATED-BY-INSTALL\n' > "$ASOUND_STATE"
printf 'DEPLOYED-WP\n' > "$WP_DST/50-avs-chell.conf"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": ""
    },
    {
      "target": "$WP_DST/50-avs-chell.conf",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/wp-backup.conf"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=0 uninstall_audio > "$SANDBOX/c12-uninstall1.out" 2>&1
c12_rc=$?
assert_eq "1" "$c12_rc" "C12 false sibling: uninstall #1 fails rc=1 on the missing WP backup"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C12 false sibling: marker PRESENT after the sibling failure (false+live writes it at start)"; fi
assert_no_call "alsactl" "C12 false sibling: no alsactl call on the deferred uninstall #1"
if [ ! -e "$ASOUND_STATE" ]; then ok; else fail "C12 false sibling: persisted file removed by uninstall #1 despite the sibling failure"; fi
printf 'WP-ORIGINAL\n' > "$SANDBOX/backups/wp-backup.conf"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c12-uninstall2.out" 2>&1
c12_rc=$?
assert_eq "0" "$c12_rc" "C12 false sibling: retry succeeds after repairing the WP backup"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C12 false sibling: retry applies the live snapshot L0"
assert_eq "WP-ORIGINAL" "$(cat "$WP_DST/50-avs-chell.conf")" "C12 false sibling: WP config restored by the retry"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C12 false sibling: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C12 false sibling: live snapshot gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C13 (P5 shared-false): shared [audio, power] record with
# was_existing=false. Audio release keeps the marker, calls no
# alsactl, leaves the file in place, and the deferral wording must
# NOT claim the file "was removed" (it was not — power still owns
# it). After power rolls back, a second audio uninstall completes.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio", "power"],
      "was_existing": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": ""
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=0 uninstall_audio > "$SANDBOX/c13-uninstall1.out" 2>&1
c13_rc=$?
assert_eq "0" "$c13_rc" "C13 shared-false: audio uninstall succeeds releasing its share"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C13 shared-false: file NOT removed (power still owns it)"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C13 shared-false: marker remains after audio release"; fi
assert_no_call "alsactl" "C13 shared-false: NO alsactl reapply while the record is still present"
assert_contains "was not restored by this uninstall (still present in the manifest" "$WARN_LOG" "C13 shared-false: shared-deferral wording applies for was_existing=false too"
if grep -qF -- "asound.state did not exist before install and was removed" "$INFO_LOG" "$WARN_LOG"; then fail "C13 shared-false: must not claim the file was removed while power still owns it"; else ok; fi
assert_contains '"power"' "$SANDBOX/manifest/install-manifest.json" "C13 shared-false: record retained for power after audio release"
rollback_component "power" > "$SANDBOX/c13-power.out" 2>&1
c13_rc=$?
assert_eq "0" "$c13_rc" "C13 shared-false: power rollback succeeds"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c13-uninstall2.out" 2>&1
c13_rc=$?
assert_eq "0" "$c13_rc" "C13 shared-false: second audio uninstall succeeds"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C13 shared-false: pending reapply completes from the live snapshot"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C13 shared-false: marker gone after the completed reapply"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C13 shared-false: live snapshot gone after the completed reapply"; fi

# ---------------------------------------------------------------------------
# Scenario C14 (P2 shape): attributable record with removed=false —
# install never removed the target, so uninstall must preserve the
# current state: NO marker written, NO alsactl (live or persisted),
# record still dropped — and the live snapshot is deleted too, so a
# later uninstall cannot auto-apply it as an orphan-live reapply. The
# dry preview mirrors this (announcing the live removal, deleting
# nothing). A non-bool removed reads as the conservative "false"
# token at pre-read.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "removed": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
assert_eq "true true false false" "$(manifest_asound_pre_read "$ASOUND_STATE")" "C14 removed=false: pre-read reports state/attributable/removed/shared tokens"
DRY_RUN=1 uninstall_audio > "$SANDBOX/c14-dry.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false: dry preview succeeds"
assert_contains "asound record was never removed by install; preserving current state" "$DRYRUN_LOG" "C14 removed=false: dry preview mirrors the preservation (no alsactl)"
assert_contains "would remove live ALSA snapshot $ALSA_LIVE" "$DRYRUN_LOG" "C14 removed=false: dry preview announces live snapshot removal"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C14 removed=false: dry preview leaves the file untouched"
assert_eq "L0" "$(cat "$ALSA_LIVE")" "C14 removed=false: dry preview leaves the live snapshot untouched (no mutation in dry-run)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C14 removed=false: dry preview writes no marker"; fi
assert_no_call "alsactl" "C14 removed=false: dry preview makes no alsactl call"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c14-uninstall.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false: uninstall succeeds preserving the current state"
assert_contains "asound record was never removed by install; preserving current state" "$INFO_LOG" "C14 removed=false: preservation is info-logged"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C14 removed=false: current file preserved untouched (not rolled back to S0)"
assert_no_call "alsactl" "C14 removed=false: NO alsactl call (live or persisted)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C14 removed=false: no marker written"; fi
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C14 removed=false: applied state untouched"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C14 removed=false: live snapshot GONE after the suppressed uninstall (no orphan-live leftover)"; fi
assert_eq "0" "$(manifest_count)" "C14 removed=false: record dropped after uninstall"

# C14 stale-marker variant: a pre-existing pending-reapply marker
# must not defeat removed=false suppression on the next run — this
# uninstall drops the record, so a surviving marker would owe an
# alsactl reapply from marker_pre alone on a later run. The suppress
# branch clears the stale marker AND the live snapshot (the dry
# preview only announces both) without any alsactl call or file
# rollback on this run. A second uninstall (record gone, marker and
# live snapshot both absent) then owes nothing: no alsactl, nothing
# applied. Deleting the live snapshot on suppression makes the
# orphan-live reading unambiguous — only a marker-write-failure
# cycle (C20) leaves a live snapshot behind as an owed reapply.
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
printf '%s\n' "pending ALSA reapply since test" "reason: seeded" > "$ALSA_MARKER"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "removed": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=1 uninstall_audio > "$SANDBOX/c14-stale-dry.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false stale marker: dry preview succeeds"
assert_contains "Would remove stale alsactl reapply marker $ALSA_MARKER (record was never removed by install)" "$DRYRUN_LOG" "C14 removed=false stale marker: dry preview announces stale marker removal"
assert_contains "would remove live ALSA snapshot $ALSA_LIVE" "$DRYRUN_LOG" "C14 removed=false stale marker: dry preview announces live snapshot removal"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C14 removed=false stale marker: dry preview leaves the marker in place (no mutation)"; fi
assert_eq "L0" "$(cat "$ALSA_LIVE")" "C14 removed=false stale marker: dry preview leaves the live snapshot untouched (no mutation in dry-run)"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C14 removed=false stale marker: dry preview leaves the file untouched"
assert_no_call "alsactl" "C14 removed=false stale marker: dry preview makes no alsactl call"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c14-stale-uninstall.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false stale marker: uninstall succeeds preserving the current state"
assert_contains "Removed stale alsactl reapply marker $ALSA_MARKER (record was never removed by install)" "$INFO_LOG" "C14 removed=false stale marker: stale marker removal is info-logged"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C14 removed=false stale marker: pre-existing marker GONE after uninstall"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C14 removed=false stale marker: current file preserved untouched"
assert_no_call "alsactl" "C14 removed=false stale marker: NO alsactl call (live or persisted)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C14 removed=false stale marker: applied state untouched"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C14 removed=false stale marker: live snapshot GONE after the suppressed uninstall"; fi
assert_eq "0" "$(manifest_count)" "C14 removed=false stale marker: record dropped after uninstall"
: > "$CALL_LOG"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c14-stale-uninstall2.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false stale marker: second uninstall succeeds"
assert_no_call "alsactl" "C14 removed=false stale marker: second uninstall runs NO alsactl (no orphan-live leftover to apply)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C14 removed=false stale marker: second uninstall applies NOTHING (applied state untouched)"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C14 removed=false stale marker: live snapshot absent on the second uninstall (deleted by the suppressed first uninstall)"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C14 removed=false stale marker: marker absent after the second uninstall"; fi

# C14 sentinel variant: the live-capture-unavailable sentinel is
# cleared on suppression exactly like marker+live (its lifetime
# is the install cycle), and the dry preview announces it
# conditionally (only when it exists, above).
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
printf '%s\n' "pending ALSA reapply since test" "reason: seeded" > "$ALSA_MARKER"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "removed": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=1 uninstall_audio > "$SANDBOX/c14-sentinel-dry.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false sentinel: dry preview succeeds"
assert_contains "would remove live-capture-unavailable record $ALSA_SENTINEL" "$DRYRUN_LOG" "C14 removed=false sentinel: dry preview announces sentinel removal"
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C14 removed=false sentinel: dry preview leaves the sentinel in place (no mutation)"; fi
assert_no_call "alsactl" "C14 removed=false sentinel: dry preview makes no alsactl call"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c14-sentinel-uninstall.out" 2>&1
c14_rc=$?
assert_eq "0" "$c14_rc" "C14 removed=false sentinel: uninstall succeeds preserving the current state"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C14 removed=false sentinel: current file preserved untouched"
assert_no_call "alsactl" "C14 removed=false sentinel: NO alsactl call (live or persisted)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C14 removed=false sentinel: stale marker GONE after uninstall"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C14 removed=false sentinel: live snapshot GONE after uninstall"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C14 removed=false sentinel: sentinel GONE after uninstall (cycle ended)"; fi
assert_eq "0" "$(manifest_count)" "C14 removed=false sentinel: record dropped after uninstall"

reset_sandbox
printf 'CURRENT\n' > "$ASOUND_STATE"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "removed": "false",
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
assert_eq "true true false false" "$(manifest_asound_pre_read "$ASOUND_STATE")" "C14 non-bool removed: pre-read token is the conservative false (suppress), state stays true"

# ---------------------------------------------------------------------------
# C15: malformed baseline is retained until repaired, then the persisted
# marker ensures the original live mixer snapshot is applied on retry.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{"version":"2.0","records":[{"target":"$ASOUND_STATE","component":"audio","was_existing":"yes","backup_path":"$SANDBOX/backups/asound-backup.state"}],"services":[],"groups":[]}
SEED_EOF
assert_eq "corrupt unknown unknown unknown" "$(manifest_asound_pre_read "$ASOUND_STATE")" "C15: malformed baseline detected"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c15-uninstall1.out" 2>&1
c15_rc=$?
assert_eq "1" "$c15_rc" "C15: corrupt record fails uninstall"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C15: current state untouched"
assert_no_call "alsactl" "C15: no reapply while manifest corrupt"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C15: marker retained until repair"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C15: live snapshot retained until repair"; fi
python3 - "$SANDBOX/manifest/install-manifest.json" << 'PYCODE'
import json, sys
p = sys.argv[1]
with open(p) as f: data = json.load(f)
data["records"][0]["was_existing"] = True
with open(p, "w") as f: json.dump(data, f)
PYCODE
DRY_RUN=0 uninstall_audio > "$SANDBOX/c15-uninstall-retry.out" 2>&1
c15_rc=$?
assert_eq "0" "$c15_rc" "C15: repaired manifest retry succeeds"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C15: persisted baseline restored"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C15: live baseline reapplied"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C15: marker cleared after retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C15: live snapshot cleared after retry"; fi

# ---------------------------------------------------------------------------
# Scenario C16 (dry shared preview): a shared attributable record
# must preview the DEFERRAL, not a would-run restore (dry rollback
# does not drop the record, and the real run will only release
# audio's share). The real path is unchanged (see C6/C13).
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio", "power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
assert_eq "true true absent true" "$(manifest_asound_pre_read "$ASOUND_STATE")" "C16 dry shared: pre-read reports the shared token"
DRY_RUN=1 uninstall_audio > "$SANDBOX/c16-dry.out" 2>&1
c16_rc=$?
assert_eq "0" "$c16_rc" "C16 dry shared: dry preview succeeds"
assert_contains "Would defer alsactl restore (shared record; last owner restores)" "$DRYRUN_LOG" "C16 dry shared: preview defers instead of would-run"
if grep -qF -- "Would run alsactl -I -f $ALSA_LIVE restore" "$DRYRUN_LOG"; then fail "C16 dry shared: preview must not would-run the live restore"; else ok; fi
assert_no_call "alsactl" "C16 dry shared: dry preview makes no alsactl call"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C16 dry shared: file untouched by the preview"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C16 dry shared: dry preview writes no marker"; fi
assert_eq "1" "$(manifest_count)" "C16 dry shared: record retained by the preview"

# ---------------------------------------------------------------------------
# Scenario C17 (stub fidelity): a partial alsactl store (partial
# content written to the -f target, then exit 1) must exercise
# production's partial-removal branch: no live file remains, the
# fallback warn prints, and uninstall falls back to the persisted
# snapshot. An empty restore source fails like real alsactl.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE_PARTIAL=1
assert_success snapshot_asound_state
unset ALSACTL_FAIL_STORE_PARTIAL
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C17 partial-store: partial live file removed by production (absent after install)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C17 partial-store: sentinel PRESENT after the partial-store failure (cycle outcome recorded)"; fi
assert_contains "Could not capture live mixer state" "$WARN_LOG" "C17 partial-store: capture failure warned"
assert_contains "uninstall will fall back to the persisted-file snapshot" "$WARN_LOG" "C17 partial-store: persisted fallback is stated"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c17-uninstall.out" 2>&1
c17_rc=$?
assert_eq "0" "$c17_rc" "C17 partial-store: uninstall succeeds via the persisted fallback"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C17 partial-store: applied state is the persisted S0"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C17 partial-store: sentinel gone after the successful persisted reapply"; fi

reset_sandbox
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
: > "$SANDBOX/empty.state"
alsactl -I -f "$SANDBOX/empty.state" restore > "$SANDBOX/c17-empty-restore.out" 2>&1
c17_rc=$?
assert_eq "1" "$c17_rc" "C17 empty-restore: stub restore fails on an empty (0-byte) source like real alsactl"
alsactl -I -f "$SANDBOX/missing.state" restore > "$SANDBOX/c17-missing-restore.out" 2>&1
c17_rc=$?
assert_eq "1" "$c17_rc" "C17 empty-restore: stub restore still fails on a missing source"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C17 empty-restore: nothing applied by the failed restores"; fi

# ---------------------------------------------------------------------------
# Scenario C18 (P3a): removed=false + stale marker + sibling failure.
# The stale marker must be cleared BEFORE rollback: run 1 fails rc=1
# on the missing WP backup (early return, post-rollback suppress
# branch never runs) yet the marker is already GONE and the preserved
# file untouched. After repairing the sibling, run 2 succeeds with NO
# alsactl call (the cleared marker cannot owe a reapply from an
# already-dropped record).
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'DEPLOYED-WP\n' > "$WP_DST/50-avs-chell.conf"
printf '%s\n' "pending ALSA reapply since test" "reason: seeded stale" > "$ALSA_MARKER"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded stale" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "removed": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    },
    {
      "target": "$WP_DST/50-avs-chell.conf",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/wp-backup.conf"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
DRY_RUN=0 uninstall_audio > "$SANDBOX/c18-uninstall1.out" 2>&1
c18_rc=$?
assert_eq "1" "$c18_rc" "C18 sibling-fail: uninstall #1 fails rc=1 on the missing WP backup"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C18 sibling-fail: stale marker GONE after run 1 (cleared before rollback despite the early return)"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C18 sibling-fail: stale sentinel GONE after run 1 (cleared before rollback on suppression, like the marker)"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C18 sibling-fail: preserved current file untouched by run 1"
assert_no_call "alsactl" "C18 sibling-fail: no alsactl call on the deferred run 1"
printf 'WP-ORIGINAL\n' > "$SANDBOX/backups/wp-backup.conf"
: > "$CALL_LOG"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c18-uninstall2.out" 2>&1
c18_rc=$?
assert_eq "0" "$c18_rc" "C18 sibling-fail: retry uninstall #2 succeeds after repairing the WP backup"
assert_eq "WP-ORIGINAL" "$(cat "$WP_DST/50-avs-chell.conf")" "C18 sibling-fail: WP config restored by the retry"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C18 sibling-fail: current file preserved untouched by run 2"
assert_no_call "alsactl" "C18 sibling-fail: NO alsactl call on run 2 (cleared marker owes nothing)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C18 sibling-fail: applied state untouched (no live/persisted reapply)"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C18 sibling-fail: marker absent after run 2"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C18 sibling-fail: sentinel absent after run 2"; fi
assert_eq "0" "$(manifest_count)" "C18 sibling-fail: all records dropped after run 2"

# ---------------------------------------------------------------------------
# Scenario C19 (P3b): live snapshot deletion is gated on the marker
# rm. With the marker rm failing once, run 1 APPLIES the live state
# but keeps BOTH marker and live snapshot (rc=1); the retry applies
# the same live source again (not the persisted file) and then
# clears both.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export SUDO_RM_FAIL="$ALSA_MARKER"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c19-uninstall1.out" 2>&1
c19_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c19_rc" "C19 marker-rm-fail: uninstall #1 fails rc=1 when the marker rm fails"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C19 marker-rm-fail: live state was applied by run 1"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C19 marker-rm-fail: run 1 restore argv is alsactl -I -f <live> restore"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C19 marker-rm-fail: persisted file restored by rollback (alsactl source was live, not persisted)"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C19 marker-rm-fail: marker PRESENT after run 1 (rm failed)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C19 marker-rm-fail: live snapshot KEPT after run 1 (deleted only after a successful marker rm)"; fi
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c19-uninstall2.out" 2>&1
c19_rc=$?
assert_eq "0" "$c19_rc" "C19 marker-rm-fail: retry uninstall #2 succeeds once the marker rm works"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C19 marker-rm-fail: retry reapplies the same live snapshot L0 (not the persisted S0)"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C19 marker-rm-fail: retry restore argv is again alsactl -I -f <live> restore"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C19 marker-rm-fail: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C19 marker-rm-fail: live snapshot gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C19b: sentinel deletion is gated on the marker rm, like
# the live snapshot. Sentinel + bogus live + was_existing=true:
# run 1 applies the PERSISTED S0 (sentinel suppresses the bogus
# live) but the marker rm fails, so marker AND live AND sentinel
# all stay (rc=1); the retry reapplies S0 (still never the bogus
# live) and clears all three.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L1\n' > "$ALSA_LIVE"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export SUDO_RM_FAIL="$ALSA_MARKER"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c19b-uninstall1.out" 2>&1
c19b_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c19b_rc" "C19b sentinel-gate: uninstall #1 fails rc=1 when the marker rm fails"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C19b sentinel-gate: persisted S0 applied by run 1 (never the bogus L1)"
assert_exact_line "-I -f $SANDBOX/backups/asound-backup.state restore" "$SANDBOX/alsactl.log" "C19b sentinel-gate: run 1 restore argv is the persisted file"
assert_no_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C19b sentinel-gate: bogus live snapshot is never the restore source"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C19b sentinel-gate: marker PRESENT after run 1 (rm failed)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C19b sentinel-gate: bogus live snapshot KEPT after run 1 (deleted only after a successful marker rm)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C19b sentinel-gate: sentinel KEPT after run 1 (same marker gate as the live snapshot)"; fi
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c19b-uninstall2.out" 2>&1
c19b_rc=$?
assert_eq "0" "$c19b_rc" "C19b sentinel-gate: retry uninstall #2 succeeds once the marker rm works"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C19b sentinel-gate: retry reapplies the persisted S0 (still never the bogus L1)"
assert_exact_line "-I -f $SANDBOX/backups/asound-backup.state restore" "$SANDBOX/alsactl.log" "C19b sentinel-gate: retry restore argv is again the persisted file"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C19b sentinel-gate: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C19b sentinel-gate: bogus live snapshot gone after the successful retry"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C19b sentinel-gate: sentinel gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C20 (P3c, R3-4a rework): marker-write failure is
# FAIL-CLOSED. Run 1: the marker tee fails — rc=1 at the gate
# BEFORE rollback: no marker, live kept, record intact, persisted
# file not yet restored, no alsactl attempt. Run 2 (tee healthy):
# the intact record rolls back and the live snapshot applies
# rc=0. (The orphan-live retry this scenario used to cover, for
# legacy cycles whose marker was never persisted, is now covered
# by C20b.)
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export SUDO_TEE_FAIL="$ALSA_MARKER" ALSACTL_FAIL_RESTORE=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/c20-uninstall1.out" 2>&1
c20_rc=$?
unset SUDO_TEE_FAIL ALSACTL_FAIL_RESTORE
assert_eq "1" "$c20_rc" "C20 marker-write-fail: uninstall #1 fails rc=1 at the fail-closed gate (marker unpersisted)"
assert_contains "pending reapply could not be persisted" "$WARN_LOG" "C20 marker-write-fail: persistence loss is warned about"
assert_contains "aborting before rollback" "$WARN_LOG" "C20 marker-write-fail: gate aborts before rollback (fail-closed)"
assert_contains "stays intact" "$WARN_LOG" "C20 marker-write-fail: asound record stays intact warning"
assert_contains "verify the original snapshot is a nonempty regular file inside the backup directory" "$WARN_LOG" "C20 marker-write-fail: warning covers an invalid snapshot"
assert_contains "check backup-dir permissions before retrying" "$WARN_LOG" "C20 marker-write-fail: warning covers permissions and retry"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C20 marker-write-fail: marker absent after run 1 (tee failed)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C20 marker-write-fail: live snapshot KEPT after run 1 for the retry"; fi
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C20 marker-write-fail: nothing applied by the gated run 1 (no alsactl attempt)"; fi
assert_no_call "alsactl" "C20 marker-write-fail: NO alsactl call on the gated run 1"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C20 marker-write-fail: gate aborted BEFORE rollback (persisted file not yet restored)"
assert_eq "1" "$(manifest_count)" "C20 marker-write-fail: record intact after run 1 (not consumed by rollback)"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c20-uninstall2.out" 2>&1
c20_rc=$?
assert_eq "0" "$c20_rc" "C20 marker-write-fail: retry uninstall #2 succeeds once tee works (record still intact)"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C20 marker-write-fail: retry applies the live snapshot L0"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C20 marker-write-fail: retry restore argv is alsactl -I -f <live> restore"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C20 marker-write-fail: persisted file restored by the retry rollback"
assert_eq "0" "$(manifest_count)" "C20 marker-write-fail: record dropped by the successful retry"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C20 marker-write-fail: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C20 marker-write-fail: live snapshot gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C20b: orphan-live + fail-closed marker gate (no-manifest
# path). A leftover live snapshot with no manifest at all is owed
# (legacy marker-write-failure cycle), but if the marker tee fails
# the gate aborts BEFORE the no-manifest completion: live kept, no
# alsactl, current state untouched. With tee healthy the orphan
# applies from live and cleans up.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
export STUB_APPLIED_STATE="$STUB_APPLIED"
export SUDO_TEE_FAIL="$ALSA_MARKER"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c20b-uninstall1.out" 2>&1
c20b_rc=$?
unset SUDO_TEE_FAIL
assert_eq "1" "$c20b_rc" "C20b orphan gate: uninstall #1 fails rc=1 at the fail-closed gate (no-manifest path)"
assert_contains "aborting before rollback" "$WARN_LOG" "C20b orphan gate: gate warning present on the no-manifest path"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C20b orphan gate: marker absent after run 1 (tee failed)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C20b orphan gate: live snapshot KEPT after run 1 for the retry"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C20b orphan gate: current state untouched by the gated run 1"
assert_no_call "alsactl" "C20b orphan gate: NO alsactl call on the gated run 1"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C20b orphan gate: nothing applied by run 1"; fi
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c20b-uninstall2.out" 2>&1
c20b_rc=$?
assert_eq "0" "$c20b_rc" "C20b orphan gate: retry uninstall #2 succeeds once tee works"
assert_contains "Treating leftover live ALSA snapshot" "$INFO_LOG" "C20b orphan gate: orphan live snapshot logged as a pending reapply on the retry"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C20b orphan gate: retry applies the orphan live snapshot L0"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C20b orphan gate: retry restore argv is alsactl -I -f <live> restore"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C20b orphan gate: persisted file untouched (live was the source)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C20b orphan gate: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C20b orphan gate: live snapshot gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C21 (R3-3 core): capture-fail -> install mutates ->
# reinstall must NOT recapture the mutated live controls ->
# uninstall applies the persisted S0, never the mutated L1.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE=1
assert_success snapshot_asound_state
unset ALSACTL_FAIL_STORE
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21: no live file after the failed first capture"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C21: sentinel PRESENT after the failed first capture (cycle outcome recorded)"; fi
assert_contains "Could not capture live mixer state" "$WARN_LOG" "C21: first capture failure warned"
assert_contains "later reinstalls will not recapture already-mutated live controls" "$WARN_LOG" "C21: warning records the no-recapture outcome for the cycle"
c21_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
assert_eq "S0" "$(cat "$c21_backup")" "C21: persisted baseline is the pre-install S0"
c21_stores_before="$(grep -c 'store' "$SANDBOX/alsactl.log" || true)"
printf 'L1\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
assert_eq "$c21_stores_before" "$(grep -c 'store' "$SANDBOX/alsactl.log" || true)" "C21: reinstall makes NO new alsactl store attempt (mutated L1 never captured)"
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21: live still absent after the gated reinstall"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C21: sentinel still present after the gated reinstall"; fi
assert_contains "not recapturing mutated live controls" "$WARN_LOG" "C21: reinstall gate refusal is warned about"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c21-uninstall.out" 2>&1
c21_rc=$?
assert_eq "0" "$c21_rc" "C21: uninstall succeeds via the persisted fallback"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C21: applied state is the persisted S0 (never the mutated L1)"
assert_exact_line "-I -f $c21_backup restore" "$SANDBOX/alsactl.log" "C21: restore argv is alsactl -I -f <asound.state> restore"
assert_no_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C21: live snapshot is never the restore source"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C21: persisted file rolled back to S0"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C21: marker gone after the successful reapply"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C21: sentinel gone after the successful reapply (cycle ended)"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21: no live snapshot left behind"; fi
assert_eq "0" "$(manifest_count)" "C21: record dropped after uninstall"

# ---------------------------------------------------------------------------
# Scenario C21b: partial-store variant of C21 — the first capture
# writes partial content then fails; production removes the
# partial live file and records the sentinel, and the reinstall
# gate applies (mutated L1 never captured, S0 applied).
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE_PARTIAL=1
assert_success snapshot_asound_state
unset ALSACTL_FAIL_STORE_PARTIAL
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21b partial: partial live file removed after the failed store"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C21b partial: sentinel PRESENT after the partial-store failure"; fi
printf 'L1\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21b partial: mutated L1 not captured on reinstall"; fi
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
: > "$SANDBOX/alsactl.log"
expected_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c21b-uninstall.out" 2>&1
c21b_rc=$?
assert_eq "0" "$c21b_rc" "C21b partial: uninstall succeeds via the persisted fallback"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C21b partial: applied state is the persisted S0 (never L1)"
assert_exact_line "-I -f $expected_backup restore" "$SANDBOX/alsactl.log" "C21b partial: restore argv is alsactl -I -f <asound.state> restore"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C21b partial: sentinel gone after uninstall"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C21b partial: marker gone after uninstall"; fi

# ---------------------------------------------------------------------------
# Scenario C21c: aborted-install conservatism. The first install
# aborted before any mixer mutation (simulated: live still
# original L0), but there is no durable proof the mixer was
# untouched, so the reinstall still refuses to recapture
# (accepted limitation). Uninstall ends the cycle via the
# persisted fallback; a fresh install then recaptures cleanly.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE=1
assert_success snapshot_asound_state
unset ALSACTL_FAIL_STORE
assert_success snapshot_asound_state
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21c aborted: live still absent after the second snapshot (deliberately conservative, no recapture)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C21c aborted: sentinel present (conservative cycle outcome)"; fi
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c21c-uninstall.out" 2>&1
c21c_rc=$?
assert_eq "0" "$c21c_rc" "C21c aborted: uninstall succeeds via the persisted fallback"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C21c aborted: applied state is the persisted S0"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C21c aborted: sentinel gone after uninstall (cycle ended)"; fi
printf 'L2\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
assert_eq "L2" "$(cat "$ALSA_LIVE")" "C21c aborted: fresh install after uninstall recaptures live L2 cleanly"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C21c aborted: no sentinel after the fresh successful capture"; fi

# ---------------------------------------------------------------------------
# Scenario C21d: bogus live present. Same cycle as C21, but a
# promoted mutated live file exists at uninstall: the sentinel
# suppresses live preference (not just absence-of-file), S0
# applies, and the bogus live file is deleted by cycle cleanup.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$ASOUND_STATE"
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE=1
assert_success snapshot_asound_state
unset ALSACTL_FAIL_STORE
printf 'L1\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
printf 'L1\n' > "$ALSA_LIVE"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
: > "$SANDBOX/alsactl.log"
expected_backup="$(manifest_field "$ASOUND_STATE" backup_path)"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c21d-uninstall.out" 2>&1
c21d_rc=$?
assert_eq "0" "$c21d_rc" "C21d bogus-live: uninstall succeeds via the persisted fallback despite a bogus live file"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C21d bogus-live: applied state is S0 (never the bogus L1)"
assert_exact_line "-I -f $expected_backup restore" "$SANDBOX/alsactl.log" "C21d bogus-live: restore argv is the persisted file"
assert_no_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C21d bogus-live: bogus live snapshot is never the restore source"
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C21d bogus-live: bogus live snapshot deleted by the cycle cleanup"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C21d bogus-live: sentinel gone after uninstall"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C21d bogus-live: marker gone after uninstall"; fi

# ---------------------------------------------------------------------------
# Scenario C22: S0-absent arm. No persisted baseline existed, the
# original live capture failed, and the reinstall gate blocks
# promoting mutated controls: uninstall reports the unavailable
# baseline explicitly, runs NO alsactl restore, invents nothing.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
export ALSACTL_FAIL_STORE=1
assert_success snapshot_asound_state
unset ALSACTL_FAIL_STORE
assert_eq "False" "$(manifest_field "$ASOUND_STATE" was_existing)" "C22 S0-absent: record shows was_existing=false (no persisted baseline)"
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C22 S0-absent: sentinel PRESENT after the failed capture"; fi
printf 'L1\n' > "$STUB_LIVE"
assert_success snapshot_asound_state
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C22 S0-absent: mutated L1 not captured on reinstall"; fi
printf 'CREATED-BY-INSTALL\n' > "$ASOUND_STATE"
DRY_RUN=1 uninstall_audio > "$SANDBOX/c22-dry.out" 2>&1
c22_rc=$?
assert_eq "0" "$c22_rc" "C22 S0-absent: dry preview succeeds"
assert_contains "no persisted asound.state baseline exists to reapply" "$DRYRUN_LOG" "C22 S0-absent: dry preview names the unavailable baseline"
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C22 S0-absent: dry preview leaves the sentinel in place"; fi
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c22-uninstall.out" 2>&1
c22_rc=$?
assert_eq "0" "$c22_rc" "C22 S0-absent: uninstall succeeds reporting the unavailable baseline"
assert_no_call "alsactl" "C22 S0-absent: NO alsactl call (no invented reload)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C22 S0-absent: nothing applied"; fi
if [ ! -e "$ASOUND_STATE" ]; then ok; else fail "C22 S0-absent: alsactl-created file removed by rollback (was_existing=false)"; fi
assert_contains "no persisted asound.state baseline" "$WARN_LOG" "C22 S0-absent: unavailable-baseline warning is explicit"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C22 S0-absent: sentinel gone after uninstall"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C22 S0-absent: no marker left behind"; fi
assert_eq "0" "$(manifest_count)" "C22 S0-absent: record dropped after uninstall"

# ---------------------------------------------------------------------------
# Scenario C22b: stale sentinel at install. A sentinel (+ bogus
# live, or sentinel alone) with no attributable record and no
# marker is a leftover from a completed cycle: warn, remove,
# recapture fresh.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S1\n' > "$ASOUND_STATE"
printf 'LSTALE\n' > "$ALSA_LIVE"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
printf 'L2\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
assert_eq "L2" "$(cat "$ALSA_LIVE")" "C22b stale-sentinel: bogus stale live recaptured as L2 (not kept)"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C22b stale-sentinel: stale sentinel removed at the fresh install"; fi
assert_contains "Stale ALSA live snapshot" "$WARN_LOG" "C22b stale-sentinel: stale leftover removal is warned about"

reset_sandbox
printf 'S1\n' > "$ASOUND_STATE"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
printf 'L2\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
assert_eq "L2" "$(cat "$ALSA_LIVE")" "C22b stale-sentinel-only: fresh capture succeeds (sentinel alone is stale, not evidence)"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C22b stale-sentinel-only: stale sentinel removed"; fi

# ---------------------------------------------------------------------------
# Scenario C22c: sentinel-only leftover at uninstall (no manifest,
# no marker, bogus live present): no alsactl (the sentinel alone
# proves no owed reapply; orphan-live suppressed), current state
# untouched, stale sentinel + bogus live removed.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L1\n' > "$ALSA_LIVE"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c22c-uninstall.out" 2>&1
c22c_rc=$?
assert_eq "0" "$c22c_rc" "C22c sentinel-only: uninstall succeeds cleaning the stale leftover"
assert_no_call "alsactl" "C22c sentinel-only: NO alsactl call (sentinel alone owes no reapply; orphan-live suppressed)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C22c sentinel-only: nothing applied (bogus live never applied)"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C22c sentinel-only: current state untouched"
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C22c sentinel-only: stale sentinel removed"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C22c sentinel-only: bogus live snapshot removed"; fi

# ---------------------------------------------------------------------------
# Scenario C23 (R3-4a required shape): persisted-only (no live,
# sentinel present) + marker-write failure + sibling failure.
# Run 1: tee fails -> gate aborts rc=1 BEFORE rollback: record
# intact, nothing restored, no alsactl. Run 2: marker writes, the
# WP sibling still fails -> asound restored+dropped, marker (with
# attributable persisted content) + sentinel kept, no alsactl.
# Run 3: sibling repaired -> S0 applied, marker+sentinel gone.
# ---------------------------------------------------------------------------
reset_sandbox
seed_asound_and_wp
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
export SUDO_TEE_FAIL="$ALSA_MARKER"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c23-uninstall1.out" 2>&1
c23_rc=$?
unset SUDO_TEE_FAIL
assert_eq "1" "$c23_rc" "C23 gate: uninstall #1 fails rc=1 at the fail-closed marker gate"
assert_contains "could not be persisted" "$WARN_LOG" "C23 gate: persistence failure warned about"
assert_contains "aborting before rollback" "$WARN_LOG" "C23 gate: gate aborts before rollback"
assert_contains "stays intact" "$WARN_LOG" "C23 gate: record stays intact warning"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C23 gate: marker absent after run 1 (tee failed)"; fi
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C23 gate: gate aborted BEFORE rollback (asound file untouched)"
assert_eq "2" "$(manifest_count)" "C23 gate: both records intact after run 1 (rollback not consumed)"
assert_eq "DEPLOYED-WP" "$(cat "$WP_DST/50-avs-chell.conf")" "C23 gate: WP sibling untouched by run 1"
assert_no_call "alsactl" "C23 gate: NO alsactl call on the gated run 1"
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C23 gate: sentinel retained after run 1"; fi
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c23-uninstall2.out" 2>&1
c23_rc=$?
assert_eq "1" "$c23_rc" "C23 gate: uninstall #2 fails rc=1 on the missing WP backup (marker now persisted)"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C23 gate: asound file restored by run 2 despite the sibling failure"
assert_eq "1" "$(manifest_count)" "C23 gate: only the WP record remains after run 2"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C23 gate: marker PRESENT after run 2 (journal persisted before rollback)"; fi
assert_contains "source_kind: persisted" "$ALSA_MARKER" "C23 gate: marker content records the persisted source"
assert_contains "live_capture: unavailable" "$ALSA_MARKER" "C23 gate: marker content records the unavailable live capture"
assert_contains "was_existing: true" "$ALSA_MARKER" "C23 gate: marker content records was_existing=true"
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C23 gate: sentinel retained after run 2 (deferred cycle)"; fi
assert_no_call "alsactl" "C23 gate: NO alsactl call on the deferred run 2"
printf 'WP-ORIGINAL\n' > "$SANDBOX/backups/wp-backup.conf"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c23-uninstall3.out" 2>&1
c23_rc=$?
assert_eq "0" "$c23_rc" "C23 gate: uninstall #3 succeeds after repairing the WP backup"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C23 gate: run 3 applies the persisted S0 (never a live snapshot)"
assert_exact_line "-I -f $SANDBOX/backups/asound-backup.state restore" "$SANDBOX/alsactl.log" "C23 gate: run 3 restore argv is alsactl -I -f <asound.state> restore"
assert_eq "WP-ORIGINAL" "$(cat "$WP_DST/50-avs-chell.conf")" "C23 gate: WP config restored by run 3"
assert_eq "0" "$(manifest_count)" "C23 gate: all records dropped after run 3"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C23 gate: marker gone after the successful run 3"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C23 gate: sentinel gone after the successful run 3 (cycle ended)"; fi

# ---------------------------------------------------------------------------
# Scenario C23b: same gate without a sentinel (legacy
# persisted-only cycle): the fail-closed gate is independent of
# the sentinel — the persisted obligation alone must abort
# before rollback.
# ---------------------------------------------------------------------------
reset_sandbox
seed_asound_and_wp
export STUB_APPLIED_STATE="$STUB_APPLIED"
export SUDO_TEE_FAIL="$ALSA_MARKER"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c23b-uninstall1.out" 2>&1
c23b_rc=$?
unset SUDO_TEE_FAIL
assert_eq "1" "$c23b_rc" "C23b gate-no-sentinel: uninstall #1 fails rc=1 at the fail-closed gate"
assert_eq "MUTATED-STATE" "$(cat "$ASOUND_STATE")" "C23b gate-no-sentinel: gate aborted BEFORE rollback"
assert_eq "2" "$(manifest_count)" "C23b gate-no-sentinel: both records intact after run 1"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C23b gate-no-sentinel: marker absent after run 1 (tee failed)"; fi
DRY_RUN=0 uninstall_audio > "$SANDBOX/c23b-uninstall2.out" 2>&1
c23b_rc=$?
assert_eq "1" "$c23b_rc" "C23b gate-no-sentinel: uninstall #2 fails rc=1 on the missing WP backup"
assert_eq "S0" "$(cat "$ASOUND_STATE")" "C23b gate-no-sentinel: asound file restored by run 2"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C23b gate-no-sentinel: marker PRESENT after run 2"; fi
printf 'WP-ORIGINAL\n' > "$SANDBOX/backups/wp-backup.conf"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c23b-uninstall3.out" 2>&1
c23b_rc=$?
assert_eq "0" "$c23b_rc" "C23b gate-no-sentinel: uninstall #3 succeeds after repairing the WP backup"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C23b gate-no-sentinel: run 3 applies the persisted S0"
assert_exact_line "-I -f $SANDBOX/backups/asound-backup.state restore" "$SANDBOX/alsactl.log" "C23b gate-no-sentinel: run 3 restore argv is the persisted file"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C23b gate-no-sentinel: marker gone after run 3"; fi

# ---------------------------------------------------------------------------
# Scenario C24b1 (R3-4b): corrupt pre-read caused ONLY by an
# unrelated malformed sibling (no audio record, no live, no
# sentinel): NO marker, NO alsactl, mixer untouched, rc=1 with
# repair-and-retry guidance. After repairing the sibling, the
# retry still runs no alsactl and succeeds rc=0.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'POWER-CONF\n' > "$SANDBOX/etc/power.conf"
printf 'POWER-CONF\n' > "$SANDBOX/backups/power-backup.conf"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$SANDBOX/etc/power.conf",
      "component": "power",
      "components": ["power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/power-backup.conf",
      "user": "BAD USER"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
assert_eq "corrupt unknown unknown unknown" "$(manifest_asound_pre_read "$ASOUND_STATE")" "C24b1 corrupt-no-evidence: sibling malformation makes the strict pre-read corrupt"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c24b1-uninstall1.out" 2>&1
c24b1_rc=$?
assert_eq "1" "$c24b1_rc" "C24b1 corrupt-no-evidence: uninstall #1 fails rc=1 honestly (ownership unprovable)"
assert_contains "Cannot determine ALSA ownership" "$WARN_LOG" "C24b1 corrupt-no-evidence: uncertain-ownership warning present"
assert_contains "mixer untouched" "$WARN_LOG" "C24b1 corrupt-no-evidence: mixer-untouched guidance present"
assert_contains "repair the install manifest" "$WARN_LOG" "C24b1 corrupt-no-evidence: repair-and-retry guidance present"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C24b1 corrupt-no-evidence: NO marker written without attributable evidence"; fi
assert_no_call "alsactl" "C24b1 corrupt-no-evidence: NO alsactl call"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C24b1 corrupt-no-evidence: nothing applied"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C24b1 corrupt-no-evidence: asound.state untouched"
assert_eq "1" "$(manifest_count)" "C24b1 corrupt-no-evidence: malformed sibling record kept by rollback"
# Repair the sibling (same record, valid user-less form) and retry.
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$SANDBOX/etc/power.conf",
      "component": "power",
      "components": ["power"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/power-backup.conf"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
: > "$CALL_LOG"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c24b1-uninstall2.out" 2>&1
c24b1_rc=$?
assert_eq "0" "$c24b1_rc" "C24b1 corrupt-no-evidence: retry succeeds rc=0 after repair"
assert_no_call "alsactl" "C24b1 corrupt-no-evidence: retry runs NO alsactl (nothing owed; unsaved tweaks preserved)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C24b1 corrupt-no-evidence: retry applies nothing"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C24b1 corrupt-no-evidence: asound.state still untouched after retry"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C24b1 corrupt-no-evidence: still no marker after retry"; fi

# ---------------------------------------------------------------------------
# Scenario C24b2: structural corruption (unparsable manifest), no
# evidence artifacts: dry previews rc=0 with skip wording; the
# real run fails rc=1 in rollback before modifying anything — no
# marker, no alsactl, manifest byte-identical. After repair to a
# valid empty manifest the retry succeeds rc=0 still alsactl-free.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/c24-garbage.copy"
export STUB_APPLIED_STATE="$STUB_APPLIED"
DRY_RUN=1 uninstall_audio > "$SANDBOX/c24b2-dry.out" 2>&1
c24b2_rc=$?
assert_eq "0" "$c24b2_rc" "C24b2 structural: dry preview succeeds rc=0 (uncertain previews warn only)"
assert_contains "Cannot determine ALSA ownership" "$WARN_LOG" "C24b2 structural: dry preview warns ownership cannot be determined"
assert_contains "Would skip alsactl restore (asound.state record status unreadable (corrupt manifest?))" "$DRYRUN_LOG" "C24b2 structural: dry preview announces the alsactl skip"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C24b2 structural: dry preview writes no marker"; fi
assert_file_cmp "$SANDBOX/c24-garbage.copy" "$SANDBOX/manifest/install-manifest.json" "C24b2 structural: dry preview leaves the garbage manifest byte-identical"
assert_no_call "alsactl" "C24b2 structural: dry preview makes no alsactl call"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c24b2-uninstall1.out" 2>&1
c24b2_rc=$?
assert_eq "1" "$c24b2_rc" "C24b2 structural: uninstall #1 fails rc=1 (rollback refuses the structural corruption)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C24b2 structural: NO marker written without evidence"; fi
assert_no_call "alsactl" "C24b2 structural: NO alsactl call"
assert_file_cmp "$SANDBOX/c24-garbage.copy" "$SANDBOX/manifest/install-manifest.json" "C24b2 structural: garbage manifest byte-identical after run 1 (rollback modified nothing)"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C24b2 structural: asound.state untouched"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C24b2 structural: nothing applied"; fi
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
SEED_EOF
: > "$CALL_LOG"
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c24b2-uninstall2.out" 2>&1
c24b2_rc=$?
assert_eq "0" "$c24b2_rc" "C24b2 structural: retry succeeds rc=0 after repair to a valid empty manifest"
assert_no_call "alsactl" "C24b2 structural: retry runs NO alsactl (nothing owed)"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C24b2 structural: still no marker after retry"; fi
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C24b2 structural: asound.state untouched by retry"

# ---------------------------------------------------------------------------
# Scenario C24c: corrupt + live evidence. Structural garbage but
# a usable live snapshot (no sentinel) is attributable proof of
# an audio cycle: the marker IS written (live source), rollback
# fails pre-modification keeping it; after repair the marker
# completes from live rc=0.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
printf 'GARBAGE NOT JSON\n' > "$SANDBOX/manifest/install-manifest.json"
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/c24c-garbage.copy"
export STUB_APPLIED_STATE="$STUB_APPLIED"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c24c-uninstall1.out" 2>&1
c24c_rc=$?
assert_eq "1" "$c24c_rc" "C24c corrupt+live: uninstall #1 fails rc=1 (structural rollback refusal, marker kept)"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C24c corrupt+live: marker PRESENT (live snapshot is attributable evidence)"; fi
assert_contains "source_kind: live" "$ALSA_MARKER" "C24c corrupt+live: marker content records the live source"
assert_contains "live_capture: captured" "$ALSA_MARKER" "C24c corrupt+live: marker content records the captured live state"
assert_no_call "alsactl" "C24c corrupt+live: NO alsactl call on run 1"
assert_file_cmp "$SANDBOX/c24c-garbage.copy" "$SANDBOX/manifest/install-manifest.json" "C24c corrupt+live: garbage manifest byte-identical after run 1"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C24c corrupt+live: asound.state untouched by run 1"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C24c corrupt+live: nothing applied by run 1"; fi
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
SEED_EOF
: > "$SANDBOX/alsactl.log"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c24c-uninstall2.out" 2>&1
c24c_rc=$?
assert_eq "0" "$c24c_rc" "C24c corrupt+live: retry succeeds rc=0 after repair (marker completes)"
assert_eq "L0" "$(cat "$STUB_APPLIED")" "C24c corrupt+live: retry applies the live snapshot L0"
assert_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C24c corrupt+live: retry restore argv is alsactl -I -f <live> restore"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C24c corrupt+live: marker gone after the successful retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C24c corrupt+live: live snapshot gone after the successful retry"; fi

# ---------------------------------------------------------------------------
# Scenario C25: suppression-clear gate. removed=false + stale
# marker/live/sentinel, with all rms failing (SUDO_RM_FAIL=1):
# the pre-clear failures abort BEFORE rollback (record intact,
# artifacts retained, no alsactl). With rms healthy the retry
# preserves the current state and clears all three artifacts.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'CURRENT\n' > "$ASOUND_STATE"
printf 'L0\n' > "$ALSA_LIVE"
printf '%s\n' "pending ALSA reapply since test" "reason: seeded" > "$ALSA_MARKER"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "removed": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export SUDO_RM_FAIL=1
DRY_RUN=0 uninstall_audio > "$SANDBOX/c25-uninstall1.out" 2>&1
c25_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c25_rc" "C25 suppression-gate: uninstall #1 fails rc=1 at the fail-closed clear gate"
assert_contains "aborting before rollback" "$WARN_LOG" "C25 suppression-gate: gate aborts before rollback"
assert_contains "stays intact" "$WARN_LOG" "C25 suppression-gate: asound record stays intact warning"
assert_eq "1" "$(manifest_count)" "C25 suppression-gate: record intact after run 1 (rollback not consumed)"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C25 suppression-gate: preserved current file untouched by run 1"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C25 suppression-gate: stale marker retained after run 1 (rm failed)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C25 suppression-gate: live snapshot retained after run 1 (rm failed)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C25 suppression-gate: sentinel retained after run 1 (rm failed)"; fi
assert_no_call "alsactl" "C25 suppression-gate: NO alsactl call on run 1"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c25-uninstall2.out" 2>&1
c25_rc=$?
assert_eq "0" "$c25_rc" "C25 suppression-gate: retry succeeds once rms work"
assert_eq "CURRENT" "$(cat "$ASOUND_STATE")" "C25 suppression-gate: current file preserved untouched by retry"
assert_no_call "alsactl" "C25 suppression-gate: NO alsactl call on retry"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C25 suppression-gate: applied state untouched (no reapply on suppression)"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C25 suppression-gate: stale marker gone after retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C25 suppression-gate: live snapshot gone after retry"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C25 suppression-gate: sentinel gone after retry"; fi
assert_eq "0" "$(manifest_count)" "C25 suppression-gate: record dropped after the successful retry"

# ---------------------------------------------------------------------------
# Scenario C26a: stale-marker cleanup with a bogus live snapshot.
# Marker + sentinel + bogus live, no manifest, ASOUND absent: the
# stale-marker branch must checked-remove the bogus live snapshot
# too (not just marker+sentinel), otherwise the next run reads it
# as an owed orphan-live reapply and applies it. Run 1 (after a
# dry preview that deletes nothing) removes all three with no
# alsactl; run 2 applies nothing.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'BOGUS-L1\n' > "$ALSA_LIVE"
assert_success alsa_write_reapply_marker seeded none false unavailable ""
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
DRY_RUN=1 uninstall_audio > "$SANDBOX/c26a-dry.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26a stale-marker: dry preview succeeds"
assert_contains "would remove live ALSA snapshot $ALSA_LIVE" "$DRYRUN_LOG" "C26a stale-marker: dry preview announces the bogus live removal"
assert_contains "would remove live-capture-unavailable record $ALSA_SENTINEL" "$DRYRUN_LOG" "C26a stale-marker: dry preview announces the sentinel removal"
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C26a stale-marker: dry preview leaves the marker in place"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C26a stale-marker: dry preview leaves the bogus live snapshot in place"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C26a stale-marker: dry preview leaves the sentinel in place"; fi
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26a-uninstall1.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26a stale-marker: uninstall #1 succeeds"
assert_no_call "alsactl" "C26a stale-marker: NO alsactl call (nothing was owed)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26a stale-marker: nothing applied by run 1 (bogus live never applied)"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C26a stale-marker: marker gone after run 1"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C26a stale-marker: bogus live snapshot gone after run 1 (deleted in the stale-marker branch)"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C26a stale-marker: sentinel gone after run 1"; fi
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26a-uninstall2.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26a stale-marker: uninstall #2 succeeds as a no-op"
assert_no_call "alsactl" "C26a stale-marker: NO alsactl call on run 2 (bogus live does not resurrect as orphan-live)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26a stale-marker: nothing applied by run 2"; fi

# ---------------------------------------------------------------------------
# Scenario C26b: same shape, but the marker rm fails once
# (selective SUDO_RM_FAIL on the marker). Run 1 rc=1: the live
# rm still succeeds (bogus gone) but the sentinel is RETAINED
# (gated on the marker removal too), so no later run can apply
# the bogus snapshot. The retry cleans up all three.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'BOGUS-L1\n' > "$ALSA_LIVE"
assert_success alsa_write_reapply_marker seeded none false unavailable ""
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
export SUDO_RM_FAIL="$ALSA_MARKER"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26b-uninstall1.out" 2>&1
c26_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c26_rc" "C26b marker-rm-fail: uninstall #1 fails rc=1 when the marker rm fails"
assert_no_call "alsactl" "C26b marker-rm-fail: NO alsactl call on run 1"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26b marker-rm-fail: nothing applied by run 1"; fi
if [ -e "$ALSA_MARKER" ]; then ok; else fail "C26b marker-rm-fail: marker PRESENT after run 1 (rm failed)"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C26b marker-rm-fail: bogus live snapshot gone after run 1 (live rm is not gated on the marker)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C26b marker-rm-fail: sentinel RETAINED after run 1 (gated on the marker rm)"; fi
assert_contains "Keeping live-capture-unavailable record $ALSA_SENTINEL" "$WARN_LOG" "C26b marker-rm-fail: sentinel retention is warned about"
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26b-uninstall2.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26b marker-rm-fail: retry succeeds once the marker rm works"
assert_no_call "alsactl" "C26b marker-rm-fail: NO alsactl call on the retry (bogus live never applied)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26b marker-rm-fail: nothing applied by the retry"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C26b marker-rm-fail: marker gone after the retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C26b marker-rm-fail: bogus live snapshot gone after the retry"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C26b marker-rm-fail: sentinel gone after the retry"; fi

# ---------------------------------------------------------------------------
# Scenario C26c: same no-manifest shape, but the LIVE rm fails
# once (selective SUDO_RM_FAIL on the live path). Run 1 rc=1:
# marker gone, bogus live retained, sentinel RETAINED (gated on
# the verified live removal). The retry re-enters via the
# sentinel-only branch and cleans up all without alsactl.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'BOGUS-L1\n' > "$ALSA_LIVE"
assert_success alsa_write_reapply_marker seeded none false unavailable ""
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
export SUDO_RM_FAIL="$ALSA_LIVE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26c-uninstall1.out" 2>&1
c26_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c26_rc" "C26c live-rm-fail: uninstall #1 fails rc=1 when the live rm fails"
assert_no_call "alsactl" "C26c live-rm-fail: NO alsactl call on run 1"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26c live-rm-fail: nothing applied by run 1"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C26c live-rm-fail: marker gone after run 1 (marker rm succeeded)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C26c live-rm-fail: bogus live snapshot PRESENT after run 1 (rm failed)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C26c live-rm-fail: sentinel RETAINED after run 1 (gated on the live removal)"; fi
assert_contains "Keeping live-capture-unavailable record $ALSA_SENTINEL" "$WARN_LOG" "C26c live-rm-fail: sentinel retention is warned about"
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26c-uninstall2.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26c live-rm-fail: retry succeeds via the sentinel-only branch"
assert_no_call "alsactl" "C26c live-rm-fail: NO alsactl call on the retry (bogus live never applied)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26c live-rm-fail: nothing applied by the retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C26c live-rm-fail: bogus live snapshot gone after the retry"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C26c live-rm-fail: sentinel gone after the retry"; fi

# ---------------------------------------------------------------------------
# Scenario C26d: live-rm-fail at the unavailable-baseline branch
# (manifest path, was_existing=false, sentinel + bogus live).
# Run 1 rc=1: rollback drops the record and removes the created
# file, the live rm fails, and the sentinel is RETAINED. The
# retry cleans up without ever applying the bogus live file.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'CREATED-BY-INSTALL\n' > "$ASOUND_STATE"
printf 'BOGUS-L1\n' > "$ALSA_LIVE"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": false,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": ""
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export SUDO_RM_FAIL="$ALSA_LIVE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26d-uninstall1.out" 2>&1
c26_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c26_rc" "C26d unavailable-live-rm-fail: uninstall #1 fails rc=1 when the live rm fails"
assert_no_call "alsactl" "C26d unavailable-live-rm-fail: NO alsactl call on run 1 (no invented reload)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26d unavailable-live-rm-fail: nothing applied by run 1"; fi
if [ ! -e "$ASOUND_STATE" ]; then ok; else fail "C26d unavailable-live-rm-fail: alsactl-created file removed by rollback on run 1"; fi
assert_eq "0" "$(manifest_count)" "C26d unavailable-live-rm-fail: record dropped by run 1"
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C26d unavailable-live-rm-fail: bogus live snapshot PRESENT after run 1 (rm failed)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C26d unavailable-live-rm-fail: sentinel RETAINED after run 1 (gated on the live removal)"; fi
assert_contains "Keeping live-capture-unavailable record $ALSA_SENTINEL" "$WARN_LOG" "C26d unavailable-live-rm-fail: sentinel retention is warned about"
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26d-uninstall2.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26d unavailable-live-rm-fail: retry succeeds"
assert_no_call "alsactl" "C26d unavailable-live-rm-fail: NO alsactl call on the retry (bogus live never applied)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26d unavailable-live-rm-fail: nothing applied by the retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C26d unavailable-live-rm-fail: bogus live snapshot gone after the retry"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C26d unavailable-live-rm-fail: sentinel gone after the retry"; fi

# ---------------------------------------------------------------------------
# Scenario C26e: live-rm-fail inside alsa_reapply_from_file
# (C19b shape): sentinel + bogus live + was_existing=true, run 1
# applies the persisted S0 and removes the marker, but the live
# rm fails — the sentinel must be RETAINED with the bogus live
# file (previously deleted unconditionally), rc=1. The retry
# cleans up without applying the bogus live file.
# ---------------------------------------------------------------------------
reset_sandbox
printf 'S0\n' > "$SANDBOX/backups/asound-backup.state"
printf 'MUTATED-STATE\n' > "$ASOUND_STATE"
printf 'BOGUS-L1\n' > "$ALSA_LIVE"
printf '%s\n' "live ALSA capture unavailable since test" "reason: seeded" > "$ALSA_SENTINEL"
export STUB_APPLIED_STATE="$STUB_APPLIED"
cat > "$SANDBOX/manifest/install-manifest.json" << SEED_EOF
{
  "version": "2.0",
  "records": [
    {
      "target": "$ASOUND_STATE",
      "component": "audio",
      "components": ["audio"],
      "was_existing": true,
      "installed_at": "2026-01-01 00:00:00",
      "backup_path": "$SANDBOX/backups/asound-backup.state"
    }
  ],
  "services": [],
  "groups": []
}
SEED_EOF
export SUDO_RM_FAIL="$ALSA_LIVE"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26e-uninstall1.out" 2>&1
c26_rc=$?
unset SUDO_RM_FAIL
assert_eq "1" "$c26_rc" "C26e reapply-live-rm-fail: uninstall #1 fails rc=1 when the live rm fails"
assert_eq "S0" "$(cat "$STUB_APPLIED")" "C26e reapply-live-rm-fail: persisted S0 applied by run 1 (never the bogus L1)"
assert_exact_line "-I -f $SANDBOX/backups/asound-backup.state restore" "$SANDBOX/alsactl.log" "C26e reapply-live-rm-fail: run 1 restore argv is the persisted file"
assert_no_exact_line "-I -f $ALSA_LIVE restore" "$SANDBOX/alsactl.log" "C26e reapply-live-rm-fail: bogus live snapshot is never the restore source"
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C26e reapply-live-rm-fail: marker gone after run 1 (marker rm succeeded)"; fi
if [ -e "$ALSA_LIVE" ]; then ok; else fail "C26e reapply-live-rm-fail: bogus live snapshot PRESENT after run 1 (rm failed)"; fi
if [ -e "$ALSA_SENTINEL" ]; then ok; else fail "C26e reapply-live-rm-fail: sentinel RETAINED after run 1 (gated on the verified live removal)"; fi
assert_contains "keeping the live-capture-unavailable record $ALSA_SENTINEL" "$WARN_LOG" "C26e reapply-live-rm-fail: sentinel retention is warned about"
rm -f "$STUB_APPLIED"
: > "$SANDBOX/alsactl.log"
: > "$CALL_LOG"
DRY_RUN=0 uninstall_audio > "$SANDBOX/c26e-uninstall2.out" 2>&1
c26_rc=$?
assert_eq "0" "$c26_rc" "C26e reapply-live-rm-fail: retry succeeds once the live rm works"
assert_no_call "alsactl" "C26e reapply-live-rm-fail: NO alsactl call on the retry (bogus live never applied)"
if [ ! -e "$STUB_APPLIED" ]; then ok; else fail "C26e reapply-live-rm-fail: nothing applied by the retry"; fi
if [ ! -e "$ALSA_MARKER" ]; then ok; else fail "C26e reapply-live-rm-fail: marker gone after the retry"; fi
if [ ! -e "$ALSA_LIVE" ]; then ok; else fail "C26e reapply-live-rm-fail: bogus live snapshot gone after the retry"; fi
if [ ! -e "$ALSA_SENTINEL" ]; then ok; else fail "C26e reapply-live-rm-fail: sentinel gone after the retry"; fi

# ---------------------------------------------------------------------------

# R4 regression cases
reset_sandbox
printf 'configured\nalsa_output.saved\n' > "$SIDECAR"
if [ "$(id -u)" != 0 ]; then
    chmod 000 "$SIDECAR"
    parse_wpctl_sidecar "$SIDECAR"
    assert_eq unreadable "$WPCTL_SIDECAR_STATE" "R4 read permission failure"
    if restore_wpctl_default; then fail "R4 unreadable restore"; else ok; fi
    if snapshot_wpctl_default configured alsa_output.mutated alice; then fail "R4 unreadable reinstall"; else ok; fi
    chmod 0644 "$SIDECAR"
    assert_exact_line alsa_output.saved "$SIDECAR" "R4 unreadable baseline survives"
fi
(
    cat() {
        printf 'unset\n\n'
        return 1
    }
    parse_wpctl_sidecar "$SIDECAR"
    [ "$WPCTL_SIDECAR_STATE" = unreadable ]
)
assert_eq 0 "$?" "R4 partial read cannot become unset"
printf 'unset\n' > "$SIDECAR"
if snapshot_wpctl_default unset "" alice; then fail "R4 truncated baseline replaced"; else ok; fi

reset_sandbox
printf 'configured\nalsa_output.offline\n' > "$SIDECAR"
seed_wpctl_configured_state "1000" "alsa_output.offline" "" ""
assert_success restore_wpctl_default
assert_no_call "status -n" "R4 matching offline configured sink needs no live node"
assert_no_call "set-default" "R4 matching offline sink needs no mutation"
assert_success test ! -e "$SIDECAR"

reset_sandbox
printf 'configured\nalsa_output.saved\n' > "$SIDECAR"
write_wpctl_default_fixtures 63 alsa_output.saved OldSink
seed_wpctl_configured_state "1000" "alsa_output.current" "" ""
(
    wpctl_set_default_for_user() { return 0; }
    restore_wpctl_default
)
assert_eq 1 "$?" "R4 set reports success without changing Settings"
assert_success test -e "$SIDECAR"
SUDO_RM_FAIL="$SIDECAR" restore_wpctl_default
assert_eq 1 "$?" "R4 successful restore with cleanup failure"
assert_eq alsa_output.saved "$(wpctl_stub_configured 1000 Audio/Sink)" "R4 saved policy applied"
: > "$SANDBOX/wpctl-status-n.txt"
: > "$CALL_LOG"
assert_success restore_wpctl_default
assert_no_call "set-default" "R4 cleanup retry skips set after disconnect"
assert_success test ! -e "$SIDECAR"
printf 'unset\n\n' > "$SIDECAR"
(
    wpctl_clear_default_for_user() { return 0; }
    restore_wpctl_default
)
assert_eq 1 "$?" "R4 clear reports success without changing Settings"
assert_success test -e "$SIDECAR"

# R4 source identity after partial rollback, with and without manifest.
reset_sandbox
printf 'L0\n' > "$STUB_LIVE"
export STUB_LIVE_STATE="$STUB_LIVE" STUB_APPLIED_STATE="$STUB_APPLIED"
assert_success snapshot_asound_state
printf 'NEW\n' > "$ASOUND_STATE"
ALSACTL_FAIL_RESTORE=1 uninstall_audio
assert_eq 1 "$?" "R4 failed reload leaves a live obligation"
assert_success test -e "$ALSA_MARKER"
rm "$ALSA_LIVE"
printf 'LATER\n' > "$ASOUND_STATE"
: > "$CALL_LOG"
uninstall_audio
assert_eq 1 "$?" "R4 missing live snapshot cannot fall back to current state"
rm "$MANIFEST_FILE"
printf 'WRONG\n' > "$ALSA_LIVE"
uninstall_audio
assert_eq 1 "$?" "R4 changed live snapshot rejected without manifest"
assert_no_call "alsactl" "R4 never loads an unrelated state"
assert_success test -e "$ALSA_MARKER"
printf 'L0\n' > "$ALSA_LIVE"
assert_success uninstall_audio
assert_eq L0 "$(cat "$STUB_APPLIED")" "R4 source recovery unblocks replay"

# R4 failed or interrupted pre-mark leaves V1 and V2 available.
for interruption in failed interrupted; do
    reset_sandbox
    mkdir -p "$LEGACY_DIR"
    printf 'V1\n' > "$LEGACY_CHELL"
    assert_success deploy_wireplumber
    first_backup="$(manifest_field "$LEGACY_CHELL" backup_path)"
    printf 'V2\n' > "$LEGACY_CHELL"
    (
        manifest_set_removed_flag() {
            if [ "$interruption" = interrupted ]; then exit 77; fi
            return 1
        }
        deploy_wireplumber
    )
    result=$?
    if [ "$interruption" = interrupted ]; then
        assert_eq 77 "$result" "R4 pre-mark interrupted"
    else
        assert_eq 1 "$result" "R4 pre-mark failed"
    fi
    assert_success uninstall_audio
    assert_eq V2 "$(cat "$LEGACY_CHELL")" "R4 recreated override retained"
    assert_eq V1 "$(cat "$first_backup")" "R4 prior backup retained"
done

reset_sandbox
mkdir -p "$LEGACY_DIR"
printf 'same\n' > "$LEGACY_CHELL"
assert_success deploy_wireplumber
original_gid="$(stat -c %g "$(manifest_field "$LEGACY_CHELL" backup_path)")"
other_gid="$(id -G | tr ' ' '\n' | grep -vxF "$original_gid" | head -1)"
if [ "$(id -u)" = 0 ]; then other_gid=1; fi
if [ -n "$other_gid" ]; then
    printf 'same\n' > "$LEGACY_CHELL"
    assert_success chgrp "$other_gid" "$LEGACY_CHELL"
    assert_success deploy_wireplumber
    assert_eq "$other_gid" "$(stat -c %g "$(manifest_field "$LEGACY_CHELL" backup_path)")" "R4 group-only drift refreshes backup"
fi
cp "$MANIFEST_FILE" "$SANDBOX/before-owner-error"
(
    manifest_audio_override_owners() { return 3; }
    TEST_REAL_USER=bob uninstall_audio
)
assert_eq 1 "$?" "R4 unreadable override owners abort before rollback"
assert_success cmp "$SANDBOX/before-owner-error" "$MANIFEST_FILE"
assert_success test ! -e "$LEGACY_CHELL"
: > "$CALL_LOG"
TEST_REAL_USER=bob uninstall_audio
assert_eq 0 "$?" "R4 bob restores alice override"
assert_eq 1 "$(restart_count 1000)" "R4 owner restarted once without sidecar"
assert_eq 1 "$(restart_count 1001)" "R4 invoker restarted once"
if [ -n "$other_gid" ] && [ "$(id -u)" = 0 ]; then
    assert_eq "$other_gid" "$(stat -c %g "$LEGACY_CHELL")" "R4 group-only drift restored"
fi

# Wiring: snapshot/restore calls stay in the right order in the CLI paths
# Exercise the CLI dispatcher with a separate open file description holding
# the private lock. Distinct exit codes identify the first operation reached.
(
    uninstall_audio() { return 0; }
    main --uninstall && main --uninstall
)
assert_eq 0 "$?" "Sourced main releases the lock before returning"
reset_sandbox
run_locked_cli() (
    check_avs_modules_local() { exit 41; }
    uninstall_audio() { exit 42; }
    check_audio_status() { exit 43; }
    main "$@"
)
run_locked_cli --uninstall
assert_eq 42 "$?" "R5 lock holder starts before uninstall"
assert_eq 600 "$(stat -c %a "$BACKUP_BASE_DIR/.audio.lock")" "R5 lock file is private"
exec {held_fd}< "$BACKUP_BASE_DIR/.audio.lock"
assert_success flock -w 3 "$held_fd"
for action in --install --uninstall; do
    run_locked_cli "$action" > "$SANDBOX/lock.out" 2>&1
    assert_eq 1 "$?" "R5 $action rejects concurrent backup use"
    assert_contains "Unable to lock" "$SANDBOX/lock.out" "R5 $action reports contention"
done
run_locked_cli --dry-run --install
assert_eq 41 "$?" "R5 install preview bypasses lock"
run_locked_cli --uninstall --dry-run
assert_eq 42 "$?" "R5 uninstall preview bypasses lock"
run_locked_cli --check
assert_eq 43 "$?" "R5 status bypasses lock"
exec {held_fd}<&-
run_locked_cli --uninstall
assert_eq 42 "$?" "R5 uninstall proceeds after lock release"
if ((EUID != 0)); then
    chmod 000 "$BACKUP_BASE_DIR"
    run_locked_cli --uninstall > "$SANDBOX/private.out" 2>&1
    assert_eq 1 "$?" "R5 inaccessible backup store blocks mutations"
    assert_contains "read and search access" "$SANDBOX/private.out" "R5 diagnostic for private store"
    assert_eq 0 "$(stat -c %a "$BACKUP_BASE_DIR")" "R5 existing permissions unchanged"
    chmod 755 "$BACKUP_BASE_DIR"
fi

# Unsupported inputs must be rejected before reading a FIFO or mutating ALSA.
for kind in empty symlink; do
    reset_sandbox
    export ALSACTL_FAIL_STORE=1
    if [ "$kind" = empty ]; then : > "$ASOUND_STATE"; else ln -s /dev/null "$ASOUND_STATE"; fi
    snapshot_asound_state
    assert_eq 1 "$?" "R5 refuse $kind ALSA baseline"
    assert_success test ! -e "$MANIFEST_FILE"
done
reset_sandbox
mkfifo "$MANIFEST_FILE"
assert_eq corrupt "$(manifest_record_was_existing "$ASOUND_STATE")" "R5 manifest FIFO rejected"
reset_sandbox
mkdir -p "$LEGACY_DIR"
mkfifo "$LEGACY_CHELL"
deploy_wireplumber
assert_eq 1 "$?" "R5 legacy FIFO rejected"
assert_success test -p "$LEGACY_CHELL"

reset_sandbox
mkdir -p "$LEGACY_DIR"
echo original > "$LEGACY_CHELL"
assert_success deploy_wireplumber
(
    rollback_component() {
        cp "$(manifest_field "$LEGACY_CHELL" backup_path)" "$LEGACY_CHELL"
        printf '{"records":[]}\n' > "$MANIFEST_FILE"
        return 1
    }
    TEST_REAL_USER=bob uninstall_audio
)
assert_eq 1 "$?" "R5 partial rollback"
assert_eq alice "$(pending_override_owners)" "R5 owner retained"
: > "$CALL_LOG"
TEST_REAL_USER=bob uninstall_audio
assert_eq 0 "$?" "R5 retry succeeds"
assert_eq 1 "$(restart_count 1000)" "R5 consumed owner restarted"
assert_eq "" "$(pending_override_owners)" "R5 owner cleared"

# R6-3: a distinct override owner survives a failed restart after its
# manifest record is consumed, then retries from the durable owner marker.
reset_sandbox
mkdir -p "$LEGACY_DIR"
restart_backup="$SANDBOX/backups/restart-retry$LEGACY_CHELL"
mkdir -p "$(dirname "$restart_backup")"
printf 'RESTART-ORIGINAL\n' > "$restart_backup"
cat > "$MANIFEST_FILE" << SEED_EOF
{"version":"2.0","records":[{"target":"$LEGACY_CHELL","component":"audio","components":["audio"],"user":"alice","was_existing":true,"removed":true,"backup_path":"$restart_backup"}],"services":[],"groups":[]}
SEED_EOF
printf '%s\n' configured alsa_output.test-analog-stereo > "$SIDECAR"
write_wpctl_default_fixtures "63" "alsa_output.test-analog-stereo" "OldSink"
seed_wpctl_configured_state "1000" "alsa_output.test-ssm4567" "" ""
TEST_REAL_USER=bob SYSTEMCTL_FAIL=1 DRY_RUN=0 uninstall_audio > "$SANDBOX/r6-restart-fail.out" 2>&1
assert_eq "1" "$?" "R6-3 failed owner restart reports incomplete recovery"
assert_eq "0" "$(manifest_count)" "R6-3 file record may be consumed after successful file rollback"
assert_eq "RESTART-ORIGINAL" "$(cat "$LEGACY_CHELL")" "R6-3 original override restored before restart attempt"
assert_eq "alice" "$(pending_override_owners)" "R6-3 failed restart retains durable owner marker"
assert_contains "restart remains pending for retry" "$WARN_LOG" "R6-3 failure explains durable retry"
assert_no_call "wpctl set-default" "R7 pending restart defers policy"
if [ -f "$SIDECAR" ]; then ok; else fail "R7 pending owner keeps policy"; fi
rm -f "$MANIFEST_FILE"
TEST_REAL_USER=bob SYSTEMCTL_FAIL=1 DRY_RUN=0 uninstall_audio > "$SANDBOX/r7-no-manifest.out" 2>&1
assert_eq "1" "$?" "R7 unavailable restart without manifest still fails"
if [ -f "$SIDECAR" ]; then ok; else fail "R7 manifest-free recovery keeps policy"; fi
: > "$CALL_LOG"
TEST_REAL_USER=bob DRY_RUN=0 uninstall_audio > "$SANDBOX/r6-restart-retry.out" 2>&1
assert_eq "0" "$?" "R6-3 retry succeeds after session restart recovers"
assert_eq "1" "$(restart_count 1000)" "R6-3 retry restarted the retained owner"
assert_eq "0" "$(restart_count 1001)" "R6-3 retry never substitutes the invoker's session"
assert_eq "" "$(pending_override_owners)" "R6-3 successful restart clears only the owner's marker"
assert_exact_line "set-default 63" "$SANDBOX/wpctl.log" "R7 successful retry restores policy"
if [ ! -e "$SIDECAR" ]; then ok; else fail "R7 restored policy clears sidecar"; fi

# ---------------------------------------------------------------------------
assert_eq "ok" "$(
    python3 - "$INSTALLER" << 'PY'
import sys
t = open(sys.argv[1]).read()
errors = []
# asound snapshot runs before alsactl init mutates state.
if not t.index("if ! snapshot_asound_state") < t.index("sudo alsactl init"):
    errors.append("asound snapshot is not before alsactl init")
install_seg = t[t.index("\ninstall_audio() {"):t.index("\nmain() {")]
# Configured-default capture runs at the TOP of install (after the
# asound snapshot, before UCM/WP mutations) and its snapshot
# precedes the step-4 set-default pin.
if not install_seg.index("snapshot_asound_state") < install_seg.index("capture_wpctl_configured"):
    errors.append("configured capture is not after the asound snapshot at install top")
if not install_seg.index("capture_wpctl_configured") < install_seg.index("fix_ucm_fallbacks"):
    errors.append("configured capture is not before the UCM step in install_audio")
if not install_seg.index('snapshot_wpctl_default "$wpctl_cap_state"') < install_seg.index('wpctl_set_default "$ssm_sink"'):
    errors.append("wpctl snapshot is not before the pin")
uninstall_seg = t[t.index("uninstall_audio()"):t.index("fix_ucm_fallbacks()")]
if "alsactl -I -f" not in t or "restore" not in t[t.index("alsa_reapply_from_file()"):t.index("uninstall_audio()")]:
    errors.append("uninstall does not run alsactl -I -f restore")
if "alsa_reapply_from_file" not in uninstall_seg or "alsa_write_reapply_marker" not in uninstall_seg:
    errors.append("uninstall does not drive the pending ALSA reapply marker")
snap_seg = t[t.index("snapshot_asound_state() {"):t.index("\nfix_mixers() {")]
if "snapshot_alsa_live_state" not in snap_seg:
    errors.append("asound snapshot does not capture the live mixer state")
if "restore_wpctl_default" not in uninstall_seg:
    errors.append("uninstall does not restore the wpctl default")
if "manifest_has_audio_records" not in uninstall_seg or "need_wp_restart" not in uninstall_seg:
    errors.append("uninstall does not gate the restart on affected sessions")
# Restart-owner union: valid sidecar owners are collected before
# rollback/restore and each is restarted via the strict per-user
# helper; the real-user arm stays only for the audio trigger.
if "wpctl_sidecar_owners" not in uninstall_seg or "restart_pw_for_users" not in uninstall_seg:
    errors.append("uninstall does not collect sidecar owners / restart per owner")
if "restart_probe" in uninstall_seg:
    errors.append("uninstall still uses the any-sidecar restart probe")
deploy_seg = t[t.index("deploy_wireplumber()"):t.index("\ninstall_audio() {")]
if 'backup_file_manifest_aware "$legacy" "audio" "$legacy_force" "$real_user" false' not in deploy_seg:
    errors.append("legacy cleanup does not record a user-scoped manifest entry with removed=false committed atomically")
if "manifest_recorded_removed_flag" not in deploy_seg:
    errors.append("legacy cleanup does not verify removed=false by read-back before removal")
if "manifest_recorded_backup_path" not in deploy_seg or "legacy_override_digest live" not in deploy_seg:
    errors.append("legacy cleanup does not force-refresh a recreated override")
if "date '+%Y%m%d_%H%M%S'" in deploy_seg:
    errors.append("legacy cleanup still uses second-precision timestamps")
# R3-1: clear-default takes a Settings index, never a variable
# (live node id); the helper must emit the literal index 0, and
# the unset branch must not resolve a live sink for clearing.
if 'clear-default "$' in t:
    errors.append("installer passes a variable to clear-default (must be the literal Settings index 0)")
clear_helper_seg = t[t.index("wpctl_clear_default_for_user() {"):t.index("wpctl_sinks_section() {")]
if "wpctl clear-default 0" not in clear_helper_seg:
    errors.append("clear-default helper does not emit the literal wpctl clear-default 0")
unset_start = t.index('elif [ "$state" = "unset" ]')
unset_seg = t[unset_start:t.index("        else\n            live_status=", unset_start)]
if "wpctl_unique_sink_id_for_name" in unset_seg:
    errors.append("unset branch still resolves a live sink id for clear-default")
if "status -n" in unset_seg:
    errors.append("unset branch still reads live status -n for clear-default")
# R3-3/R3-4: sentinel sidecar + tolerant evidence + fail-closed gate.
if "alsa_live_capture_unavailable_path" not in t:
    errors.append("live-capture-unavailable sentinel helper is missing")
if "manifest_asound_tolerant_evidence" not in t:
    errors.append("tolerant corrupt-evidence scan helper is missing")
if "aborting before rollback" not in uninstall_seg:
    errors.append("fail-closed marker gate is missing in uninstall_audio")
if errors:
    print("; ".join(errors), file=sys.stderr)
    sys.exit(1)
print("ok")
PY
)" "install/uninstall wiring order for #48 snapshots"

# Recorded ALSA originals can be restored as files without being mixer input.
for original_kind in empty symlink directory; do
    reset_sandbox
    original="$BACKUP_BASE_DIR/original"
    sibling="$WP_DST/50-avs-chell.conf"
    case "$original_kind" in
        empty) : > "$original" ;;
        symlink) ln -s missing-target "$original" ;;
        directory) mkdir "$original" ;;
    esac
    printf 'installed\n' > "$ASOUND_STATE"
    printf 'installed\n' > "$sibling"
    cat > "$MANIFEST_FILE" << JSON
{"records":[
    {"component":"audio","target":"$ASOUND_STATE","was_existing":true,"backup_path":"$original"},
    {"component":"audio","target":"$sibling","was_existing":false}
]}
JSON
    uninstall_audio > "$SANDBOX/recorded-$original_kind.out" 2>&1
    assert_eq 1 "$?" "$original_kind recorded backup reports unavailable mixer replay"
    assert_contains "file rollback only" "$WARN_LOG" "$original_kind backup warns about skipped replay"
    assert_no_call "alsactl -I" "$original_kind backup is never passed to alsactl"
    assert_success test ! -e "$sibling"
    assert_success test ! -e "$ALSA_MARKER"
    case "$original_kind" in
        empty)
            assert_success test -f "$ASOUND_STATE"
            assert_success test ! -s "$ASOUND_STATE"
            ;;
        symlink) assert_eq missing-target "$(readlink "$ASOUND_STATE")" "original link restored" ;;
        directory)
            # A directory cannot atomically replace a regular file. The
            # conflicting record survives while the sibling rolls back.
            assert_eq 1 "$(manifest_count)" "directory conflict retains the ALSA record"
            assert_success test -d "$original"
            mv "$ASOUND_STATE" "$SANDBOX/conflicting-state"
            uninstall_audio > "$SANDBOX/directory-retry.out" 2>&1
            assert_eq 1 "$?" "directory retry still reports missing mixer replay"
            assert_success test -d "$ASOUND_STATE"
            assert_eq 0 "$(manifest_count)" "retry releases the directory record"
            assert_no_call "alsactl -I" "directory retry skips mixer replay"
            ;;
    esac
done

echo ""
echo "audio uninstall tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
