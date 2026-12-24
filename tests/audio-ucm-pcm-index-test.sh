#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/audio-ucm-pcm-index-test.sh - Hermetic regression test for the UCM PCM
# index fix in audio/install-audio.sh (hw:${CardId},1|,2 -> hw:${CardId},0).
#
# The real installer is sourced (its CLI is guarded by BASH_SOURCE) and its
# functions run against a sandboxed fake UCM tree, so no root, ALSA or
# PipeWire state is touched. The exact post-fix file content is compared, not
# just substrings: a sed expression that drops a closing quote must fail.
#
#   bash tests/audio-ucm-pcm-index-test.sh
# shellcheck disable=SC2034

# Emulate a non-group-writable system backup store even when invoked with umask 0002.
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/audio/install-audio.sh"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/audio-ucm-pcm-index-test.XXXXXX")"
trap 'chmod -R u+rwx "$SANDBOX" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT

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

assert_files_equal() {
    # $1=expected file $2=actual file $3=message
    if diff -u "$1" "$2" > "$SANDBOX/diff.txt"; then
        ok
    else
        cat "$SANDBOX/diff.txt" >&2
        fail "$3"
    fi
}

assert_success() {
    # Run a command expected to succeed; a nonzero status becomes a FAIL with
    # context instead of aborting the whole test without a summary.
    if "$@"; then
        ok
    else
        fail "unexpected failure: $*"
    fi
}

# ---------------------------------------------------------------------------
# Sandbox: backup/manifest dirs and a sudo shim that really executes commands
# ---------------------------------------------------------------------------
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/ucm/ $SANDBOX/conf.d/"
export CROS_RUNTIME_DIR_BASE="$SANDBOX/run"
unset CROS_ASOUND_SYSFS_DIR
export CROS_ASOUND_CARDS_FILE="$SANDBOX/asound-cards-empty"
export CROS_DPKG_INFO_DIR="$SANDBOX/dpkg-info"
export AMIXER_SW_STATE_DIR="$SANDBOX/amixer-sw"
export HOME="$SANDBOX/home"
export LOG_FILE="$SANDBOX/test.log"
export MV_LOG="$SANDBOX/mv.log"
export SUDO_ORDER_LOG="$SANDBOX/order.log"
REAL_MV="$(command -v mv)"
export REAL_MV
mkdir -p "$SANDBOX/bin" "$SANDBOX/backups" "$SANDBOX/manifest" "$SANDBOX/run" "$SANDBOX/home" \
    "$CROS_DPKG_INFO_DIR" "$AMIXER_SW_STATE_DIR"
: > "$CROS_ASOUND_CARDS_FILE"

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
if [ "${SUDO_N_TRUE_FAIL:-}" = "1" ] && [ "${1:-}" = "-n" ] && [ "${2:-}" = "true" ]; then
    exit 1
fi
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
if [ "${SUDO_MKTEMP_FAIL:-}" = "1" ] && [ "${1:-}" = "mktemp" ]; then
    exit 1
fi
if [ -n "${SUDO_COMPARE_MODE+x}" ] && [ "${1:-}" = "python3" ]; then
    case "$*" in
        *" compare-backup "*)
            _cmp_rc="${SUDO_COMPARE_MODE%%:*}"
            _cmp_out="${SUDO_COMPARE_MODE#*:}"
            [ -n "$_cmp_out" ] && printf '%s\n' "$_cmp_out"
            exit "$_cmp_rc"
            ;;
    esac
fi
if [ "${SUDO_COMPARE_EMPTY_FAIL:-}" = "1" ] && [ "${1:-}" = "python3" ]; then
    case "$*" in
        *" compare-backup "*) exit 1 ;;
    esac
fi
if [ "${SUDO_PYTHON_FAIL:-}" = "1" ] && [ "${1:-}" = "python3" ]; then
    exit 1
fi
if [ "${1:-}" = "python3" ]; then
    case "$*" in
        *" fsync-dir "*)
            printf 'fsync-dir\n' >> "${SUDO_ORDER_LOG:-/dev/null}"
            ;;
        *" transform "*)
            if [ -n "${SUDO_MUTATE_AFTER_TRANSFORM:-}" ]; then
                "$@" || exit $?
                printf '# concurrent-stage-edit\n' >> "$SUDO_MUTATE_AFTER_TRANSFORM"
                exit 0
            fi
            ;;
    esac
fi
exec "$@"
EOF
cat > "$SANDBOX/bin/mv" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${MV_LOG:-/dev/null}"
case " $* " in
    *" -fT "*) printf 'mv-fT\n' >> "${SUDO_ORDER_LOG:-/dev/null}" ;;
esac
if [ "${MV_FAIL:-}" = "1" ]; then
    case " $* " in
        *" -fT "*) exit 1 ;;
    esac
fi
exec "$REAL_MV" "$@"
EOF
cat > "$SANDBOX/bin/wpctl" << 'EOF'
#!/bin/sh
exit 1
EOF
cat > "$SANDBOX/bin/alsaucm" << 'EOF'
#!/bin/sh
exit 1
EOF
cat > "$SANDBOX/bin/systemctl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SANDBOX/systemctl.log"
exit 0
EOF
cat > "$SANDBOX/bin/alsactl" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${ALSACTL_LOG:-/dev/null}"
printf 'alsactl %s\n' "$*" >> "${MIXER_ORDER_LOG:-/dev/null}"
case "${1:-}" in
    init)
        if [ "${ALSACTL_INIT_FAIL:-}" = "1" ]; then
            exit 1
        fi
        if [ -n "${ALSACTL_INIT_FAIL_CARD:-}" ] && [ "${2:-}" = "$ALSACTL_INIT_FAIL_CARD" ]; then
            exit 1
        fi
        ;;
    store)
        if [ "${ALSACTL_STORE_FAIL:-}" = "1" ]; then
            echo "simulated alsactl store failure" >&2
            exit 1
        fi
        if [ -n "${ALSACTL_STORE_FAIL_CARD:-}" ] && [ "${2:-}" = "$ALSACTL_STORE_FAIL_CARD" ]; then
            echo "simulated alsactl store failure for $2" >&2
            exit 1
        fi
        ;;
esac
exit 0
EOF
cat > "$SANDBOX/bin/aplay" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then
    if [ "${APLAY_NO_SSM:-}" = "1" ]; then
        printf 'card 1: HDMI [AVS HDMI], device 0: HDMI 0 (*)\n'
    else
        _id="${APLAY_SSM_ID:-SSM4567}"
        _dev="${APLAY_SSM_DEV:-0}"
        printf 'card 0: %s [AVS I2S %s], device %s: Speakers (*)\n' "$_id" "$_id" "$_dev"
    fi
fi
exit 0
EOF
cat > "$SANDBOX/bin/arecord" << 'EOF'
#!/bin/sh
[ "${1:-}" = "-l" ] && printf 'card 0: DMIC [AVS DMIC]\n'
exit 0
EOF
cat > "$SANDBOX/bin/amixer" << 'EOF'
#!/bin/sh
# Realistic 4-line ALSA amixer stub for SSM4567/NAU8825/DMIC/HDMI (#90).
# Tracks boolean Speaker/Boost switch state in $AMIXER_SW_STATE_DIR and
# supports configurable card IDs plus Round 3 fault injection.
printf '%s\n' "$*" >> "${AMIXER_LOG:-/dev/null}"
printf 'amixer %s\n' "$*" >> "${MIXER_ORDER_LOG:-/dev/null}"
card_arg="${1:-}"
subcmd="${2:-}"
ssm_id="${AMIXER_CARD_ID:-SSM4567}"
nau_id="${AMIXER_NAU_ID:-NAU8825}"
dmic_id="${AMIXER_DMIC_ID:-DMIC}"
hdmi_id="${AMIXER_HDMI_ID:-HDMI}"
if [ -n "${AMIXER_SW_STATE_DIR:-}" ]; then
    sw_dir="$AMIXER_SW_STATE_DIR"
elif [ -n "${SANDBOX:-}" ]; then
    sw_dir="$SANDBOX/amixer-sw-unused"
else
    printf 'stub amixer: AMIXER_SW_STATE_DIR and SANDBOX are unset\n' >&2
    exit 1
fi
mkdir -p "$sw_dir"
sw_file() {
    printf '%s/%s\n' "$sw_dir" "$(printf '%s' "$1" | tr ' ' '_')"
}
match_ctl() {
    # $1=pattern ("", "all", or exact control name) $2=control name
    [ -n "$1" ] && { [ "$1" = "all" ] || [ "$1" = "$2" ]; }
}
emit_4line() {
    # $1=numid $2=name $3=header_values $4=max $5=value
    printf "numid=%s,iface=MIXER,name='%s'\n" "$1" "$2"
    printf "  ; type=INTEGER,access=rw---R--,values=%s,min=0,max=%s,step=0\n" "$3" "$4"
    printf "  : values=%s\n" "$5"
    printf "  | dBscale-min=-71.62dB,step=0.375dB,mute=0\n"
}
emit_bool_4line() {
    # $1=numid $2=name $3=off|on
    printf "numid=%s,iface=MIXER,name='%s'\n" "$1" "$2"
    printf "  ; type=BOOLEAN,access=rw------,values=1\n"
    printf "  : values=%s\n" "$3"
    printf "  | container\n"
}
is_known_card_arg() {
    case "$1" in
        "-c$ssm_id" | "-c$nau_id" | "-c$dmic_id" | "-c$hdmi_id") return 0 ;;
        *) return 1 ;;
    esac
}
case "$subcmd" in
    info)
        if ! is_known_card_arg "$card_arg"; then
            printf 'stub amixer: missing or invalid card flag on info: %s\n' "$card_arg" >&2
            exit 1
        fi
        if [ "${AMIXER_INFO_FAIL:-}" = "1" ]; then exit 1; fi
        if [ "${AMIXER_CARD_PRESENT:-}" = "1" ] && [ "$card_arg" = "-c$ssm_id" ]; then
            printf "Card hw:0 '%s'/'%s'\n" "$ssm_id" "$ssm_id"
            exit 0
        fi
        if [ "${AMIXER_NAU_PRESENT:-}" = "1" ] && [ "$card_arg" = "-c$nau_id" ]; then
            printf "Card hw:1 '%s'/'%s'\n" "$nau_id" "$nau_id"
            exit 0
        fi
        if [ "${AMIXER_DMIC_PRESENT:-}" = "1" ] && [ "$card_arg" = "-c$dmic_id" ]; then
            printf "Card hw:2 '%s'/'%s'\n" "$dmic_id" "$dmic_id"
            exit 0
        fi
        exit 1
        ;;
    scontrols)
        if ! is_known_card_arg "$card_arg"; then exit 1; fi
        printf "Simple mixer control 'DSP',0\n"
        exit 0
        ;;
    sset)
        if [ "${3:-}" = "DSP" ] && [ "${AMIXER_DSP_CSET_FAIL:-}" = "1" ]; then
            exit 1
        fi
        exit 0
        ;;
    cset)
        ctl="${3#name=}"
        val="${4:-}"
        case "${3:-}" in
            "name=Left Master Playback Volume")
                [ "${AMIXER_LEFT_CSET_FAIL:-}" = "1" ] && exit 1
                ;;
            "name=Right Master Playback Volume")
                [ "${AMIXER_RIGHT_CSET_FAIL:-}" = "1" ] && exit 1
                ;;
            "name=DSP Volume")
                [ "${AMIXER_DSP_CSET_FAIL:-}" = "1" ] && exit 1
                if [ "$val" = "2147483647" ]; then
                    [ "${AMIXER_DSP_FB_CSET_FAIL:-}" = "1" ] && exit 1
                    : > "$sw_dir/dsp-fb-set"
                fi
                ;;
            "name=Left Speaker Switch" | "name=Right Speaker Switch" | "name=Left Amplifier Boost Switch" | "name=Right Amplifier Boost Switch")
                if [ "$val" = "off" ]; then
                    if match_ctl "${AMIXER_SW_CSET_OFF_FAIL:-}" "$ctl"; then
                        exit 1
                    fi
                    if [ -f "$sw_dir/on-failed" ] && match_ctl "${AMIXER_SW_STUCK_ON_AFTER_ON_FAIL:-}" "$ctl"; then
                        printf 'on\n' > "$(sw_file "$ctl")"
                        exit 0
                    fi
                    if match_ctl "${AMIXER_SW_STUCK_ON:-}" "$ctl"; then
                        printf 'on\n' > "$(sw_file "$ctl")"
                        exit 0
                    fi
                    printf 'off\n' > "$(sw_file "$ctl")"
                elif [ "$val" = "on" ]; then
                    if match_ctl "${AMIXER_SW_CSET_ON_FAIL:-}" "$ctl"; then
                        : > "$sw_dir/on-failed"
                        exit 1
                    fi
                    printf 'on\n' > "$(sw_file "$ctl")"
                fi
                ;;
        esac
        exit 0
        ;;
    cget)
        if [ "$#" -ne 3 ]; then
            printf 'stub amixer: expected exactly 3 args on cget, got %s: %s\n' "$#" "$*" >&2
            exit 1
        fi
        if [ "$card_arg" != "-c$ssm_id" ]; then
            printf 'stub amixer: expected -c%s on cget, got: %s\n' "$ssm_id" "$card_arg" >&2
            exit 1
        fi
        if [ "${AMIXER_CGET_FAIL:-}" = "1" ]; then exit 1; fi
        if [ "${AMIXER_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
        case "$3" in
            "name=Left Master Playback Volume")
                if [ "${AMIXER_LEFT_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_LEFT_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_POST_RESTART_MARKER:-}" ] && [ -f "$AMIXER_POST_RESTART_MARKER" ] && [ -n "${AMIXER_POST_RESTART_LEFT+x}" ]; then
                    emit_4line 12 "Left Master Playback Volume" 1 255 "$AMIXER_POST_RESTART_LEFT"
                elif [ -n "${AMIXER_MASTER_LEFT_RAW+x}" ]; then
                    printf '%s' "$AMIXER_MASTER_LEFT_RAW"
                else
                    emit_4line 12 "Left Master Playback Volume" 1 255 "${AMIXER_MASTER_LEFT_VALUE:-191}"
                fi
                ;;
            "name=Right Master Playback Volume")
                if [ "${AMIXER_RIGHT_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_RIGHT_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_POST_RESTART_MARKER:-}" ] && [ -f "$AMIXER_POST_RESTART_MARKER" ] && [ -n "${AMIXER_POST_RESTART_RIGHT+x}" ]; then
                    emit_4line 13 "Right Master Playback Volume" 1 255 "$AMIXER_POST_RESTART_RIGHT"
                elif [ -n "${AMIXER_MASTER_RIGHT_RAW+x}" ]; then
                    printf '%s' "$AMIXER_MASTER_RIGHT_RAW"
                else
                    emit_4line 13 "Right Master Playback Volume" 1 255 "${AMIXER_MASTER_RIGHT_VALUE:-191}"
                fi
                ;;
            "name=DSP Volume")
                if [ -f "$sw_dir/dsp-fb-set" ]; then
                    if [ "${AMIXER_DSP_FB_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                    if [ "${AMIXER_DSP_FB_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                    if [ -n "${AMIXER_DSP_FALLBACK_RAW+x}" ]; then
                        printf '%s' "$AMIXER_DSP_FALLBACK_RAW"
                    elif [ -n "${AMIXER_DSP_FALLBACK_VALUE+x}" ]; then
                        emit_4line 1 "DSP Volume" 2 2147483647 "$AMIXER_DSP_FALLBACK_VALUE"
                    else
                        emit_4line 1 "DSP Volume" 2 2147483647 "2147483647"
                    fi
                else
                    if [ "${AMIXER_DSP_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                    if [ "${AMIXER_DSP_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                    if [ -n "${AMIXER_DSP_RAW+x}" ]; then
                        printf '%s' "$AMIXER_DSP_RAW"
                    else
                        emit_4line 1 "DSP Volume" 2 2147483647 "${AMIXER_DSP_VALUE:-1500000000}"
                    fi
                fi
                ;;
            "name=Left Speaker Switch" | "name=Right Speaker Switch" | "name=Left Amplifier Boost Switch" | "name=Right Amplifier Boost Switch")
                ctl="${3#name=}"
                if match_ctl "${AMIXER_SW_CGET_FAIL:-}" "$ctl"; then
                    exit 1
                fi
                sf="$(sw_file "$ctl")"
                sw_val="on"
                [ -f "$sf" ] && sw_val="$(cat "$sf")"
                emit_bool_4line 20 "$ctl" "$sw_val"
                ;;
            *)
                printf 'stub amixer: unexpected cget args: %s\n' "$*" >&2
                exit 1
                ;;
        esac
        ;;
    contents)
        emit_4line 1 "DSP Volume" 2 2147483647 "${AMIXER_DSP_VALUE:-1500000000}"
        ;;
    *)
        printf 'stub amixer: unexpected subcommand: %s\n' "$*" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$SANDBOX/bin/sudo" "$SANDBOX/bin/mv" "$SANDBOX/bin/wpctl" "$SANDBOX/bin/alsaucm" \
    "$SANDBOX/bin/systemctl" "$SANDBOX/bin/alsactl" "$SANDBOX/bin/aplay" "$SANDBOX/bin/arecord" \
    "$SANDBOX/bin/amixer"
export SANDBOX
export PATH="$SANDBOX/bin:$PATH"
hash -r 2> /dev/null || true

# shellcheck source=../audio/install-audio.sh
source "$INSTALLER"

# Keep the test output readable; record warnings for assertions.
log_info() { :; }
log_success() { :; }
log_error() { echo "ERROR: $*" >&2; }
WARN_LOG="$SANDBOX/warn.log"
log_warn() { printf '%s\n' "$*" >> "$WARN_LOG"; }
DRYRUN_LOG="$SANDBOX/dryrun.log"
log_dryrun() { printf '%s\n' "$*" >> "$DRYRUN_LOG"; }

UCM_DST="$SANDBOX/ucm"
AVS_OBSOLETE_PARAM="$SANDBOX/obsolete_card_names"
AVS_KERNEL_RELEASE="7.0.0"
AVS_MODPROBE_DIR="$SANDBOX/modprobe.d"
AVS_CMDLINE_FILE="$SANDBOX/cmdline"
mkdir -p "$AVS_MODPROBE_DIR"
: > "$AVS_CMDLINE_FILE"
rm -f "$AVS_OBSOLETE_PARAM"

FILES=(
    "Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
    "Intel/avs/avs_nau8825/avs_nau8825-HiFi.conf"
    "Intel/avs/avs_dmic/DMIC-2ch-HiFi.conf"
    "Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"
)
INCLUDE_FILE="Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0-HiFi.conf"

legacy_index() {
    case "$1" in
        *avs_dmic*) echo 2 ;;
        *) echo 1 ;;
    esac
}

write_fixture() {
    # $1=relative path $2=legacy index
    local rel="$1" idx="$2"
    mkdir -p "$UCM_DST/$(dirname "$rel")"
    {
        printf '%s\n' 'SectionDevice."Speaker" {'
        printf '\t%s\n' "PlaybackPCM \"hw:\${CardId},${idx}\""
        printf '\t%s\n' "CapturePCM \"hw:\${CardId},${idx}\""
        printf '\t%s\n' "Trailing hw:\${CardId},${idx}"
        printf '\t%s\n' "Two \"hw:\${CardId},${idx} hw:\${CardId},${idx}\""
        printf '\t%s\n' "Comma \"hw:\${CardId},${idx}, x\""
        printf '\t%s\n' 'KeepMe "hw:${CardId},3"'
        printf '\t%s\n' 'Keep10 "hw:${CardId},10"'
        printf '\t%s\n' 'Keep12 "hw:${CardId},12"'
        printf '\t%s\n' 'Keep20 "hw:${CardId},20"'
        printf '%s\n' '}'
    } > "$UCM_DST/$rel"
}

write_expected() {
    # $1=relative path — post-fix content with every ,1/,2 turned into ,0
    local rel="$1"
    mkdir -p "$SANDBOX/expected/$(dirname "$rel")"
    {
        printf '%s\n' 'SectionDevice."Speaker" {'
        printf '\t%s\n' 'PlaybackPCM "hw:${CardId},0"'
        printf '\t%s\n' 'CapturePCM "hw:${CardId},0"'
        printf '\t%s\n' 'Trailing hw:${CardId},0'
        printf '\t%s\n' 'Two "hw:${CardId},0 hw:${CardId},0"'
        printf '\t%s\n' 'Comma "hw:${CardId},0, x"'
        printf '\t%s\n' 'KeepMe "hw:${CardId},3"'
        printf '\t%s\n' 'Keep10 "hw:${CardId},10"'
        printf '\t%s\n' 'Keep12 "hw:${CardId},12"'
        printf '\t%s\n' 'Keep20 "hw:${CardId},20"'
        printf '%s\n' '}'
    } > "$SANDBOX/expected/$rel"
}

setup_tree() {
    # Every fixture starts with the legacy ,1/,2 indices; the active numbering
    # mode decides whether the functions rewrite or preserve them.
    rm -rf "$UCM_DST" "$SANDBOX/expected" "$SANDBOX/backups" "$SANDBOX/manifest"
    mkdir -p "$UCM_DST" "$SANDBOX/backups" "$SANDBOX/manifest"
    : > "$WARN_LOG"
    : > "$DRYRUN_LOG"
    local rel
    for rel in "${FILES[@]}"; do
        write_fixture "$rel" "$(legacy_index "$rel")"
    done
    mkdir -p "$UCM_DST/$(dirname "$INCLUDE_FILE")"
    printf 'Include.top.File "/Intel/avs/avs_nau8825/avs_nau8825-HiFi.conf"\n' > "$UCM_DST/$INCLUDE_FILE"
}

# ---------------------------------------------------------------------------
# 1. New numbering (kernel >= 6.16): --check detects stale files
# ---------------------------------------------------------------------------
setup_tree
assert_eq "new" "$(AVS_KERNEL_RELEASE=6.16.0 avs_numbering_mode)" "6.16 should select the new numbering"
if check_ucm_pcm_index; then
    fail "check_ucm_pcm_index should fail on stale ,1/,2 indices"
else
    ok
fi
assert_contains "still contains" "$WARN_LOG" "--check should report the stale index"
assert_eq "${#FILES[@]}" "$(grep -c 'still contains' "$WARN_LOG")" "--check should report every stale PCM file"

# ---------------------------------------------------------------------------
# 2. Dry run leaves files untouched and logs the boundary-aware sed commands
# ---------------------------------------------------------------------------
cp -a "$UCM_DST" "$SANDBOX/before-dry-run"
DRY_RUN=1 assert_success fix_ucm_pcm_index
assert_eq "${#FILES[@]}" "$(grep -c 'sed -i' "$DRYRUN_LOG" || true)" "dry-run should log one sed per stale file"
assert_contains 's/hw:${CardId},\([12]\)\([^0-9]\)/hw:${CardId},0\2/g' "$DRYRUN_LOG" "dry-run message missing left-boundary expression"
assert_contains 's/hw:${CardId},\([12]\)$/hw:${CardId},0/' "$DRYRUN_LOG" "dry-run message missing right-boundary expression"
for rel in "${FILES[@]}"; do
    assert_files_equal "$SANDBOX/before-dry-run/$rel" "$UCM_DST/$rel" "$rel was modified during DRY_RUN=1"
done
assert_eq "0" "$(find "$SANDBOX/backups" -type f | wc -l)" "DRY_RUN must not create backups"
if [ -f "$SANDBOX/manifest/install-manifest.json" ]; then
    fail "DRY_RUN must not write the install manifest"
else
    ok
fi

# ---------------------------------------------------------------------------
# 3. New numbering: exact content, pre-fix backups, manifest metadata
# ---------------------------------------------------------------------------
DRY_RUN=0 assert_success fix_ucm_pcm_index
for rel in "${FILES[@]}"; do
    write_expected "$rel"
    assert_files_equal "$SANDBOX/expected/$rel" "$UCM_DST/$rel" "$rel was not rewritten exactly"
done
assert_eq "${#FILES[@]}" "$(find "$SANDBOX/backups" -type f | wc -l)" "each patched file should be backed up once"
for rel in "${FILES[@]}"; do
    backup="$(find "$SANDBOX/backups" -type f -path "*$rel" | head -n 1)"
    assert_files_equal "$SANDBOX/before-dry-run/$rel" "$backup" "backup for $rel must hold the pre-fix bytes"
done
assert_eq "ok" "$(
    python3 - "$SANDBOX/manifest/install-manifest.json" "$UCM_DST" "${FILES[@]}" << 'PY'
import json, os, sys
manifest, ucm = sys.argv[1], sys.argv[2]
expected = {os.path.join(ucm, rel) for rel in sys.argv[3:]}
data = json.load(open(manifest))
records = data.get("records", [])
errors = []
if len(records) != len(expected):
    errors.append(f"record count {len(records)} != {len(expected)}")
if {r["target"] for r in records} != expected:
    errors.append("target set mismatch")
if not all(r["component"] == "audio" for r in records):
    errors.append("component mismatch")
if not all(r["was_existing"] is True for r in records):
    errors.append("was_existing mismatch")
if errors:
    print("; ".join(errors), file=sys.stderr)
    sys.exit(1)
print("ok")
PY
)" "manifest records must list every patched file as component audio/existing"
assert_eq "0" "$(find "$UCM_DST" -name '*.bak' | wc -l)" "sed must not leave .bak files in the UCM tree"

if check_ucm_pcm_index; then
    ok
else
    fail "check_ucm_pcm_index should pass after the fix"
fi

# The install persisted files are now correct; deleting one must still be
# reported as a failure (and not masked by stale-index warnings).
mv "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf" "$SANDBOX/missing.conf"
: > "$WARN_LOG"
if check_ucm_pcm_index; then
    fail "check_ucm_pcm_index should fail when a UCM file is missing"
else
    ok
fi
assert_contains "Missing UCM file" "$WARN_LOG" "--check should report a missing UCM file"
if grep -q "still contains" "$WARN_LOG"; then
    fail "the missing-file run must not be masked by stale-index warnings"
else
    ok
fi
mv "$SANDBOX/missing.conf" "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"

# A second run must be a no-op (same bytes, no new backups).
cp -a "$UCM_DST" "$SANDBOX/after-fix"
DRY_RUN=0 assert_success fix_ucm_pcm_index
for rel in "${FILES[@]}"; do
    assert_files_equal "$SANDBOX/after-fix/$rel" "$UCM_DST/$rel" "second run changed $rel"
done
assert_eq "${#FILES[@]}" "$(find "$SANDBOX/backups" -type f | wc -l)" "idempotent run must not create new backups"

# ---------------------------------------------------------------------------
# 4. Boundary: ,12 before ,2 must report the real stale index (2), not 1
# ---------------------------------------------------------------------------
printf 'A "hw:${CardId},12"\nB "hw:${CardId},2"\n' > "$SANDBOX/index.conf"
assert_eq "2" "$(ucm_pcm_index_of "$SANDBOX/index.conf")" "boundary-aware index extraction should ignore ,12"

# The real Chell Include-only fragment has no PCM index: it must be left
# untouched, not backed up, and accepted by --check.
setup_tree
DRY_RUN=0 assert_success fix_ucm_pcm_index
assert_eq 'Include.top.File "/Intel/avs/avs_nau8825/avs_nau8825-HiFi.conf"' "$(cat "$UCM_DST/$INCLUDE_FILE")" "Include-only UCM file was modified"
assert_eq "0" "$(find "$SANDBOX/backups" -type f -path "*$INCLUDE_FILE" | wc -l)" "Include-only UCM file must not be backed up"
if check_ucm_pcm_index; then
    ok
else
    fail "Include-only UCM files should not be treated as broken"
fi

# Empty/truncated UCM files are not valid Include-only fragments.
cp "$UCM_DST/$INCLUDE_FILE" "$SANDBOX/include-only.conf"
: > "$UCM_DST/$INCLUDE_FILE"
if check_ucm_pcm_index; then
    fail "empty UCM files must fail --check"
else
    ok
fi
cp "$SANDBOX/include-only.conf" "$UCM_DST/$INCLUDE_FILE"

# A literal but unexpected index (,3) must fail both --check and install.
printf 'CapturePCM "hw:${CardId},3"\n' > "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"
if check_ucm_pcm_index; then
    fail "unexpected PCM index ,3 must fail --check"
else
    ok
fi
if fix_ucm_pcm_index; then
    fail "fix_ucm_pcm_index should fail on an unexpected PCM index"
else
    ok
fi

# A missing required file must also fail fix (install must not claim success).
setup_tree
DRY_RUN=0 assert_success fix_ucm_pcm_index
rm "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"
if check_ucm_pcm_index; then
    fail "missing UCM file must fail --check"
else
    ok
fi
if fix_ucm_pcm_index; then
    fail "fix_ucm_pcm_index should fail when a required UCM file is missing"
else
    ok
fi

# ---------------------------------------------------------------------------
# 5. Legacy numbering (< 6.16 or obsolete_card_names=1): no rewrite
# ---------------------------------------------------------------------------
setup_tree
printf 'Y\n' > "$AVS_OBSOLETE_PARAM"
cp -a "$UCM_DST" "$SANDBOX/before-legacy"
if check_ucm_pcm_index; then
    ok
else
    fail "legacy ,1/,2 indices should be accepted when obsolete_card_names=1"
fi
DRY_RUN=0 assert_success fix_ucm_pcm_index
for rel in "${FILES[@]}"; do
    assert_files_equal "$SANDBOX/before-legacy/$rel" "$UCM_DST/$rel" "$rel must not be rewritten on legacy numbering"
done

# A patched file under legacy numbering is a mismatch and must be flagged by
# both --check and the installer (which cannot guess the right legacy index).
sed -i 's/,1"/,0"/' "$UCM_DST/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
if check_ucm_pcm_index; then
    fail "legacy numbering should flag a patched ,0 UCM file"
else
    ok
fi
if fix_ucm_pcm_index; then
    fail "fix_ucm_pcm_index should fail on a legacy/new mismatched UCM file"
else
    ok
fi

# Legacy numbering must also fail on missing files and unexpected indices.
setup_tree
printf 'Y\n' > "$AVS_OBSOLETE_PARAM"
rm "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"
if check_ucm_pcm_index; then
    fail "legacy --check should fail on a missing UCM file"
else
    ok
fi
if fix_ucm_pcm_index; then
    fail "legacy fix should fail on a missing UCM file"
else
    ok
fi
setup_tree
printf 'CapturePCM "hw:${CardId},3"\n' > "$UCM_DST/Intel/avs/avs_dmic/DMIC-4ch-HiFi.conf"
if check_ucm_pcm_index; then
    fail "legacy --check should fail on an unexpected PCM index"
else
    ok
fi
if fix_ucm_pcm_index; then
    fail "legacy fix should fail on an unexpected PCM index"
else
    ok
fi

# Kernel release fallback: 6.15 is legacy, 6.16 is new.
rm -f "$AVS_OBSOLETE_PARAM"
AVS_KERNEL_RELEASE="6.15.0"
setup_tree
if check_ucm_pcm_index; then
    ok
else
    fail "kernel 6.15 should use legacy numbering"
fi
AVS_KERNEL_RELEASE="6.16.0"
setup_tree
DRY_RUN=0 assert_success fix_ucm_pcm_index
for rel in "${FILES[@]}"; do
    write_expected "$rel"
    assert_files_equal "$SANDBOX/expected/$rel" "$UCM_DST/$rel" "kernel 6.16 must rewrite $rel to ,0 exactly"
done
if check_ucm_pcm_index; then
    ok
else
    fail "kernel 6.16 should use new numbering and the fix should pass --check"
fi

# ---------------------------------------------------------------------------
# 6. avs_numbering_mode() matrix: parameter wins, release fallback, overrides
# ---------------------------------------------------------------------------
rm -f "$AVS_OBSOLETE_PARAM"
: > "$AVS_CMDLINE_FILE"
rm -f "$AVS_MODPROBE_DIR"/*.conf 2> /dev/null || true
for rel in 5.15.0 6.9.0 6.15.0-38-generic; do
    assert_eq "legacy" "$(AVS_KERNEL_RELEASE="$rel" avs_numbering_mode)" "kernel $rel should be legacy"
done
for rel in 6.16.0 6.16.0-38-generic 6.17.2 7.0.0-38-generic 10.1.0; do
    assert_eq "new" "$(AVS_KERNEL_RELEASE="$rel" avs_numbering_mode)" "kernel $rel should be new"
done
assert_eq "legacy" "$(AVS_KERNEL_RELEASE="not-a-release" avs_numbering_mode)" "unparseable release should fall back to legacy"

for val in 1 Y yes on true; do
    printf '%s\n' "$val" > "$AVS_OBSOLETE_PARAM"
    assert_eq "legacy" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "obsolete_card_names=$val should mean legacy"
done
for val in 0 N no off false; do
    printf '%s\n' "$val" > "$AVS_OBSOLETE_PARAM"
    assert_eq "new" "$(AVS_KERNEL_RELEASE=5.15.0 avs_numbering_mode)" "obsolete_card_names=$val should mean new"
done
rm -f "$AVS_OBSOLETE_PARAM"

# Module not loaded yet: honor modprobe.d / kernel cmdline overrides.
printf 'options snd-soc-avs obsolete_card_names=1\n' > "$AVS_MODPROBE_DIR/avs.conf"
assert_eq "legacy" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "modprobe.d override should mean legacy"
printf 'options snd-soc-avs obsolete_card_names=YES\n' > "$AVS_MODPROBE_DIR/avs.conf"
assert_eq "legacy" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "modprobe.d uppercase value should mean legacy"
printf 'options snd-soc-avs obsolete_card_names=1\noptions snd-soc-avs obsolete_card_names=0\n' > "$AVS_MODPROBE_DIR/avs.conf"
assert_eq "new" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "last modprobe.d option should win (1 then 0)"
printf 'options snd-soc-avs obsolete_card_names=0\noptions snd-soc-avs obsolete_card_names=ON\n' > "$AVS_MODPROBE_DIR/avs.conf"
assert_eq "legacy" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "last modprobe.d option should win (0 then ON)"
printf 'options unrelated obsolete_card_names=1\n' > "$AVS_MODPROBE_DIR/avs.conf"
assert_eq "new" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "unrelated module option must be ignored"
printf '# options snd-soc-avs obsolete_card_names=1\n' > "$AVS_MODPROBE_DIR/avs.conf"
assert_eq "new" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "commented modprobe.d line must be ignored"
rm -f "$AVS_MODPROBE_DIR/avs.conf"

printf 'quiet snd-soc-avs.obsolete_card_names=TRUE\n' > "$AVS_CMDLINE_FILE"
assert_eq "legacy" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "kernel cmdline uppercase override should mean legacy"
printf 'snd-soc-avs.obsolete_card_names=0 snd-soc-avs.obsolete_card_names=1\n' > "$AVS_CMDLINE_FILE"
assert_eq "legacy" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "last cmdline override should win"
rm -f "$AVS_MODPROBE_DIR/avs.conf"
printf 'options snd-soc-avs obsolete_card_names=1\n' > "$AVS_MODPROBE_DIR/avs.conf"
printf 'snd-soc-avs.obsolete_card_names=0\n' > "$AVS_CMDLINE_FILE"
assert_eq "new" "$(AVS_KERNEL_RELEASE=7.0.0 avs_numbering_mode)" "cmdline should win over modprobe.d"
: > "$AVS_CMDLINE_FILE"
rm -f "$AVS_MODPROBE_DIR/avs.conf"

# ---------------------------------------------------------------------------
# 9. Package upgrade refresh: rollback restores the upgraded file, not v1
# ---------------------------------------------------------------------------
setup_tree
DRY_RUN=0 assert_success fix_ucm_pcm_index
upgraded="$UCM_DST/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
printf 'PlaybackPCM "hw:${CardId},1"\nUpgraded stock content\n' > "$upgraded"
DRY_RUN=0 assert_success fix_ucm_pcm_index
assert_eq "5" "$(find "$SANDBOX/backups" -type f | wc -l)" "package upgrade should create one refreshed backup"
set +e
rollback_component "audio" > "$SANDBOX/rollback-upgrade.out" 2>&1
upgrade_rc=$?
set -e
assert_eq "0" "$upgrade_rc" "rollback after package upgrade should succeed"
assert_contains "Upgraded stock content" "$upgraded" "rollback should restore the upgraded stock file"

# ---------------------------------------------------------------------------
# 10. Fallback symlink refresh: a package-provided replacement is backed up
# ---------------------------------------------------------------------------
setup_tree
mkdir -p "$UCM_DST/Intel/avs/avs_ssm4567" "$UCM_DST/Intel/avs/avs_nau8825" "$UCM_DST/Intel/avs/avs_dmic"
printf 'src\n' > "$UCM_DST/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"
printf 'src\n' > "$UCM_DST/Intel/avs/avs_nau8825/Hewlett_Packard-Chell-1.0.conf"
printf 'src\n' > "$UCM_DST/Intel/avs/avs_dmic/DMIC-2ch.conf"
DRY_RUN=0 assert_success fix_ucm_fallbacks
replaced="$UCM_DST/conf.d/avs_ssm4567/AVS I2S SSM4567.conf"
rm -f "$replaced"
printf 'PACKAGE PROVIDED FILE\n' > "$replaced"
DRY_RUN=0 assert_success fix_ucm_fallbacks
assert_eq "src" "$(cat "$replaced")" "fallback refresh should relink to the source"
if [ -L "$replaced" ]; then ok; else fail "fallback refresh should replace the package file with a symlink"; fi
set +e
rollback_component "audio" > "$SANDBOX/rollback-fallback.out" 2>&1
fallback_rc=$?
set -e
assert_eq "0" "$fallback_rc" "fallback rollback should succeed"
assert_contains "PACKAGE PROVIDED FILE" "$replaced" "fallback rollback should restore the package-provided file"

# ---------------------------------------------------------------------------
# 7. Uninstall without a manifest is an idempotent no-op (dry-run and real)
# ---------------------------------------------------------------------------
rm -f "$SANDBOX/manifest/install-manifest.json"
: > "$WARN_LOG"
: > "$DRYRUN_LOG"
DRY_RUN=1
if uninstall_audio > "$SANDBOX/uninstall.out" 2>&1; then
    ok
else
    fail "uninstall without a manifest should be a no-op success"
fi
assert_contains "No install manifest" "$WARN_LOG" "uninstall should warn about the missing manifest"
assert_eq "0" "$(grep -c 'Would restart' "$DRYRUN_LOG" || true)" "no restart should be scheduled without a manifest"

: > "$WARN_LOG"
: > "$SANDBOX/systemctl.log"
DRY_RUN=0
set +e
uninstall_audio > "$SANDBOX/uninstall-real.out" 2>&1
uninstall_rc=$?
set -e
assert_eq "0" "$uninstall_rc" "non-dry-run uninstall without a manifest should succeed"
if grep -q "Rollback complete" "$SANDBOX/uninstall-real.out"; then
    fail "non-dry-run uninstall must not claim success without a manifest"
else
    ok
fi
assert_eq "0" "$(wc -l < "$SANDBOX/systemctl.log")" "non-dry-run uninstall must not restart services without a manifest"

# A non-regular manifest is NOT absent: uninstall must fail loudly instead
# of claiming there was nothing to do (and must not restart services).
mkdir -p "$SANDBOX/manifest/install-manifest.json"
DRY_RUN=0
set +e
uninstall_audio > "$SANDBOX/uninstall-dir.out" 2>&1
uninstall_dir_rc=$?
set -e
if [ "$uninstall_dir_rc" -ne 0 ]; then
    ok
else
    fail "uninstall with a directory manifest should fail"
fi
if grep -q "Rollback complete" "$SANDBOX/uninstall-dir.out"; then
    fail "uninstall with a directory manifest must not claim success"
else
    ok
fi
rm -rf "$SANDBOX/manifest/install-manifest.json"

# A corrupt manifest must make rollback fail loudly, not print success.
printf '{invalid json\n' > "$SANDBOX/manifest/install-manifest.json"
set +e
rollback_component "audio" > "$SANDBOX/rollback-corrupt.out" 2>&1
corrupt_rc=$?
set -e
if [ "$corrupt_rc" -ne 0 ]; then
    ok
else
    fail "rollback_component should fail on a corrupt manifest"
fi
assert_contains "Rollback failed" "$SANDBOX/rollback-corrupt.out" "corrupt manifest should produce a rollback error"
rm -f "$SANDBOX/manifest/install-manifest.json"

# ---------------------------------------------------------------------------
# 8. Wiring: the fix and the check must stay reachable from the real CLI paths
# ---------------------------------------------------------------------------
if grep -qE '^[[:space:]]*if ! fix_ucm_pcm_index; then' "$INSTALLER"; then
    ok
else
    fail "install_audio no longer calls fix_ucm_pcm_index"
fi
if grep -qE '^[[:space:]]*check_ucm_pcm_index[[:space:]]*\|\|[[:space:]]*miss=1[[:space:]]*$' "$INSTALLER"; then
    ok
else
    fail "check_audio_status no longer fails on check_ucm_pcm_index"
fi
if grep -qE '^[[:space:]]*return "\$miss"[[:space:]]*$' "$INSTALLER"; then
    ok
else
    fail "check_audio_status no longer returns its accumulated miss status"
fi

# Functional install wiring: install_audio must call the fix (DRY_RUN keeps
# every other step inert; the real fix is replaced by a marker).
rm -f "$SANDBOX/install-fix-called" "$SANDBOX/install-bootsequence-called"
(
    check_dmi_board() { :; }
    syscheck_require_mutation_allowed() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    fix_ucm_fallbacks() { :; }
    fix_ucm_pcm_index() { printf 'called\n' > "$SANDBOX/install-fix-called"; }
    fix_ucm_ssm4567_bootsequence() { printf 'called\n' > "$SANDBOX/install-bootsequence-called"; }
    deploy_wireplumber() { :; }
    get_real_user() { id -un; }
    get_real_user_uid() { id -u; }
    DRY_RUN=1 install_audio > /dev/null 2>&1
) || fail "DRY_RUN install_audio failed unexpectedly"
if [ -f "$SANDBOX/install-fix-called" ]; then
    ok
else
    fail "install_audio did not call fix_ucm_pcm_index"
fi
if [ -f "$SANDBOX/install-bootsequence-called" ]; then
    ok
else
    fail "install_audio did not call fix_ucm_ssm4567_bootsequence"
fi

# A failed PCM index fix must abort install before BootSequence or WirePlumber deploy.
rm -f "$SANDBOX/deploy-after-pcm-fail" "$SANDBOX/boot-after-pcm-fail"
if (
    check_dmi_board() { :; }
    syscheck_require_mutation_allowed() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    fix_ucm_fallbacks() { :; }
    fix_ucm_pcm_index() { return 1; }
    fix_ucm_ssm4567_bootsequence() {
        : > "$SANDBOX/boot-after-pcm-fail"
        return 0
    }
    deploy_wireplumber() { : > "$SANDBOX/deploy-after-pcm-fail"; }
    get_real_user() { id -un; }
    get_real_user_uid() { id -u; }
    DRY_RUN=1 install_audio
) > /dev/null 2>&1; then
    fail "install_audio should abort when fix_ucm_pcm_index fails"
else
    ok
fi
if [ -e "$SANDBOX/boot-after-pcm-fail" ]; then
    fail "install_audio called fix_ucm_ssm4567_bootsequence after a PCM index failure"
else
    ok
fi
if [ -e "$SANDBOX/deploy-after-pcm-fail" ]; then
    fail "install_audio continued after a PCM index failure"
else
    ok
fi

# A failed fallback fix must abort before the PCM and BootSequence steps.
rm -f "$SANDBOX/pcm-after-fallback-fail" "$SANDBOX/boot-after-fallback-fail"
if (
    check_dmi_board() { :; }
    syscheck_require_mutation_allowed() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    fix_ucm_fallbacks() { return 1; }
    fix_ucm_pcm_index() { : > "$SANDBOX/pcm-after-fallback-fail"; }
    fix_ucm_ssm4567_bootsequence() {
        : > "$SANDBOX/boot-after-fallback-fail"
        return 0
    }
    deploy_wireplumber() { :; }
    get_real_user() { id -un; }
    get_real_user_uid() { id -u; }
    DRY_RUN=1 install_audio
) > /dev/null 2>&1; then
    fail "install_audio should abort when fix_ucm_fallbacks fails"
else
    ok
fi
if [ -e "$SANDBOX/pcm-after-fallback-fail" ]; then
    fail "install_audio continued to PCM step after a fallback failure"
else
    ok
fi
if [ -e "$SANDBOX/boot-after-fallback-fail" ]; then
    fail "install_audio called fix_ucm_ssm4567_bootsequence after a fallback failure"
else
    ok
fi

# A failed BootSequence fix must abort before deploy_wireplumber and print
# partial-install recovery instructions mentioning --uninstall and alsa-ucm-conf.
rm -f "$SANDBOX/deploy-after-boot-fail"
boot_fail_out="$SANDBOX/install-boot-fail.out"
if (
    check_dmi_board() { :; }
    syscheck_require_mutation_allowed() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    fix_ucm_fallbacks() { :; }
    fix_ucm_pcm_index() { :; }
    fix_ucm_ssm4567_bootsequence() { return 1; }
    deploy_wireplumber() { : > "$SANDBOX/deploy-after-boot-fail"; }
    get_real_user() { id -un; }
    get_real_user_uid() { id -u; }
    DRY_RUN=1 install_audio
) > "$boot_fail_out" 2>&1; then
    fail "install_audio should abort when fix_ucm_ssm4567_bootsequence fails"
else
    ok
fi
if [ -e "$SANDBOX/deploy-after-boot-fail" ]; then
    fail "install_audio continued to deploy_wireplumber after a BootSequence failure"
else
    ok
fi
assert_contains "--uninstall" "$boot_fail_out" "BootSequence abort should mention --uninstall recovery"
assert_contains "alsa-ucm-conf" "$boot_fail_out" "BootSequence abort should mention alsa-ucm-conf reinstall"

# Functional --check wiring: a failed PCM check must make check_audio_status
# return nonzero, and a passing one must not.
make_check_tree() {
    UCM_DST="$SANDBOX/check-ucm"
    WP_DST="$SANDBOX/check-wp"
    rm -rf "$UCM_DST" "$WP_DST"
    mkdir -p "$UCM_DST/conf.d" "$WP_DST"
    touch "$WP_DST/50-avs-chell.conf" "$WP_DST/50-disable-suspend.conf"
    local rel
    for rel in \
        "avs_ssm4567/AVS I2S SSM4567.conf" \
        "avs_ssm4567/avs_ssm4567.conf" \
        "avs_nau8825/AVS I2S NAU8825.conf" \
        "avs_nau8825/avs_nau8825.conf" \
        "avs_dmic/AVS DMIC.conf" \
        "avs_dmic/avs_dmic.conf" \
        "avs_hdaudio/AVS HDMI.conf" \
        "avs_hdaudio/avs_hdaudio.conf"; do
        mkdir -p "$UCM_DST/conf.d/$(dirname "$rel")"
        : > "$UCM_DST/conf.d/$rel"
    done
}
if (
    make_check_tree
    check_dmi_board() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    check_ucm_pcm_index() { return 1; }
    check_ucm_ssm4567_bootsequence() { return 0; }
    check_audio_status
) > /dev/null 2>&1; then
    fail "check_audio_status should fail when the PCM check fails"
else
    ok
fi
if (
    make_check_tree
    check_dmi_board() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    check_ucm_pcm_index() { return 0; }
    check_ucm_ssm4567_bootsequence() { return 0; }
    check_audio_status
) > /dev/null 2>&1; then
    ok
else
    fail "check_audio_status should pass when all UCM checks pass"
fi

# ---------------------------------------------------------------------------
# 11. SSM4567 BootSequence: Master Playback Volume 255 -> 191 (#90)
# ---------------------------------------------------------------------------
BOOT_REL="Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"
INFO_LOG="$SANDBOX/info.log"
AMIXER_LOG="$SANDBOX/amixer.log"
export AMIXER_LOG

assert_not_contains() {
    # $1=needle $2=file $3=message
    if grep -qF -- "$1" "$2"; then
        fail "$3 (unexpected: $1)"
    else
        ok
    fi
}

assert_no_boot_leftovers() {
    # $1=label
    local leftovers
    leftovers="$(find "$UCM_DST" \( -name '*.bak' -o -name '*.tmp.*' \) | wc -l)"
    assert_eq "0" "$leftovers" "$1 must leave no .bak or .tmp.* files in UCM tree"
}

write_boot_fixture() {
    # $1=Left Master value $2=Right Master value — real upstream structure.
    mkdir -p "$UCM_DST/$(dirname "$BOOT_REL")"
    cat > "$UCM_DST/$BOOT_REL" << EOF
Syntax 6

SectionUseCase."HiFi" {
    File "/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
    Comment "Play HiFi quality Music"
}

BootSequence [
    cset "name='Left Master Playback Volume' $1"
    cset "name='Right Master Playback Volume' $2"
]
EOF
}

write_boot_expected() {
    # $1=optional Left (default 191) $2=optional Right (default 191)
    local lv="${1:-191}" rv="${2:-191}"
    mkdir -p "$SANDBOX/expected/$(dirname "$BOOT_REL")"
    cat > "$SANDBOX/expected/$BOOT_REL" << EOF
Syntax 6

SectionUseCase."HiFi" {
    File "/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
    Comment "Play HiFi quality Music"
}

BootSequence [
    cset "name='Left Master Playback Volume' $lv"
    cset "name='Right Master Playback Volume' $rv"
]
EOF
}

reset_boot_sandbox() {
    setup_tree
    rm -f "$AVS_OBSOLETE_PARAM"
    : > "$INFO_LOG"
    : > "$AMIXER_LOG"
    AVS_KERNEL_RELEASE="7.0.0"
    mkdir -p "$SANDBOX/expected/$(dirname "$BOOT_REL")"
    write_boot_fixture 255 255
}

boot_backup_count() {
    find "$SANDBOX/backups" -type f | wc -l
}

boot_manifest_count() {
    if [ ! -f "$SANDBOX/manifest/install-manifest.json" ]; then
        printf '%s\n' "0"
        return 0
    fi
    python3 - "$SANDBOX/manifest/install-manifest.json" "$UCM_DST/$BOOT_REL" << 'PY'
import json, sys
data = json.load(open(sys.argv[1]))
print(sum(1 for r in data.get("records", []) if r.get("target") == sys.argv[2]))
PY
}

assert_cmp_files() {
    # $1=expected file $2=actual file $3=message (byte-exact via cmp)
    if cmp -s "$1" "$2"; then
        ok
    else
        fail "$3"
    fi
}

assert_boot_rejected() {
    # $1=label [$2=optional expected detail needle]
    # Asserts real fix fails closed (no write, no backup, no manifest change,
    # no leftover temps), check fails advising alsa-ucm-conf (never claiming
    # --install patches it), and dry-run does not modify or preview a rewrite.
    local label="$1" needle="${2:-}" before="$SANDBOX/boot-reject-before.conf" backups_before manifest_before
    cp -a "$UCM_DST/$BOOT_REL" "$before"
    backups_before="$(boot_backup_count)"
    manifest_before="$(boot_manifest_count)"

    : > "$WARN_LOG"
    DRY_RUN=0
    if fix_ucm_ssm4567_bootsequence; then
        fail "$label: fix should fail closed"
    else
        ok
    fi
    assert_cmp_files "$before" "$UCM_DST/$BOOT_REL" "$label: fix must leave file byte-exact untouched"
    assert_eq "$backups_before" "$(boot_backup_count)" "$label: fix must not create a backup"
    assert_eq "$manifest_before" "$(boot_manifest_count)" "$label: fix must not modify manifest"
    assert_contains "alsa-ucm-conf" "$WARN_LOG" "$label: fix warning should advise reinstalling alsa-ucm-conf"
    assert_not_contains "to patch to 191" "$WARN_LOG" "$label: fix warning must not claim --install patches it"
    if [ -n "$needle" ]; then assert_contains "$needle" "$WARN_LOG" "$label: fix warning should contain '$needle'"; fi
    assert_no_boot_leftovers "$label (fix)"

    : > "$WARN_LOG"
    if check_ucm_ssm4567_bootsequence; then
        fail "$label: check should fail closed"
    else
        ok
    fi
    assert_contains "alsa-ucm-conf" "$WARN_LOG" "$label: check warning should advise reinstalling alsa-ucm-conf"
    assert_not_contains "to patch to 191" "$WARN_LOG" "$label: check warning must not claim --install patches it"
    if [ -n "$needle" ]; then assert_contains "$needle" "$WARN_LOG" "$label: check warning should contain '$needle'"; fi

    : > "$WARN_LOG"
    : > "$DRYRUN_LOG"
    DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
    assert_cmp_files "$before" "$UCM_DST/$BOOT_REL" "$label: dry-run must leave file byte-exact untouched"
    assert_eq "$backups_before" "$(boot_backup_count)" "$label: dry-run must not create a backup"
    assert_eq "$manifest_before" "$(boot_manifest_count)" "$label: dry-run must not modify manifest"
    assert_eq "0" "$(wc -c < "$DRYRUN_LOG")" "$label: dry-run must not log a rewrite preview"
    assert_contains "alsa-ucm-conf" "$WARN_LOG" "$label: dry-run warning should advise reinstalling alsa-ucm-conf"
    assert_not_contains "to patch to 191" "$WARN_LOG" "$label: dry-run warning must not claim --install patches it"
    assert_no_boot_leftovers "$label (dry-run)"
}

assert_boot_patched() {
    # $1=label $2=expected file — asserts fix patches byte-exact with +1
    # backup (matching pre-fix bytes), +1 manifest record, mv -fT before
    # fsync-dir, and no leftovers.
    local label="$1" expected="$2" before="$SANDBOX/boot-patch-before.conf" backups_before manifest_before boot_backup
    cp -a "$UCM_DST/$BOOT_REL" "$before"
    backups_before="$(boot_backup_count)"
    manifest_before="$(boot_manifest_count)"
    : > "$MV_LOG"
    : > "$SUDO_ORDER_LOG"
    DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    assert_cmp_files "$expected" "$UCM_DST/$BOOT_REL" "$label: patched bytes must match expected verbatim"
    if grep -qE '(^|[[:space:]])-fT([[:space:]]|$)' "$MV_LOG"; then
        ok
    else
        fail "$label: atomic replace must pass standalone -fT flag to mv"
    fi
    assert_eq $'mv-fT\nfsync-dir' "$(cat "$SUDO_ORDER_LOG")" "$label: fsync-dir must run right after mv -fT"
    assert_eq "$((backups_before + 1))" "$(boot_backup_count)" "$label: should create exactly one backup"
    boot_backup="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
    assert_cmp_files "$before" "$boot_backup" "$label: backup must hold pre-fix bytes verbatim"
    assert_eq "$((manifest_before + 1))" "$(boot_manifest_count)" "$label: should add exactly one manifest record"
    assert_no_boot_leftovers "$label"
    : > "$WARN_LOG"
    assert_success check_ucm_ssm4567_bootsequence
    assert_eq "0" "$(wc -l < "$WARN_LOG")" "$label: check after patch must emit no warnings"
}

assert_eq "$UCM_DST/$BOOT_REL" "$(ucm_ssm4567_bootsequence_file)" "BootSequence helper must print the canonical Intel path"
if grep -qE '^[[:space:]]*if ! fix_ucm_ssm4567_bootsequence; then' "$INSTALLER"; then
    ok
else
    fail "install_audio no longer calls fix_ucm_ssm4567_bootsequence"
fi
if grep -qE '^[[:space:]]*check_ucm_ssm4567_bootsequence[[:space:]]*\|\|[[:space:]]*miss=1[[:space:]]*$' "$INSTALLER"; then
    ok
else
    fail "check_audio_status no longer fails on check_ucm_ssm4567_bootsequence"
fi

# a) Basic 255 -> 191 on upstream structure, manifest metadata, mode preservation (0640 & 0664).
reset_boot_sandbox
chmod 0640 "$UCM_DST/$BOOT_REL"
write_boot_expected
assert_boot_patched "upstream 255->191" "$SANDBOX/expected/$BOOT_REL"
assert_eq "640" "$(stat -c '%a' "$UCM_DST/$BOOT_REL")" "BootSequence patch must preserve file mode 0640"
reset_boot_sandbox
chmod 0664 "$UCM_DST/$BOOT_REL"
write_boot_expected
assert_boot_patched "upstream 255->191 mode 0664" "$SANDBOX/expected/$BOOT_REL"
assert_eq "664" "$(stat -c '%a' "$UCM_DST/$BOOT_REL")" "BootSequence patch must preserve file mode 0664 (fchmod overrides umask 022)"
if printf '%s\n' "$_SSM4567_BOOTSEQUENCE_PY" | grep -qF "os.fsync(fd)" \
    && printf '%s\n' "$_SSM4567_BOOTSEQUENCE_PY" | grep -qF "os.fchown("; then
    ok
else
    fail "BootSequence Python transform must call os.fsync(fd) and os.fchown("
fi
if [ "$(id -u)" -eq 0 ]; then
    reset_boot_sandbox
    chown 65534:65534 "$UCM_DST/$BOOT_REL"
    write_boot_expected
    assert_boot_patched "upstream 255->191 ownership" "$SANDBOX/expected/$BOOT_REL"
    assert_eq "65534:65534" "$(stat -c '%u:%g' "$UCM_DST/$BOOT_REL")" "BootSequence patch must preserve uid:gid via fchown"
fi
assert_eq "ok" "$(
    python3 - "$SANDBOX/manifest/install-manifest.json" "$UCM_DST/$BOOT_REL" << 'PY'
import json, sys
data = json.load(open(sys.argv[1]))
records = [r for r in data.get("records", []) if r.get("target") == sys.argv[2]]
if len(records) != 1:
    print(f"boot record count {len(records)} != 1", file=sys.stderr)
    sys.exit(1)
r = records[0]
if r.get("component") != "audio" or r.get("was_existing") is not True:
    print("boot record component/was_existing mismatch", file=sys.stderr)
    sys.exit(1)
print("ok")
PY
)" "manifest must list the BootSequence file as component audio/existing"

# b) Dry run: logs rewrite preview, leaves file/backup/manifest untouched;
#    corrupt manifest emits dry-run warning on stale target.
reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-before-dry.conf"
boot_backups_before="$(boot_backup_count)"
boot_manifest_before="$(boot_manifest_count)"
: > "$DRYRUN_LOG"
DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
assert_contains "Would rewrite top-level BootSequence Left/Right Master Playback Volume 255 -> 191" "$DRYRUN_LOG" "dry-run must preview affected sides"
assert_cmp_files "$SANDBOX/boot-before-dry.conf" "$UCM_DST/$BOOT_REL" "dry-run must not modify target"
assert_eq "$boot_backups_before" "$(boot_backup_count)" "dry-run must not create backups"
assert_eq "$boot_manifest_before" "$(boot_manifest_count)" "dry-run must not create manifest"
printf '{bad json\n' > "$SANDBOX/manifest/install-manifest.json"
cp -a "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/corrupt-manifest.before"
: > "$WARN_LOG"
DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
assert_contains "corrupt or unreadable" "$WARN_LOG" "stale dry-run with corrupt manifest must warn"
assert_cmp_files "$SANDBOX/boot-before-dry.conf" "$UCM_DST/$BOOT_REL" "stale dry-run corrupt manifest must leave target untouched"
assert_eq "0" "$(boot_backup_count)" "stale dry-run corrupt manifest must not create backups"
assert_cmp_files "$SANDBOX/corrupt-manifest.before" "$SANDBOX/manifest/install-manifest.json" "stale dry-run corrupt manifest must leave manifest untouched"
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then
    fail "stale real fix with corrupt manifest should fail closed"
else
    ok
fi
assert_cmp_files "$SANDBOX/boot-before-dry.conf" "$UCM_DST/$BOOT_REL" "corrupt manifest must leave stale file untouched"
assert_eq "0" "$(boot_backup_count)" "stale real fix corrupt manifest must not create backups"
assert_cmp_files "$SANDBOX/corrupt-manifest.before" "$SANDBOX/manifest/install-manifest.json" "stale real fix corrupt manifest must leave manifest untouched"

#    Also test corrupt manifest on an ok target under DRY_RUN=1 and DRY_RUN=0.
reset_boot_sandbox
write_boot_fixture 191 191
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-ok-corrupt.conf"
printf '{bad json\n' > "$SANDBOX/manifest/install-manifest.json"
cp -a "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/corrupt-ok-manifest.before"
: > "$WARN_LOG"
DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
assert_contains "manifest corrupt" "$WARN_LOG" "ok dry-run with corrupt manifest must warn"
assert_cmp_files "$SANDBOX/boot-ok-corrupt.conf" "$UCM_DST/$BOOT_REL" "ok dry-run corrupt manifest must leave target untouched"
assert_eq "0" "$(boot_backup_count)" "ok dry-run corrupt manifest must not create backups"
assert_cmp_files "$SANDBOX/corrupt-ok-manifest.before" "$SANDBOX/manifest/install-manifest.json" "ok dry-run corrupt manifest must leave manifest untouched"
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then
    fail "ok real fix with corrupt manifest should fail closed"
else
    ok
fi
assert_contains "manifest corrupt" "$WARN_LOG" "ok real fix with corrupt manifest must warn"
assert_cmp_files "$SANDBOX/boot-ok-corrupt.conf" "$UCM_DST/$BOOT_REL" "ok real fix corrupt manifest must leave target untouched"
assert_eq "0" "$(boot_backup_count)" "ok real fix corrupt manifest must not create backups"
assert_cmp_files "$SANDBOX/corrupt-ok-manifest.before" "$SANDBOX/manifest/install-manifest.json" "ok real fix corrupt manifest must leave manifest untouched"

# c) Legacy numbering (obsolete_card_names=1) still patches 255 -> 191.
reset_boot_sandbox
printf 'Y\n' > "$AVS_OBSOLETE_PARAM"
assert_eq "legacy" "$(avs_numbering_mode)" "obsolete_card_names=1 should select legacy numbering"
write_boot_expected
assert_boot_patched "legacy numbering 255->191" "$SANDBOX/expected/$BOOT_REL"

# d) Scope & byte-exact non-target preservation.
#    - Commented-only 191/191 -> malformed (missing), NOT ok!
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    # cset "name='Left Master Playback Volume' 191"
    # cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "commented-only 191/191" "missing Left and Right"

#    - Active 191/191 + commented 255 -> ok, comment untouched byte-exact!
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    # cset "name='Left Master Playback Volume' 255"
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-comment-ok.conf"
assert_success check_ucm_ssm4567_bootsequence
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_cmp_files "$SANDBOX/boot-comment-ok.conf" "$UCM_DST/$BOOT_REL" "active 191 with commented 255 must stay untouched"
assert_eq "0" "$(boot_backup_count)" "active 191 with commented 255 must not create backup"

#    - Active 255/255 + commented 255 -> stale, patches ONLY active lines!
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    # cset "name='Left Master Playback Volume' 255"
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
]
EOF
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    # cset "name='Left Master Playback Volume' 255"
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_patched "active 255 with commented 255" "$SANDBOX/expected/$BOOT_REL"

#    - EnableSequence, DisableSequence, SectionVerb, SectionDevice decoys preserved byte-exact
#      when top-level BootSequence is present, and rejected when top-level BootSequence is absent.
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
SectionVerb."HiFi" {
    EnableSequence [
        cset "name='Left Master Playback Volume' 255"
    ]
    DisableSequence [
        cset "name='Right Master Playback Volume' 255"
    ]
}
SectionDevice."Speaker" {
    EnableSequence [
        cset "name='Left Master Playback Volume' 255"
    ]
}
BootSequence [
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
    cset "name='Aux Left Master Playback Volume' 255"
    cset "name='Headphone Left Master Playback Volume' 255"
    cset "name='Foo Right Master Playback Volume' 255"
    cset "name='Master Playback Volume' 255"
    cset "name='Mic Volume' 255"
    cset "name='Headphone Volume' 63"
]
EOF
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
Syntax 6
SectionVerb."HiFi" {
    EnableSequence [
        cset "name='Left Master Playback Volume' 255"
    ]
    DisableSequence [
        cset "name='Right Master Playback Volume' 255"
    ]
}
SectionDevice."Speaker" {
    EnableSequence [
        cset "name='Left Master Playback Volume' 255"
    ]
}
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
    cset "name='Aux Left Master Playback Volume' 255"
    cset "name='Headphone Left Master Playback Volume' 255"
    cset "name='Foo Right Master Playback Volume' 255"
    cset "name='Master Playback Volume' 255"
    cset "name='Mic Volume' 255"
    cset "name='Headphone Volume' 63"
]
EOF
assert_boot_patched "non-BootSequence sections and decoys preserved" "$SANDBOX/expected/$BOOT_REL"

for sec in EnableSequence DisableSequence; do
    reset_boot_sandbox
    cat > "$UCM_DST/$BOOT_REL" << EOF
Syntax 6
SectionVerb."HiFi" {
    $sec [
        cset "name='Left Master Playback Volume' 191"
        cset "name='Right Master Playback Volume' 191"
    ]
}
EOF
    assert_boot_rejected "$sec-only 191/191" "missing Left and Right"
done

#    - FixedBootSequence: unrelated = ok, nested [ [ ] ] = ok (no hang),
#      Left/Right = malformed, iface=MIXER Left = malformed.
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
FixedBootSequence [
    cset "name='Aux Volume' 1"
]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_success check_ucm_ssm4567_bootsequence

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
FixedBootSequence [ [ ] ]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
timeout 5 bash -c 'source "$1"; UCM_DST="$2"; check_ucm_ssm4567_bootsequence' _ "$INSTALLER" "$UCM_DST" > /dev/null 2>&1
assert_eq "0" "$?" "FixedBootSequence nested brackets must succeed without hang"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
FixedBootSequence [
    cset "name='Left Master Playback Volume' 255"
]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "FixedBootSequence targeting Left" "FixedBootSequence"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
FixedBootSequence [ cset iface=MIXER,name='Left Master Playback Volume' 255 ]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "FixedBootSequence iface=MIXER targeting Left" "FixedBootSequence"

#    - If inside/wrapping BootSequence, duplicate top-level BootSequence.
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    If.foo {
        Condition { Type Always }
        True {
            cset "name='Left Master Playback Volume' 255"
        }
    }
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "If inside BootSequence" "If block inside BootSequence"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
If.foo {
    Condition { Type Always }
    True {
        BootSequence [
            cset "name='Left Master Playback Volume' 255"
            cset "name='Right Master Playback Volume' 255"
        ]
    }
}
EOF
assert_boot_rejected "If wrapping BootSequence" "nested BootSequence"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
BootSequence [
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
]
EOF
assert_boot_rejected "duplicate top-level BootSequence" "duplicate BootSequence"

#    - cset-tlv/cset-bin-file/Define.X benign forms vs Define.X "a" BootSequence/FixedBootSequence.
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
Define.X BootSequence
Define.Y = If.foo
BootSequence [
    cset-tlv "foo" cset "name='Left Master Playback Volume' 191"
    cset-bin-file "foo" cset "name='Right Master Playback Volume' 191"
    cset-tlv "cset"
]
EOF
assert_success check_ucm_ssm4567_bootsequence

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
Define.X "a" BootSequence [
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
]
EOF
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
Syntax 6
Define.X "a" BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_patched "Define.X \"a\" BootSequence is caught and patched" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
Define.X "a" BootSequence [
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "Define.X \"a\" BootSequence + duplicate BootSequence" "duplicate BootSequence"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
Define.X "a" FixedBootSequence [
    cset "name='Left Master Playback Volume' 255"
]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "Define.X \"a\" FixedBootSequence" "FixedBootSequence"

#    - Non-cset verbs targeting Left/Right inside BootSequence.
for badverb in csetx cset-bad exec; do
    reset_boot_sandbox
    cat > "$UCM_DST/$BOOT_REL" << EOF
Syntax 6
BootSequence [
    $badverb "name='Left Master Playback Volume' 255"
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
    assert_boot_rejected "$badverb targeting Left" "malformed"
done

# e) Strict token & syntax validation (every invalid token/syntax fails closed).
for badval in "191,255" "255,255" "191dB" "255foo" "191%" "0xff" "-255" "0255" "0" "200" "2550" "1910" "bogus"; do
    reset_boot_sandbox
    write_boot_fixture "$badval" 255
    assert_boot_rejected "bad Left token '$badval'" "unexpected Left value"
done

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    cset ""
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_success check_ucm_ssm4567_bootsequence
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    cset "name='Left Master Playback Volume' "
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "empty Left value" "missing or improperly separated Left value"

for case_name in \
    double_quoted_name \
    unquoted_cset \
    unquoted_iface \
    glued_trailing_junk \
    octal_name \
    octal_quote \
    quoted_fixedbs \
    escaped_fixedbs \
    trailing_token_inside \
    trailing_token_outside \
    unclosed_bs \
    unclosed_quote; do
    reset_boot_sandbox
    case "$case_name" in
        double_quoted_name)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name=\"Left Master Playback Volume\" 255"
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        unquoted_cset)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset name='Left Master Playback Volume' 255
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        unquoted_iface)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset iface=MIXER,name='Left Master Playback Volume' 255
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        glued_trailing_junk)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255"junk
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        octal_name)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "\156ame='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        octal_quote)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name=\047Left Master Playback Volume\047 255"
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        quoted_fixedbs)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
"FixedBootSequence" [
    cset "name='Aux Volume' 1"
]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        escaped_fixedbs)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
"\x46ixedBootSequence" [
    cset "name='Aux Volume' 1"
]
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        trailing_token_inside)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191 255"
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        trailing_token_outside)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191" 255
    cset "name='Right Master Playback Volume' 191"
]
EOF
            ;;
        unclosed_bs)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
EOF
            ;;
        unclosed_quote)
            cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255
    cset "name='Right Master Playback Volume' 255"
]
EOF
            ;;
    esac
    assert_boot_rejected "syntax:$case_name"
done

#    - Extra parser cases: quoted/escaped BootSequence, quoted cset, unclosed FixedBootSequence,
#      line-spliced target value, plus valid cset =, semicolon-separated, and trailing #comments.
for extra_bad in quoted_bootsequence escaped_bootsequence quoted_cset unclosed_fixedbs line_spliced; do
    reset_boot_sandbox
    case "$extra_bad" in
        quoted_bootsequence)
            printf '"BootSequence" [\n    cset "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$UCM_DST/$BOOT_REL"
            ;;
        escaped_bootsequence)
            printf '"\\x42ootSequence" [\n    cset "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$UCM_DST/$BOOT_REL"
            ;;
        quoted_cset)
            printf 'BootSequence [\n    "cset" "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$UCM_DST/$BOOT_REL"
            ;;
        unclosed_fixedbs)
            printf 'FixedBootSequence [\n    cset "name='\''Aux Volume'\'' 1"\n' > "$UCM_DST/$BOOT_REL"
            ;;
        line_spliced)
            printf 'BootSequence [\n    cset "name='\''Left Master Playback Volume'\'' 2\\\n55"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$UCM_DST/$BOOT_REL"
            ;;
    esac
    assert_boot_rejected "syntax:$extra_bad"
done

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    cset = "name='Left Master Playback Volume' 191" # spaced comment
    cset "name='Right Master Playback Volume' 191"#glued comment
]
EOF
assert_success check_ucm_ssm4567_bootsequence

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    cset = "name='Left Master Playback Volume' 255" ; cset "name='Right Master Playback Volume' 255"#glued
]
EOF
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
Syntax 6
BootSequence [
    cset = "name='Left Master Playback Volume' 191" ; cset "name='Right Master Playback Volume' 191"#glued
]
EOF
assert_boot_patched "cset =, semicolon-separated, and glued #comment" "$SANDBOX/expected/$BOOT_REL"

#    - Valid + malformed coexistence (multi-line & same-line, both orders)
for combo in "255:200" "200:255" "200:191" "191:200"; do
    IFS=: read -r a b <<< "$combo"
    reset_boot_sandbox
    cat > "$UCM_DST/$BOOT_REL" << EOF
BootSequence [
    cset "name='Left Master Playback Volume' $a"
    cset "name='Left Master Playback Volume' $b"
    cset "name='Right Master Playback Volume' 191"
]
EOF
    assert_boot_rejected "multi-line Left $a then $b" "unexpected Left value '200'"
done

#    - Binary NUL byte rejected
reset_boot_sandbox
printf 'BootSequence [\n    # bin\000byte\n    cset "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$UCM_DST/$BOOT_REL"
assert_boot_rejected "binary NUL byte" "contains NUL/binary bytes"

# f) Whitespace, line endings, non-UTF-8 bytes, and same-line duplicates.
reset_boot_sandbox
printf 'BootSequence [\n\tcset "name='\''Left Master Playback Volume'\''\t255"\n\tcset "name='\''Right Master Playback Volume'\''   255"\n]\n' > "$UCM_DST/$BOOT_REL"
printf 'BootSequence [\n\tcset "name='\''Left Master Playback Volume'\''\t191"\n\tcset "name='\''Right Master Playback Volume'\''   191"\n]\n' > "$SANDBOX/expected/$BOOT_REL"
assert_boot_patched "exact tab and multi-space preservation" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
python3 - "$UCM_DST/$BOOT_REL" "$SANDBOX/expected/$BOOT_REL" << 'PY'
import sys
src = (
    b"Syntax 6\r\n"
    b"# raw comment \xff\xfe\r"
    b"BootSequence [\r\n"
    b"    cset \"name='Left Master Playback Volume' 255\"\r\n"
    b"    cset \"name='Right Master Playback Volume' 255\"\r\n"
    b"]"
)
exp = src.replace(b" 255\"", b" 191\"")
open(sys.argv[1], "wb").write(src)
open(sys.argv[2], "wb").write(exp)
PY
assert_boot_patched "CRLF, missing trailing newline, bare CR, non-UTF-8 comment" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255" cset "name='Right Master Playback Volume' 255"
]
EOF
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191" cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_patched "same-line Left 255 + Right 255" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255" cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 191"
]
EOF
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191" cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_patched "same-line Left 255 + Left 255" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 255" cset "name='Right Master Playback Volume' 191"
]
EOF
: > "$WARN_LOG"
if check_ucm_ssm4567_bootsequence; then fail "same-line Right 255+191 should fail check"; else ok; fi
assert_contains "sets Right Master Playback Volume to 255" "$WARN_LOG" "same-line Right 255+191 check should name Right"
cat > "$SANDBOX/expected/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191" cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_patched "same-line Right 255+191" "$SANDBOX/expected/$BOOT_REL"

for rpair in "200:191" "191:200"; do
    IFS=: read -r ra rb <<< "$rpair"
    reset_boot_sandbox
    cat > "$UCM_DST/$BOOT_REL" << EOF
BootSequence [
    cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' $ra" cset "name='Right Master Playback Volume' $rb"
]
EOF
    assert_boot_rejected "same-line Right $ra+$rb" "unexpected Right value '200'"
done

# g) Symmetric Right-channel coverage & malformed beats stale.
reset_boot_sandbox
write_boot_fixture 191 255
: > "$WARN_LOG"
if check_ucm_ssm4567_bootsequence; then fail "Left 191/Right 255 should fail check"; else ok; fi
assert_contains "sets Right Master Playback Volume to 255" "$WARN_LOG" "191/255 check should name Right"
assert_not_contains "sets Left/Right" "$WARN_LOG" "191/255 check must not blame Left"
write_boot_expected
assert_boot_patched "Left 191 / Right 255" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
write_boot_fixture 255 191
: > "$WARN_LOG"
if check_ucm_ssm4567_bootsequence; then fail "Left 255/Right 191 should fail check"; else ok; fi
assert_contains "sets Left Master Playback Volume to 255" "$WARN_LOG" "255/191 check should name Left"
write_boot_expected
assert_boot_patched "Left 255 / Right 191" "$SANDBOX/expected/$BOOT_REL"

reset_boot_sandbox
write_boot_fixture 191 200
assert_boot_rejected "Left 191 / Right 200" "unexpected Right value '200'"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Right Master Playback Volume' 191"
]
EOF
assert_boot_rejected "missing Left (only Right=191)" "missing Left"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 191"
]
EOF
assert_boot_rejected "missing Right (only Left=191)" "missing Right"

reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255"
]
EOF
assert_boot_rejected "malformed beats stale (Left=255, missing Right)" "missing Right"

reset_boot_sandbox
write_boot_fixture 255 200
assert_boot_rejected "malformed beats stale (Left=255, Right=200)" "unexpected Right value '200'"

reset_boot_sandbox
printf 'Syntax 6\nSectionUseCase."HiFi" {\n    File "x"\n}\n' > "$UCM_DST/$BOOT_REL"
assert_boot_rejected "non-empty file with neither element" "missing Left and Right"

# h) File guards & failure paths: missing, empty, symlink, dir, FIFO,
#    unreadable file/grandparent, python3 unavailable, backup fail, RO dir.
reset_boot_sandbox
rm "$UCM_DST/$BOOT_REL"
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then fail "missing file should fail fix"; else ok; fi
assert_contains "alsa-ucm-conf" "$WARN_LOG" "missing file should advise reinstalling alsa-ucm-conf"
DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
if [ ! -e "$UCM_DST/$BOOT_REL" ]; then ok; else fail "missing file must not be created"; fi
assert_eq "0" "$(boot_backup_count)" "missing file must not create backup"

reset_boot_sandbox
: > "$UCM_DST/$BOOT_REL"
assert_boot_rejected "empty file" "empty ("

reset_boot_sandbox
rm -f "$UCM_DST/$BOOT_REL"
cat > "$SANDBOX/symlink-target.conf" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255"
    cset "name='Right Master Playback Volume' 255"
]
EOF
cp -a "$SANDBOX/symlink-target.conf" "$SANDBOX/symlink-target.before"
ln -s "$SANDBOX/symlink-target.conf" "$UCM_DST/$BOOT_REL"
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then fail "symlink target should fail fix"; else ok; fi
if [ -L "$UCM_DST/$BOOT_REL" ]; then ok; else fail "symlink must remain a symlink"; fi
assert_cmp_files "$SANDBOX/symlink-target.before" "$SANDBOX/symlink-target.conf" "symlink target must stay untouched"
assert_eq "0" "$(boot_backup_count)" "symlink must not create backup"
assert_eq "0" "$(boot_manifest_count)" "symlink must not modify manifest"
assert_contains "symlink" "$WARN_LOG" "symlink warning should mention symlink"
assert_contains "alsa-ucm-conf" "$WARN_LOG" "symlink warning should advise reinstalling alsa-ucm-conf"
: > "$WARN_LOG"
if check_ucm_ssm4567_bootsequence; then fail "symlink target should fail check"; else ok; fi
assert_contains "symlink" "$WARN_LOG" "symlink check warning should mention symlink"

reset_boot_sandbox
rm -f "$UCM_DST/$BOOT_REL"
mkdir -p "$UCM_DST/$BOOT_REL"
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then fail "directory target should fail fix"; else ok; fi
assert_contains "not a regular file" "$WARN_LOG" "directory target warning should report non-regular"
assert_contains "alsa-ucm-conf" "$WARN_LOG" "directory target warning should advise reinstalling alsa-ucm-conf"
assert_eq "0" "$(boot_backup_count)" "directory target must not create backup"
assert_eq "0" "$(boot_manifest_count)" "directory target must not modify manifest"
: > "$WARN_LOG"
if check_ucm_ssm4567_bootsequence; then fail "directory target should fail check"; else ok; fi
assert_contains "not a regular file" "$WARN_LOG" "directory check warning should report non-regular"
rmdir "$UCM_DST/$BOOT_REL"

reset_boot_sandbox
rm -f "$UCM_DST/$BOOT_REL"
mkfifo "$UCM_DST/$BOOT_REL"
fifo_rc=0
set +e
timeout 5 bash -c 'source "$1"; UCM_DST="$2"; CROS_ENABLEMENT_BACKUP_DIR="$3"; CROS_ENABLEMENT_MANIFEST_DIR="$4"; DRY_RUN=0; fix_ucm_ssm4567_bootsequence' _ "$INSTALLER" "$UCM_DST" "$SANDBOX/backups" "$SANDBOX/manifest" > "$SANDBOX/fifo.out" 2>&1
fifo_rc=$?
set -e
if [ "$fifo_rc" -ne 124 ] && [ "$fifo_rc" -ne 0 ]; then ok; else fail "FIFO target must fail promptly without hang (rc=$fifo_rc)"; fi
assert_contains "not a regular file" "$SANDBOX/fifo.out" "FIFO target warning should report non-regular"
assert_eq "0" "$(boot_backup_count)" "FIFO target must not create backup"
assert_eq "0" "$(boot_manifest_count)" "FIFO target must not modify manifest"
: > "$WARN_LOG"
if timeout 5 bash -c 'source "$1"; UCM_DST="$2"; check_ucm_ssm4567_bootsequence' _ "$INSTALLER" "$UCM_DST" > "$SANDBOX/fifo-check.out" 2>&1; then
    fail "FIFO target should fail check"
else
    ok
fi
assert_contains "not a regular file" "$SANDBOX/fifo-check.out" "FIFO check warning should report non-regular"
rm -f "$UCM_DST/$BOOT_REL"

if [ "$(id -u)" -ne 0 ]; then
    reset_boot_sandbox
    chmod 000 "$UCM_DST/$BOOT_REL"
    : > "$WARN_LOG"
    DRY_RUN=0
    if fix_ucm_ssm4567_bootsequence; then fail "unreadable file should fail fix"; else ok; fi
    assert_contains "unreadable" "$WARN_LOG" "unreadable file warning should mention unreadable"
    assert_contains "alsa-ucm-conf" "$WARN_LOG" "unreadable file warning should advise reinstalling alsa-ucm-conf"
    assert_eq "0" "$(boot_backup_count)" "unreadable file must not create backup"
    assert_eq "0" "$(boot_manifest_count)" "unreadable file must not modify manifest"
    : > "$WARN_LOG"
    if check_ucm_ssm4567_bootsequence; then fail "unreadable file should fail check"; else ok; fi
    assert_contains "unreadable" "$WARN_LOG" "unreadable file check warning should mention unreadable"
    chmod 644 "$UCM_DST/$BOOT_REL"

    reset_boot_sandbox
    chmod 000 "$UCM_DST/Intel/avs"
    : > "$WARN_LOG"
    DRY_RUN=0
    if fix_ucm_ssm4567_bootsequence; then fail "unreadable grandparent dir should fail fix"; else ok; fi
    assert_contains "unreadable" "$WARN_LOG" "unreadable grandparent fix should report unreadable"
    : > "$WARN_LOG"
    if check_ucm_ssm4567_bootsequence; then fail "unreadable grandparent dir should fail check"; else ok; fi
    assert_contains "unreadable" "$WARN_LOG" "unreadable grandparent check should report unreadable"
    chmod 755 "$UCM_DST/Intel/avs"
fi

#    - python3 unavailable fails closed
nopybin="$SANDBOX/nopybin"
rm -rf "$nopybin"
mkdir -p "$nopybin"
for t in dirname basename cat grep sed tr head cut readlink id; do
    tpath="$(command -v "$t" || true)"
    [ -n "$tpath" ] && ln -s "$tpath" "$nopybin/$t"
done
reset_boot_sandbox
nopy_inspect="$(PATH="$nopybin" ssm4567_bootsequence_inspect "$UCM_DST/$BOOT_REL" | sed -n '1p')"
assert_eq "error" "$nopy_inspect" "inspect must return error when python3 is unavailable"
if PATH="$nopybin" check_ucm_ssm4567_bootsequence; then fail "check must fail when python3 is unavailable"; else ok; fi
if PATH="$nopybin" DRY_RUN=0 fix_ucm_ssm4567_bootsequence; then fail "fix must fail when python3 is unavailable"; else ok; fi
if PATH="$nopybin" ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left > /dev/null; then fail "values helper must return nonzero when python3 is unavailable"; else ok; fi
set +e
PATH="$nopybin" ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$UCM_DST/$BOOT_REL"
nopy_cmp_rc=$?
set -e
assert_eq "4" "$nopy_cmp_rc" "compare-backup must return 4 when python3 is unavailable"

#    - python3 crash (exit 7) fails closed on inspect, check, fix, compare-backup, and values
crash_py="$SANDBOX/crashpy"
rm -rf "$crash_py"
mkdir -p "$crash_py"
printf '#!/bin/sh\nexit 7\n' > "$crash_py/python3"
chmod +x "$crash_py/python3"
reset_boot_sandbox
crash_inspect="$(PATH="$crash_py:$PATH" ssm4567_bootsequence_inspect "$UCM_DST/$BOOT_REL" | sed -n '1p')"
assert_eq "error" "$crash_inspect" "inspect must return error when python3 crashes"
if PATH="$crash_py:$PATH" check_ucm_ssm4567_bootsequence; then fail "check must fail when python3 crashes"; else ok; fi
if PATH="$crash_py:$PATH" DRY_RUN=0 fix_ucm_ssm4567_bootsequence; then fail "fix must fail when python3 crashes"; else ok; fi
set +e
PATH="$crash_py:$PATH" ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$UCM_DST/$BOOT_REL"
crash_cmp_rc=$?
set -e
assert_eq "4" "$crash_cmp_rc" "compare-backup must return 4 when python3 crashes"

#    - Backup failure leaves target untouched and cleans up .tmp.*
reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-before-bakfail.conf"
if (
    backup_file_manifest_aware() { return 1; }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > /dev/null 2>&1; then
    fail "fix should fail when backup_file_manifest_aware fails"
else
    ok
fi
assert_cmp_files "$SANDBOX/boot-before-bakfail.conf" "$UCM_DST/$BOOT_REL" "backup failure must leave target untouched"
assert_no_boot_leftovers "backup failure"

#    - TOCTOU (both windows): target mutates during staging and during backup ->
#      abort without overwriting with stale staged content.
reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-toctou-stage.conf"
printf '# concurrent-stage-edit\n' >> "$SANDBOX/boot-toctou-stage.conf"
if SUDO_MUTATE_AFTER_TRANSFORM="$UCM_DST/$BOOT_REL" DRY_RUN=0 fix_ucm_ssm4567_bootsequence > /dev/null 2>&1; then
    fail "TOCTOU mutation during staging must abort before backup/replacement"
else
    ok
fi
assert_cmp_files "$SANDBOX/boot-toctou-stage.conf" "$UCM_DST/$BOOT_REL" "staging TOCTOU abort must preserve concurrent edit"
assert_eq "0" "$(boot_backup_count)" "staging TOCTOU abort must not create backup"
assert_eq "0" "$(boot_manifest_count)" "staging TOCTOU abort must not create manifest"
assert_no_boot_leftovers "staging TOCTOU abort"

reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-toctou-mutated.conf"
printf '# concurrent-edit\n' >> "$SANDBOX/boot-toctou-mutated.conf"
if (
    backup_file_manifest_aware() {
        printf '# concurrent-edit\n' >> "$UCM_DST/$BOOT_REL"
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > /dev/null 2>&1; then
    fail "TOCTOU mutation during backup must abort replacement"
else
    ok
fi
assert_cmp_files "$SANDBOX/boot-toctou-mutated.conf" "$UCM_DST/$BOOT_REL" "TOCTOU abort must preserve concurrent edit"
assert_no_boot_leftovers "TOCTOU abort"

#    - mv failure leaves backup recorded, target untouched, and cleans up .tmp.*
reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-before-mvfail.conf"
: > "$MV_LOG"
if MV_FAIL=1 DRY_RUN=0 fix_ucm_ssm4567_bootsequence > /dev/null 2>&1; then
    fail "mv failure should fail fix"
else
    ok
fi
assert_contains "-fT" "$MV_LOG" "mv failure test must hit mv -fT path"
assert_cmp_files "$SANDBOX/boot-before-mvfail.conf" "$UCM_DST/$BOOT_REL" "mv failure must leave target untouched"
assert_eq "1" "$(boot_manifest_count)" "mv failure happens after backup_file_manifest_aware records backup"
assert_no_boot_leftovers "mv failure"

#    - Staging failures (SUDO_MKTEMP_FAIL, SUDO_PYTHON_FAIL, and non-root RO parent dir)
#      fail BEFORE overwriting prior backup and leave no .tmp.* files.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
orig_bak="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
cp -a "$orig_bak" "$SANDBOX/orig-bak-copy.conf"
write_boot_fixture 255 255
printf '# v2-stage-fail\n' >> "$UCM_DST/$BOOT_REL"
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-v2-ro.conf"
if SUDO_MKTEMP_FAIL=1 DRY_RUN=0 fix_ucm_ssm4567_bootsequence; then fail "SUDO_MKTEMP_FAIL should fail fix"; else ok; fi
assert_cmp_files "$SANDBOX/orig-bak-copy.conf" "$orig_bak" "SUDO_MKTEMP_FAIL must not overwrite prior backup"
assert_cmp_files "$SANDBOX/boot-v2-ro.conf" "$UCM_DST/$BOOT_REL" "SUDO_MKTEMP_FAIL must leave target untouched"
assert_no_boot_leftovers "SUDO_MKTEMP_FAIL"
if SUDO_PYTHON_FAIL=1 DRY_RUN=0 fix_ucm_ssm4567_bootsequence; then fail "SUDO_PYTHON_FAIL should fail fix"; else ok; fi
assert_cmp_files "$SANDBOX/orig-bak-copy.conf" "$orig_bak" "SUDO_PYTHON_FAIL must not overwrite prior backup"
assert_cmp_files "$SANDBOX/boot-v2-ro.conf" "$UCM_DST/$BOOT_REL" "SUDO_PYTHON_FAIL must leave target untouched"
assert_no_boot_leftovers "SUDO_PYTHON_FAIL"
if [ "$(id -u)" -ne 0 ]; then
    chmod 555 "$UCM_DST/Intel/avs/avs_ssm4567"
    if DRY_RUN=0 fix_ucm_ssm4567_bootsequence; then fail "RO parent dir should fail fix"; else ok; fi
    chmod 755 "$UCM_DST/Intel/avs/avs_ssm4567"
    assert_cmp_files "$SANDBOX/orig-bak-copy.conf" "$orig_bak" "RO parent dir failure must not overwrite prior backup"
    assert_cmp_files "$SANDBOX/boot-v2-ro.conf" "$UCM_DST/$BOOT_REL" "RO parent dir failure must leave target untouched"
    assert_no_boot_leftovers "RO parent dir failure"
fi

# i) Upgrade-to-native-191 rollback safety, legacy manifest record,
#    corrupt backup, fresh untracked 191, and compare-backup sentinel safety.
#    1. v1 (255/255) -> patch -> re-run keeps B1 -> rollback restores v1 255/255.
reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-v1.conf"
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
b1="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
cp -a "$b1" "$SANDBOX/boot-b1-copy.conf"
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-v1-patched.conf"
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_cmp_files "$SANDBOX/boot-v1-patched.conf" "$UCM_DST/$BOOT_REL" "re-run keeps v1-patched unchanged"
assert_cmp_files "$SANDBOX/boot-b1-copy.conf" "$b1" "re-run keeps B1 byte-exact"
assert_eq "1" "$(boot_backup_count)" "re-run keeps backup count at 1"
assert_eq "1" "$(boot_manifest_count)" "re-run keeps manifest count at 1"
set +e
rollback_component "audio" > "$SANDBOX/rollback-v1.out" 2>&1
rc=$?
set -e
assert_eq "0" "$rc" "rollback v1 should succeed"
assert_cmp_files "$SANDBOX/boot-v1.conf" "$UCM_DST/$BOOT_REL" "rollback v1 restores 255/255 byte-exact"
assert_eq "0" "$(boot_manifest_count)" "rollback v1 removes manifest record"

#    2. v1 (255/255) -> patch -> v2 native 191 + marker comment -> dry-run
#       previews refresh -> real re-run refreshes B2=v2 (manifest count stays 1,
#       backup file count becomes 2 because B1 is preserved) -> second re-run
#       keeps B2 -> rollback preserves v2 native-191 byte-exact and removes record.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
b1="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
cp -a "$b1" "$SANDBOX/boot-b1-native.conf"
write_boot_fixture 191 191
printf '# upstream-v2-native-191\n' >> "$UCM_DST/$BOOT_REL"
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-v2-native.conf"
: > "$DRYRUN_LOG"
DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
assert_contains "Would refresh backup baseline" "$DRYRUN_LOG" "dry-run on native-191 upgrade should preview baseline refresh"
assert_cmp_files "$SANDBOX/boot-b1-native.conf" "$b1" "dry-run refresh must not alter existing backup"
assert_cmp_files "$SANDBOX/boot-v2-native.conf" "$UCM_DST/$BOOT_REL" "dry-run refresh must not alter target"
assert_eq "1" "$(boot_backup_count)" "dry-run refresh must keep backup count at 1"
assert_eq "1" "$(boot_manifest_count)" "dry-run refresh must keep manifest count at 1"
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "1" "$(boot_manifest_count)" "native-191 refresh keeps manifest count at 1"
assert_eq "2" "$(boot_backup_count)" "native-191 refresh keeps B1 alongside refreshed B2 (backup count 2)"
b2="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
if [ "$b2" != "$b1" ]; then ok; else fail "refreshed baseline B2 must be a distinct path from B1"; fi
assert_cmp_files "$SANDBOX/boot-b1-native.conf" "$b1" "prior backup B1 must remain preserved byte-exact"
assert_cmp_files "$SANDBOX/boot-v2-native.conf" "$b2" "refreshed baseline B2 must equal v2 native-191 byte-exact"
cp -a "$b2" "$SANDBOX/boot-b2-copy.conf"
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_cmp_files "$SANDBOX/boot-b2-copy.conf" "$b2" "re-run after native-191 refresh keeps B2 untouched"
set +e
rollback_component "audio" > "$SANDBOX/rollback-v2-native.out" 2>&1
rc=$?
set -e
assert_eq "0" "$rc" "rollback after native-191 refresh should succeed"
assert_cmp_files "$SANDBOX/boot-v2-native.conf" "$UCM_DST/$BOOT_REL" "rollback must preserve v2 native-191 byte-exact"
assert_eq "0" "$(boot_manifest_count)" "rollback after native-191 refresh must remove manifest record"

#    3. v1 (255/255) -> patch -> v2 reverted to 255/255 + marker -> refresh -> rollback restores v2 255/255.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
b1="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
write_boot_fixture 255 255
printf '# upstream-v2-255\n' >> "$UCM_DST/$BOOT_REL"
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-v2-255.conf"
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
write_boot_expected
printf '# upstream-v2-255\n' >> "$SANDBOX/expected/$BOOT_REL"
assert_cmp_files "$SANDBOX/expected/$BOOT_REL" "$UCM_DST/$BOOT_REL" "v2 255/255 must be patched with marker intact"
assert_eq "1" "$(boot_manifest_count)" "v2 255/255 refresh keeps manifest count at 1"
assert_eq "2" "$(boot_backup_count)" "v2 255/255 refresh keeps B1 alongside B2 (backup count 2)"
b2="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
if [ "$b2" != "$b1" ]; then ok; else fail "v2 255/255 refreshed baseline B2 must differ from B1"; fi
set +e
rollback_component "audio" > "$SANDBOX/rollback-v2-255.out" 2>&1
rc=$?
set -e
assert_eq "0" "$rc" "rollback v2 255/255 should succeed"
assert_cmp_files "$SANDBOX/boot-v2-255.conf" "$UCM_DST/$BOOT_REL" "rollback must restore v2 255/255 byte-exact"
assert_eq "0" "$(boot_manifest_count)" "rollback v2 255/255 must remove manifest record"

#    4. Corrupt/empty backup B1 (and binary/malformed backups) -> compare-backup rc=5 & fail closed.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
b1="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
for bad_bak_kind in empty binary malformed; do
    case "$bad_bak_kind" in
        empty) : > "$b1" ;;
        binary) printf 'BootSequence [\000]\n' > "$b1" ;;
        malformed) printf 'BootSequence [\n    cset "name='\''Left Master Playback Volume'\'' 200"\n]\n' > "$b1" ;;
    esac
    cp -a "$b1" "$SANDBOX/bad-bak-$bad_bak_kind.before"
    set +e
    ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$b1"
    cmp_rc=$?
    set -e
    assert_eq "5" "$cmp_rc" "compare-backup must return 5 on $bad_bak_kind backup"
    : > "$WARN_LOG"
    DRY_RUN=0
    if fix_ucm_ssm4567_bootsequence; then fail "$bad_bak_kind backup must fail closed"; else ok; fi
    assert_contains "corrupt" "$WARN_LOG" "$bad_bak_kind backup should report corrupt"
    assert_cmp_files "$SANDBOX/bad-bak-$bad_bak_kind.before" "$b1" "must not re-baseline over $bad_bak_kind backup"
done

#    4a. Direct compare-backup rc=2 (BAD_PATH: missing, symlink, non-regular).
reset_boot_sandbox
write_boot_fixture 191 191
set +e
ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$SANDBOX/no-such-backup.conf"
cmp_rc=$?
set -e
assert_eq "2" "$cmp_rc" "compare-backup missing backup returns rc=2"
ln -s "$UCM_DST/$BOOT_REL" "$SANDBOX/sym-backup.conf"
set +e
ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$SANDBOX/sym-backup.conf"
cmp_rc=$?
set -e
assert_eq "2" "$cmp_rc" "compare-backup symlink backup returns rc=2"
mkdir -p "$SANDBOX/dir-backup"
set +e
ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$SANDBOX/dir-backup"
cmp_rc=$?
set -e
assert_eq "2" "$cmp_rc" "compare-backup directory backup returns rc=2"
rmdir "$SANDBOX/dir-backup"
rm -f "$SANDBOX/sym-backup.conf"

#    5. Fresh untracked native 191/191 -> 0 backups and 0 manifest entries.
reset_boot_sandbox
write_boot_fixture 191 191
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "0" "$(boot_backup_count)" "fresh untracked 191 must create 0 backups"
assert_eq "0" "$(boot_manifest_count)" "fresh untracked 191 must create 0 manifest entries"

#    6. Legacy manifest record (was_existing=true, backup_path="") -> fails closed on native 191,
#       both without a confined legacy backup (rec_rc=2) and with one (rec_rc=1, track_rc=0).
reset_boot_sandbox
write_boot_fixture 191 191
python3 - "$SANDBOX/manifest/install-manifest.json" "$UCM_DST/$BOOT_REL" << 'PY'
import json, sys
data = {"version": "2.0", "records": [{"target": sys.argv[2], "component": "audio", "was_existing": True, "backup_path": ""}], "services": [], "groups": []}
json.dump(data, open(sys.argv[1], "w"))
PY
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then fail "legacy manifest record without backup_path/backup must fail closed"; else ok; fi
assert_contains "legacy" "$WARN_LOG" "legacy manifest failure without backup should mention legacy record"

legacy_bak_path="$SANDBOX/backups/20260101_000000/${UCM_DST#/}/$BOOT_REL"
mkdir -p "$(dirname "$legacy_bak_path")"
cp -a "$UCM_DST/$BOOT_REL" "$legacy_bak_path"
: > "$WARN_LOG"
DRY_RUN=0
if fix_ucm_ssm4567_bootsequence; then fail "legacy manifest record with confined backup must still fail closed"; else ok; fi
assert_contains "Legacy manifest record tracks" "$WARN_LOG" "rec_rc=1, track_rc=0 must emit legacy tracking warning"

#    7. compare-backup unreadable (rc=3) & sentinel mismatch safety (rc=4, never 1).
if [ "$(id -u)" -ne 0 ]; then
    reset_boot_sandbox
    DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    b1="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
    chmod 000 "$b1"
    set +e
    SUDO_N_TRUE_FAIL=1 ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$b1"
    cmp_rc=$?
    set -e
    assert_eq "3" "$cmp_rc" "compare-backup must return 3 when backup unreadable and sudo -n unavailable"
    : > "$WARN_LOG"
    DRY_RUN=0
    if SUDO_N_TRUE_FAIL=1 fix_ucm_ssm4567_bootsequence; then
        fail "fix must fail closed when backup is unreadable (rc=3)"
    else
        ok
    fi
    assert_contains "is unreadable" "$WARN_LOG" "unreadable backup fix warning must say 'is unreadable'"

    for bad_sentinel in "0:MISMATCH" "1:MATCH" "3:" "5:MATCH"; do
        set +e
        SUDO_COMPARE_MODE="$bad_sentinel" ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$b1"
        cmp_rc=$?
        set -e
        assert_eq "4" "$cmp_rc" "compare-backup must return 4 on sentinel mismatch '$bad_sentinel'"
    done
    : > "$WARN_LOG"
    DRY_RUN=0
    if SUDO_COMPARE_EMPTY_FAIL=1 fix_ucm_ssm4567_bootsequence; then
        fail "fix must fail closed when compare-backup returns sentinel error 4"
    else
        ok
    fi
    assert_contains "Failed to compare" "$WARN_LOG" "sentinel error 4 fix warning must say 'Failed to compare'"
    chmod 644 "$b1"
fi

# ---------------------------------------------------------------------------
# 12. Direct unit tests, live mixer check, playback gate, and PCM+Boot matrix
# ---------------------------------------------------------------------------

# a) Direct unit tests for ssm4567_boot_master_values.
reset_boot_sandbox
write_boot_fixture 191 255
assert_eq "191" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper Left=191"
assert_eq "255" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Right)" "values helper Right=255"
assert_eq "" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Center)" "values helper invalid side returns empty"
write_boot_fixture 200 "191,255"
assert_eq "200" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper surfaces malformed token 200"
assert_eq "191,255" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Right)" "values helper surfaces malformed token 191,255"
rm -f "$UCM_DST/$BOOT_REL"
assert_eq "" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper missing file returns empty"
: > "$UCM_DST/$BOOT_REL"
assert_eq "" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper empty file returns empty"
printf 'BootSequence [\000]\n' > "$UCM_DST/$BOOT_REL"
assert_eq "" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper binary file returns empty"
rm -f "$UCM_DST/$BOOT_REL"
mkdir -p "$UCM_DST/$BOOT_REL"
assert_eq "" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper non-regular returns empty"
rmdir "$UCM_DST/$BOOT_REL"
printf 'BootSequence [ cset "name='\''Left Master Playback Volume'\'' 191" ]\n' > "$SANDBOX/val-target.conf"
ln -s "$SANDBOX/val-target.conf" "$UCM_DST/$BOOT_REL"
assert_eq "" "$(ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left)" "values helper symlink returns empty"
rm -f "$UCM_DST/$BOOT_REL"
write_boot_fixture 191 191
if PATH="$crash_py:$PATH" ssm4567_boot_master_values "$UCM_DST/$BOOT_REL" Left > /dev/null; then
    fail "values helper must return nonzero when python3 crashes"
else
    ok
fi

# b) Direct unit tests for ssm4567_master_live_value (rc 0/1/2/3 + decoy header).
run_live_case() {
    # $1=label $2=expected_rc $3=expected_out $4=side (env set by caller)
    local out="" rc=0
    set +e
    out="$(ssm4567_master_live_value "$4")"
    rc=$?
    set -e
    assert_eq "$2" "$rc" "$1 rc"
    assert_eq "$3" "$out" "$1 stdout"
}

CARDS_EMPTY="$SANDBOX/asound-cards-empty"
CARDS_SSM="$SANDBOX/asound-cards-ssm"
CARDS_LEGACY="$SANDBOX/asound-cards-legacy"
CARDS_ALL="$SANDBOX/asound-cards-all"
CARDS_NAU_DMIC_ONLY="$SANDBOX/asound-cards-nau-dmic"
CARDS_AMBIG="$SANDBOX/asound-cards-ambig"
: > "$CARDS_EMPTY"
cat > "$CARDS_SSM" << 'CARDS_EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
CARDS_EOF
cat > "$CARDS_LEGACY" << 'CARDS_EOF'
 0 [avsssm4567     ]: avs_ssm4567 - avs_ssm4567
                      avs_ssm4567
CARDS_EOF
cat > "$CARDS_ALL" << 'CARDS_EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
 1 [NAU8825        ]: avs_nau8825 - AVS I2S NAU8825
                      AVS I2S NAU8825
 2 [DMIC           ]: avs_dmic - AVS DMIC
                      AVS DMIC
 3 [HDMI           ]: avs_hdaudio - AVS HDMI
                      AVS HDMI
CARDS_EOF
cat > "$CARDS_NAU_DMIC_ONLY" << 'CARDS_EOF'
 1 [NAU8825        ]: avs_nau8825 - AVS I2S NAU8825
                      AVS I2S NAU8825
 2 [DMIC           ]: avs_dmic - AVS DMIC
                      AVS DMIC
CARDS_EOF
cat > "$CARDS_AMBIG" << 'CARDS_EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
 1 [SSM4567_1      ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
CARDS_EOF
export CROS_ASOUND_CARDS_FILE="$CARDS_SSM"

AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=255 run_live_case "live Left 255" 0 "255" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=1910 run_live_case "live Right 1910" 0 "1910" Right
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=0 run_live_case "live Left 0" 0 "0" Left
AMIXER_CARD_PRESENT=1 run_live_case "live invalid side" 3 "" Invalid
AMIXER_CARD_PRESENT=1 AMIXER_INFO_FAIL=1 run_live_case "live info fail w/ card present" 2 "" Left
CROS_ASOUND_CARDS_FILE="$CARDS_EMPTY" run_live_case "live card absent" 1 "" Left
PATH="$nopybin" run_live_case "live amixer absent" 1 "" Left
AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CGET_FAIL=1 run_live_case "live cget fail" 2 "" Left
AMIXER_CARD_PRESENT=1 AMIXER_RIGHT_CGET_EMPTY=1 run_live_case "live cget empty" 2 "" Right
for badlive in "191,255" "255,191" "0,0" "100,0" "0255" "00" "191dB"; do
    AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE="$badlive" run_live_case "live bad '$badlive'" 3 "" Left
done
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_RAW=$'numid=12\n  ; type=INTEGER,values=1\n  : values=191\n  : values=255\n' \
    run_live_case "live duplicate ': values='" 3 "" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_RAW=$'numid=12\n  ; type=INTEGER,values=1\n  | dBscale-min=0dB\n' \
    run_live_case "live 4-line lacking ': values='" 3 "" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_RAW=$'numid=12\r\n  ; type=INTEGER,values=1\r\n  : values=191   \r\n' \
    run_live_case "live CRLF and trailing whitespace" 0 "191" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_RAW=$'numid=12\n  ; type=INTEGER,values=1\n  : values=\n' \
    run_live_case "live empty ': values='" 3 "" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_RAW=$'numid=12\n  ; type=INTEGER,values=1\n: values=191\n' \
    run_live_case "live ': values=' no leading space" 0 "191" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_RAW=$'numid=12\n  ; type=INTEGER,values=1\n  :values=191\n' \
    run_live_case "live ':values=' no space after colon" 0 "191" Left
assert_contains "-cSSM4567 cget name=Left Master Playback Volume" "$AMIXER_LOG" "live helper must pass -cSSM4567"

# b2) Direct unit tests for ssm4567_live_mixer_report (strict (level, message) pair matching).
run_mixer_report_case() {
    # $1=label $2=expected_pair_count $3=expected_level $4=expected_msg_substring (env set by caller)
    local label="$1" expect_pairs="$2" expect_lvl="$3" expect_msg="$4"
    local out="" lvl="" msg="" pairs=0 matched=0 odd=0
    out="$(ssm4567_live_mixer_report)"
    while IFS= read -r lvl; do
        if ! IFS= read -r msg; then
            odd=1
            break
        fi
        pairs=$((pairs + 1))
        if [ "$lvl" = "$expect_lvl" ] && [[ "$msg" == *"$expect_msg"* ]]; then
            matched=1
        fi
    done <<< "$out"
    if [ "$odd" -ne 0 ]; then
        fail "$label: odd dangling line in output: $out"
    elif [ "$pairs" -ne "$expect_pairs" ]; then
        fail "$label: expected $expect_pairs pairs, got $pairs (out: $out)"
    elif [ "$matched" -ne 1 ]; then
        fail "$label: no pair matched level='$expect_lvl' and msg*='$expect_msg' (out: $out)"
    else
        ok
    fi
}
PATH="$nopybin" run_mixer_report_case "report amixer absent" 1 warn "amixer not available"
AMIXER_CARD_PRESENT=1 AMIXER_INFO_FAIL=1 run_mixer_report_case "report info fail w/ card present" 1 warn "Cannot query mixer for SSM4567 ('amixer -cSSM4567 info' failed)"
CROS_ASOUND_CARDS_FILE="$CARDS_EMPTY" run_mixer_report_case "report card absent" 1 warn "Card SSM4567 not present"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_CGET_FAIL=1 run_mixer_report_case "report DSP cget fail" 3 warn "Cannot verify DSP Volume on SSM4567 (control missing or read failed)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_CGET_EMPTY=1 run_mixer_report_case "report DSP cget empty" 3 warn "Cannot verify DSP Volume on SSM4567 (control missing or read failed)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="0" run_mixer_report_case "report DSP 0" 3 warn "SSM4567 DSP Volume is 0 (muted)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="0,1500000000" run_mixer_report_case "report DSP 0,1500000000" 3 warn "SSM4567 DSP Volume is 0 (muted)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="1500000000,0" run_mixer_report_case "report DSP 1500000000,0" 3 warn "SSM4567 DSP Volume is 0 (muted)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="1500000000,1500000000" run_mixer_report_case "report DSP 1500000000,1500000000" 3 ok "SSM4567 DSP Volume non-zero"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="1500000000," run_mixer_report_case "report DSP trailing comma" 3 warn "Cannot verify DSP Volume on SSM4567 (unexpected value format)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="01500" run_mixer_report_case "report DSP leading zero" 3 warn "Cannot verify DSP Volume on SSM4567 (unexpected value format)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_VALUE="bogus" run_mixer_report_case "report DSP bogus" 3 warn "Cannot verify DSP Volume on SSM4567 (unexpected value format)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_RAW=$'numid=1\n  : values=1500\n  : values=1500\n' run_mixer_report_case "report DSP duplicate values" 3 warn "Cannot verify DSP Volume on SSM4567 (unexpected value format)"
AMIXER_CARD_PRESENT=1 AMIXER_DSP_RAW=$'numid=1\n  ; type=INTEGER,values=1\n' run_mixer_report_case "report DSP missing values" 3 warn "Cannot verify DSP Volume on SSM4567 (unexpected value format)"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=255 run_mixer_report_case "report Right 255" 3 warn "SSM4567 Right Master Playback Volume is 255 (+24 dB, near full-scale)"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=200 run_mixer_report_case "report Right 200" 3 warn "SSM4567 Right Master Playback Volume is 200 (above 191 / 0 dB target)"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=10000000000000000000 run_mixer_report_case "report Right >9 digits" 3 warn "SSM4567 Right Master Playback Volume is 10000000000000000000 (above 191 / 0 dB target)"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=0 run_mixer_report_case "report Right 0 info" 3 info "SSM4567 Right Master Playback Volume is 0 (muted)"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=100 run_mixer_report_case "report Right 100 ok" 3 ok "SSM4567 Right Master Playback Volume is 100 (below 191 / 0 dB target)"
AMIXER_CARD_PRESENT=1 AMIXER_RIGHT_CGET_FAIL=1 run_mixer_report_case "report Right rc=2" 3 warn "Cannot verify SSM4567 Right Master Playback Volume (control missing or read failed)"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE="191,255" run_mixer_report_case "report Right rc=3" 3 warn "SSM4567 Right Master Playback Volume has an unexpected/unparseable value format"

# c) check_audio_status wiring: header printed, BootSequence failure -> nonzero,
#    live 255 stays warn-only (rc=0 when file OK).
: > "$INFO_LOG"
: > "$WARN_LOG"
if (
    make_check_tree
    log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
    check_dmi_board() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    check_ucm_pcm_index() { return 0; }
    check_ucm_ssm4567_bootsequence() { return 1; }
    check_audio_status
) > /dev/null 2>&1; then
    fail "check_audio_status should fail when check_ucm_ssm4567_bootsequence fails"
else
    ok
fi
assert_contains "SSM4567 BootSequence:" "$INFO_LOG" "check_audio_status must print SSM4567 BootSequence: header"

: > "$INFO_LOG"
: > "$WARN_LOG"
if (
    make_check_tree
    log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
    check_dmi_board() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    check_ucm_pcm_index() { return 0; }
    check_ucm_ssm4567_bootsequence() { return 0; }
    export AMIXER_CARD_PRESENT=1
    export AMIXER_MASTER_LEFT_VALUE=255
    export AMIXER_MASTER_RIGHT_VALUE=191
    export AMIXER_DSP_VALUE=1500000000
    check_audio_status
) > /dev/null 2>&1; then
    ok
else
    fail "check_audio_status must pass when only live Master is 255 (warn-only)"
fi
assert_contains "SSM4567 Left Master Playback Volume is 255 (+24 dB, near full-scale)" "$WARN_LOG" "live 255 should warn"
assert_contains "re-run install-audio.sh --install to set 191" "$WARN_LOG" "live 255 should give remedy"
assert_not_contains "SSM4567 Right Master Playback Volume is 255" "$WARN_LOG" "live Right 191 must not warn"

# d) install_audio BootSequence abort under DRY_RUN=0 (sidecar retained message)
#    and step 5 playback safety gate tests.
: > "$INFO_LOG"
: > "$WARN_LOG"
boot_real_fail_out="$SANDBOX/install-boot-real-fail.out"
if (
    log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
    check_dmi_board() { :; }
    syscheck_require_mutation_allowed() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    snapshot_asound_state() { return 0; }
    capture_wpctl_configured() { printf 'unset\n\n'; }
    snapshot_wpctl_default() {
        WPCTL_SIDECAR_CREATED=1
        WPCTL_SIDECAR_PATH="$SANDBOX/backups/wpctl-default-test.txt"
        return 0
    }
    fix_ucm_fallbacks() { return 0; }
    fix_ucm_pcm_index() { return 0; }
    fix_ucm_ssm4567_bootsequence() { return 1; }
    deploy_wireplumber() { : > "$SANDBOX/deploy-after-real-boot-fail"; }
    get_real_user() { id -un; }
    get_real_user_uid() { id -u; }
    DRY_RUN=0 install_audio
) > "$boot_real_fail_out" 2>&1; then
    fail "DRY_RUN=0 install_audio should abort when fix_ucm_ssm4567_bootsequence fails"
else
    ok
fi
assert_contains "pre-step snapshots" "$boot_real_fail_out" "DRY_RUN=0 BootSequence abort must mention pre-step snapshots"
assert_contains "Previous configured default was captured to $SANDBOX/backups/wpctl-default-test.txt; uninstall will restore it." "$INFO_LOG" "DRY_RUN=0 BootSequence abort must log sidecar retention"
if [ -e "$SANDBOX/deploy-after-real-boot-fail" ]; then
    fail "DRY_RUN=0 install_audio continued to deploy_wireplumber after BootSequence failure"
else
    ok
fi

run_install_gate_case() {
    # $1=label $2=expect_rc $3=expect_speaker_test(0|1) $4=fix_mixers_rc [$5=expect_banner(0|1)]
    local label="$1" expect_rc="$2" expect_spk="$3" fm_rc="$4" expect_banner="${5:-}" rc=0
    local gate_out="$SANDBOX/install-gate.out"
    if [ -z "$expect_banner" ]; then
        if [ "$expect_rc" = "0" ] && [ "$expect_spk" = "1" ]; then
            expect_banner=1
        else
            expect_banner=0
        fi
    fi
    : > "$INFO_LOG"
    : > "$WARN_LOG"
    : > "$gate_out"
    set +e
    (
        log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
        log_success() { printf '%s\n' "$*"; }
        check_dmi_board() { :; }
        syscheck_require_mutation_allowed() { :; }
        check_avs_modules_local() { :; }
        check_avs_firmware_local() { :; }
        snapshot_asound_state() { return 0; }
        capture_wpctl_configured() { return 1; }
        fix_ucm_fallbacks() { return 0; }
        fix_ucm_pcm_index() { return 0; }
        fix_ucm_ssm4567_bootsequence() { return 0; }
        deploy_wireplumber() { return 0; }
        fix_mixers() {
            local grc=0
            FIX_MIXERS_SSM_CARD="$(avs_resolve_card_id ssm4567)" || grc=$?
            if [ "$grc" -eq 0 ]; then
                FIX_MIXERS_SSM_PRESENT=1
            else
                FIX_MIXERS_SSM_PRESENT=0
                FIX_MIXERS_SSM_CARD=""
            fi
            if [ "$fm_rc" = "0" ]; then
                FIX_MIXERS_SSM_SAFE=1
            else
                FIX_MIXERS_SSM_SAFE=0
            fi
            return "$fm_rc"
        }
        restart_pw_for_user() { return 3; }
        wpctl_as_real_user() { return 1; }
        get_real_user() { id -un; }
        get_real_user_uid() { id -u; }
        DRY_RUN=0 install_audio
    ) > "$gate_out" 2>&1
    rc=$?
    set -e
    assert_eq "$expect_rc" "$rc" "$label rc"
    if [ "$expect_spk" = "1" ]; then
        assert_contains "speaker-test" "$INFO_LOG" "$label should print speaker-test"
    else
        assert_not_contains "speaker-test" "$INFO_LOG" "$label must withhold speaker-test"
        if [ "${GATE_EXPECT_ABSENT:-0}" != "1" ]; then
            assert_contains "Playback test recommendation withheld" "$WARN_LOG" "$label should warn why withheld"
        fi
    fi
    if [ "$expect_banner" = "1" ]; then
        assert_contains "AVS audio configuration complete!" "$gate_out" "$label should print completion banner"
    else
        assert_not_contains "AVS audio configuration complete!" "$gate_out" "$label must not print completion banner"
    fi
}

AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate ok 191/191" 0 1 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate partial=1" 1 0 1
assert_contains "install is incomplete" "$WARN_LOG" "gate partial=1 should state install is incomplete"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=255 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left 255" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=255 run_install_gate_case "gate live Right 255" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=200 run_install_gate_case "gate live Right 200" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=10000000000000000000 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left >9 digits" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=10000000000000000000 run_install_gate_case "gate live Right >9 digits" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CGET_FAIL=1 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left rc=2" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE="191,255" AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left rc=3" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_RIGHT_CGET_FAIL=1 run_install_gate_case "gate live Right rc=2" 1 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE="191,255" run_install_gate_case "gate live Right rc=3" 1 0 0
CROS_ASOUND_CARDS_FILE="$CARDS_EMPTY" GATE_EXPECT_ABSENT=1 run_install_gate_case "gate card absent rc=1" 0 0 0 0
assert_contains "Playback test skipped: card SSM4567 is absent." "$INFO_LOG" "gate card absent logs skip"
assert_contains "AVS audio configuration finished without speaker verification (card SSM4567 absent)." "$INFO_LOG" "gate card absent logs absent finish"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=0 AMIXER_MASTER_RIGHT_VALUE=0 run_install_gate_case "gate live 0/0 muted" 0 1 0
assert_contains "Note: SSM4567 Left/Right Master Playback Volume is 0 (muted)." "$INFO_LOG" "gate 0/0 should print muted info note"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=0 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live 0/191 muted" 0 1 0
assert_contains "Note: SSM4567 Left Master Playback Volume is 0 (muted)." "$INFO_LOG" "gate 0/191 should print Left muted info note"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=0 run_install_gate_case "gate live 191/0 muted" 0 1 0
assert_contains "Note: SSM4567 Right Master Playback Volume is 0 (muted)." "$INFO_LOG" "gate 191/0 should print Right muted info note"

# e) PCM + BootSequence matrix through real fix_ucm_pcm_index +
#    fix_ucm_ssm4567_bootsequence + rollback_component "audio".
#    1. Legacy + stock ,1/,2 + BootSequence 255 -> PCM untouched, BootSequence patched.
reset_boot_sandbox
printf 'Y\n' > "$AVS_OBSOLETE_PARAM"
cp -a "$UCM_DST" "$SANDBOX/matrix1-before"
DRY_RUN=0 assert_success fix_ucm_pcm_index
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
for rel in "${FILES[@]}"; do
    assert_cmp_files "$SANDBOX/matrix1-before/$rel" "$UCM_DST/$rel" "matrix1 legacy PCM $rel must stay untouched"
done
write_boot_expected
assert_cmp_files "$SANDBOX/expected/$BOOT_REL" "$UCM_DST/$BOOT_REL" "matrix1 BootSequence must be patched to 191"

#    2. Legacy + ,0 + BootSequence 255 -> aborts at PCM step, BootSequence untouched.
reset_boot_sandbox
printf 'Y\n' > "$AVS_OBSOLETE_PARAM"
sed -i 's/,1"/,0"/' "$UCM_DST/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/matrix2-boot-before"
matrix2_out="$SANDBOX/matrix2.out"
if (
    check_dmi_board() { :; }
    syscheck_require_mutation_allowed() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    snapshot_asound_state() { return 0; }
    capture_wpctl_configured() { return 1; }
    fix_ucm_fallbacks() { return 0; }
    deploy_wireplumber() { return 0; }
    get_real_user() { id -un; }
    get_real_user_uid() { id -u; }
    DRY_RUN=0 install_audio
) > "$matrix2_out" 2>&1; then
    fail "matrix2 should abort at PCM step"
else
    ok
fi
assert_contains "UCM PCM indices are not usable" "$matrix2_out" "matrix2 must abort at fix_ucm_pcm_index"
assert_not_contains "BootSequence Master Playback Volume is not usable" "$matrix2_out" "matrix2 must not reach BootSequence failure"
assert_cmp_files "$SANDBOX/matrix2-boot-before" "$UCM_DST/$BOOT_REL" "matrix2 BootSequence must remain untouched after PCM abort"
assert_eq "0" "$(boot_backup_count)" "matrix2 PCM abort must leave 0 backups"
assert_eq "0" "$(boot_manifest_count)" "matrix2 PCM abort must leave 0 BootSequence manifest records"

#    3. New + ,1/,2 + BootSequence 255 -> both patched; single rollback restores ALL byte-exact.
reset_boot_sandbox
cp -a "$UCM_DST" "$SANDBOX/matrix3-before"
DRY_RUN=0 assert_success fix_ucm_pcm_index
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
for rel in "${FILES[@]}"; do
    write_expected "$rel"
    assert_cmp_files "$SANDBOX/expected/$rel" "$UCM_DST/$rel" "matrix3 PCM $rel must be patched"
done
write_boot_expected
assert_cmp_files "$SANDBOX/expected/$BOOT_REL" "$UCM_DST/$BOOT_REL" "matrix3 BootSequence must be patched"
set +e
rollback_component "audio" > "$SANDBOX/matrix3-rollback.out" 2>&1
rc=$?
set -e
assert_eq "0" "$rc" "matrix3 single rollback should succeed"
for rel in "${FILES[@]}"; do
    assert_cmp_files "$SANDBOX/matrix3-before/$rel" "$UCM_DST/$rel" "matrix3 rollback must restore $rel byte-exact"
done
assert_cmp_files "$SANDBOX/matrix3-before/$BOOT_REL" "$UCM_DST/$BOOT_REL" "matrix3 rollback must restore BootSequence byte-exact"
assert_eq "0" "$(boot_manifest_count)" "matrix3 rollback must remove BootSequence manifest record"
assert_no_boot_leftovers "matrix3 rollback"

# ---------------------------------------------------------------------------
# 13. Round 2 tests: fsync-dir, upstream Chell fixture, ALSA overrides,
#     fix_mixers() safety gate, TOCTOU, and bootsequence_pkg_id provenance
# ---------------------------------------------------------------------------

# a) Direct fsync-dir unit tests (valid dir -> rc 0, non-dir file -> rc 4;
#    top-level `except Exception: sys.exit(4)` catches NotADirectoryError).
fsync_dir="$SANDBOX/fsync-dir-test"
fsync_file="$SANDBOX/fsync-file-test"
mkdir -p "$fsync_dir"
printf 'x\n' > "$fsync_file"
assert_success python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fsync-dir "$fsync_dir"
fsync_nondir_rc=0
set +e
python3 -I -c "$_SSM4567_BOOTSEQUENCE_PY" fsync-dir "$fsync_file" > "$SANDBOX/fsync-nondir.out" 2>&1
fsync_nondir_rc=$?
set -e
assert_eq "4" "$fsync_nondir_rc" "fsync-dir on non-directory returns rc=4 (NotADirectoryError caught by __main__)"
assert_eq "0" "$(wc -c < "$SANDBOX/fsync-nondir.out")" "fsync-dir on non-directory suppresses traceback"

# b) Upstream v1.2.16.1 tab-indented Hewlett_Packard-Chell-1.0.conf byte-for-byte.
reset_boot_sandbox
printf 'Syntax 6\n\nSectionUseCase."HiFi" {\n\tFile "/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"\n\tComment "Play HiFi quality Music"\n}\n\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 255"\n\tcset "name='\''Right Master Playback Volume'\'' 255"\n]\n' > "$UCM_DST/$BOOT_REL"
printf 'Syntax 6\n\nSectionUseCase."HiFi" {\n\tFile "/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"\n\tComment "Play HiFi quality Music"\n}\n\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$SANDBOX/expected/$BOOT_REL"
assert_boot_patched "upstream v1.2.16.1 tab-indented Chell fixture" "$SANDBOX/expected/$BOOT_REL"

# c) R2-01 ALSA override, dotted, prefix, nested, Include/If, and
#    line-continuation parser checks (all rejected fail-closed with pinned needles).
run_r2_reject() {
    # $1=label $2=content (written verbatim via printf '%b') $3=expected detail needle
    reset_boot_sandbox
    printf '%b' "$2" > "$UCM_DST/$BOOT_REL"
    assert_boot_rejected "r2:$1" "$3"
}

run_r2_reject "BootSequence.1" "BootSequence.1 \"name='Left Master Playback Volume' 255\"\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted BootSequence.1 keyword"
run_r2_reject "BootSequence.0 eq" "BootSequence.0 = \"name='Left Master Playback Volume' 255\"\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted BootSequence.0 keyword"
run_r2_reject "!BootSequence" "!BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "+BootSequence" "+BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "?BootSequence" "?BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "~BootSequence" "~BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "-BootSequence" "-BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "!!BootSequence" "!!BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "! BootSequence" "! BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "~ BootSequence" "~ BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject '! "BootSequence"' "! \"BootSequence\" [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "quoted BootSequence keyword"
run_r2_reject '!"BootSequence"' "!\"BootSequence\" [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "quoted BootSequence keyword"
run_r2_reject "+ BootSequence" "+ BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "? BootSequence" "? BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "! FixedBootSequence" "! FixedBootSequence [\n\tcset \"name='Aux Volume' 1\"\n]\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed FixedBootSequence keyword"
run_r2_reject "! BootSequence.0" "! BootSequence.0 \"x\"\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "FixedBootSequence.0" "FixedBootSequence.0 \"x\"\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted FixedBootSequence.0 keyword"
run_r2_reject "!FixedBootSequence" "!FixedBootSequence [\n\tcset \"name='Aux Volume' 1\"\n]\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed FixedBootSequence keyword"
run_r2_reject "FixedBootSequence brace" "FixedBootSequence { 0 \"x\" }\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "FixedBootSequence not followed by '['"
run_r2_reject "FixedBootSequence eq brace" "FixedBootSequence = { 0 \"x\" }\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "FixedBootSequence not followed by '['"
run_r2_reject "If.x.True.BootSequence" "If.x.True.BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted If.x.True.BootSequence keyword"
run_r2_reject "If.x.False.FixedBootSequence" "If.x.False.FixedBootSequence [\n\tcset \"name='Aux Volume' 1\"\n]\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted If.x.False.FixedBootSequence keyword"
run_r2_reject '"If".x.True.BootSequence' "\"If\".x.True.BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject 'If.x.True."BootSequence"' "If.x.True.\"BootSequence\" [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "quoted BootSequence keyword"
run_r2_reject '!"If".x.True.BootSequence' "!\"If\".x.True.BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject "ws before dot BootSequence" "If.x.True .BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject "ws after dot BootSequence" "If.x.True. BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject 'ws after quoted "If"' "\"If\" .x.True.BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject 'ws before quoted "BootSequence"' "If.x.True. \"BootSequence\" [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "quoted BootSequence keyword"
run_r2_reject "tab after dot BootSequence" "If.x.True.\tBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject "tab before dot BootSequence" "If.x.True\t.BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject "ws after dot FixedBootSequence" "If.x.False. FixedBootSequence [\n\tcset \"name='Aux Volume' 1\"\n]\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "dotted"
run_r2_reject "quoted spaced dotted BootSequence" "\"If\". \"x\". \"True\". \"BootSequence\" [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "quoted BootSequence keyword"
run_r2_reject "nested brace in BootSequence" "BootSequence [\n\t{ cset \"name='Aux Volume' 1\" }\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "nested '{' block inside BootSequence"
run_r2_reject "nested bracket in BootSequence" "BootSequence [\n\t[ cset \"name='Aux Volume' 1\" ]\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "nested '[' block inside BootSequence"
run_r2_reject "Include.foo in BootSequence" "BootSequence [\n\tInclude.foo \"bar.conf\"\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "Include directive inside BootSequence"
run_r2_reject "foo = If.x in BootSequence" "BootSequence [\n\tfoo = If.x\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "If block inside BootSequence"
run_r2_reject "! cset" "BootSequence [\n\t! cset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed cset keyword in BootSequence"
run_r2_reject "!cset-tlv" "BootSequence [\n\t!cset-tlv \"foo\"\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed cset keyword in BootSequence"
run_r2_reject "!cset-bin-file" "BootSequence [\n\t!cset-bin-file \"foo\"\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed cset keyword in BootSequence"
run_r2_reject "SectionVerb.!BootSequence" "SectionVerb.!BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "SectionVerb.+BootSequence" "SectionVerb.+BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "SectionVerb.?BootSequence" "SectionVerb.?BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "SectionVerb.!FixedBootSequence" "SectionVerb.!FixedBootSequence [\n\tcset \"name='Aux Volume' 1\"\n]\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed FixedBootSequence keyword"
run_r2_reject "If.0.True.!BootSequence" "If.0.True.!BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject '"SectionVerb".!BootSequence' "\"SectionVerb\".!BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject "SectionVerb.! BootSequence" "SectionVerb.! BootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "prefixed BootSequence keyword"
run_r2_reject 'SectionVerb.!"BootSequence"' "SectionVerb.!\"BootSequence\" [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "quoted BootSequence keyword"
run_r2_reject '!\nBootSequence [ 191 ]' "!\nBootSequence [ 191 ]\n" "prefixed BootSequence keyword"
run_r2_reject '! # hi\nBootSequence [ 191 ]' "! # hi\nBootSequence [ 191 ]\n" "prefixed BootSequence keyword"
run_r2_reject 'SectionVerb.HiFi.\nBootSequence [ 191 ]' "SectionVerb.HiFi.\nBootSequence [ 191 ]\n" "dotted BootSequence keyword"

# Odd-backslash line continuations rejected; even-backslash accepted as ok.
reset_boot_sandbox
python3 - "$UCM_DST/$BOOT_REL" << 'PY'
import sys
open(sys.argv[1], "wb").write(
    b"BootSequence [\n"
    b"\tcset \"name='Aux Volume' 1\\\n\"\n"
    b"\tcset \"name='Left Master Playback Volume' 191\"\n"
    b"\tcset \"name='Right Master Playback Volume' 191\"\n"
    b"]\n"
)
PY
assert_boot_rejected "r2:odd backslash LF" "line continuation"

reset_boot_sandbox
python3 - "$UCM_DST/$BOOT_REL" << 'PY'
import sys
open(sys.argv[1], "wb").write(
    b"BootSequence [\r\n"
    b"\tcset \"name='Aux Volume' 1\\\r\n\"\r\n"
    b"\tcset \"name='Left Master Playback Volume' 191\"\r\n"
    b"\tcset \"name='Right Master Playback Volume' 191\"\r\n"
    b"]\r\n"
)
PY
assert_boot_rejected "r2:odd backslash CRLF" "line continuation"

reset_boot_sandbox
python3 - "$UCM_DST/$BOOT_REL" << 'PY'
import sys
open(sys.argv[1], "wb").write(
    b"BootSequence [\n"
    b"\tcset \"name='Aux Volume' 1\\\\\\\n\"\n"
    b"\tcset \"name='Left Master Playback Volume' 191\"\n"
    b"\tcset \"name='Right Master Playback Volume' 191\"\n"
    b"]\n"
)
PY
assert_boot_rejected "r2:3-backslash LF" "line continuation"

reset_boot_sandbox
python3 - "$UCM_DST/$BOOT_REL" << 'PY'
import sys
open(sys.argv[1], "wb").write(
    b"BootSequence [\n"
    b"\tcset \"name='Aux Volume' 1\\\\\n\"\n"
    b"\tcset \"name='Left Master Playback Volume' 191\"\n"
    b"\tcset \"name='Right Master Playback Volume' 191\"\n"
    b"]\n"
)
PY
: > "$WARN_LOG"
assert_success check_ucm_ssm4567_bootsequence
assert_eq "0" "$(wc -l < "$WARN_LOG")" "r2:even backslash (2 backslashes) accepted as ok"

# Valid UCM2 constructs preserved as ok.
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
Define.X BootSequence
Define.Y = If.foo
Define.Z = "foo".bar
SectionUseCase."HiFi" {
	File "/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
	Comment "Play HiFi quality Music"
}
Include.card-init.File "/lib/card-init.conf"
BootSequence [
	cset "name='Left Master Playback Volume' 191"
	cset "name='Right Master Playback Volume' 191"
]
EOF
: > "$WARN_LOG"
assert_success check_ucm_ssm4567_bootsequence
assert_eq "0" "$(wc -l < "$WARN_LOG")" "r2:valid UCM2 constructs remain ok"

# d) fix_mixers() safety gate unit tests.
ALSACTL_LOG="$SANDBOX/alsactl.log"
MIXER_ORDER_LOG="$SANDBOX/mixer-order.log"
SUCCESS_LOG="$SANDBOX/success.log"
export ALSACTL_LOG MIXER_ORDER_LOG

assert_log_before() {
    # $1=first fixed substring $2=second fixed substring $3=log file $4=label
    local l1 l2
    l1="$(grep -n -F -- "$1" "$3" 2> /dev/null | head -n 1 | cut -d: -f1)"
    l2="$(grep -n -F -- "$2" "$3" 2> /dev/null | head -n 1 | cut -d: -f1)"
    if [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ]; then
        ok
    else
        fail "$4 (expected '$1' before '$2' in $3; got lines '$l1' vs '$l2')"
    fi
}

assert_all_switches_off() {
    # $1=label
    assert_not_contains "Switch on" "$AMIXER_LOG" "$1 leaves switches off"
    assert_contains "cset name=Left Speaker Switch off" "$AMIXER_LOG" "$1 defensively mutes Left Speaker"
    assert_contains "cset name=Right Speaker Switch off" "$AMIXER_LOG" "$1 defensively mutes Right Speaker"
    assert_contains "cset name=Left Amplifier Boost Switch off" "$AMIXER_LOG" "$1 defensively mutes Left Boost"
    assert_contains "cset name=Right Amplifier Boost Switch off" "$AMIXER_LOG" "$1 defensively mutes Right Boost"
}

run_fix_mixers_case() {
    # Runs fix_mixers() with clean logs/switch state and DRY_RUN=0; captures rc in FIX_MIXERS_RC.
    rm -rf "$AMIXER_SW_STATE_DIR"
    mkdir -p "$AMIXER_SW_STATE_DIR"
    : > "$AMIXER_LOG"
    : > "$ALSACTL_LOG"
    : > "$MIXER_ORDER_LOG"
    : > "$INFO_LOG"
    : > "$WARN_LOG"
    : > "$SUCCESS_LOG"
    FIX_MIXERS_RC=0
    FIX_MIXERS_SSM_PRESENT=0
    FIX_MIXERS_SSM_SAFE=0
    FIX_MIXERS_SSM_CARD=""
    set +e
    log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
    log_success() { printf '%s\n' "$*" >> "$SUCCESS_LOG"; }
    get_real_user() { id -un; }
    DRY_RUN=0 fix_mixers "${FIX_MIXERS_INIT_FAILED:-0}"
    FIX_MIXERS_RC=$?
    set -e
    log_info() { :; }
    log_success() { :; }
}

# Master write + readback 191 -> DSP raised, switches on, alsactl store called, rc 0.
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE=1500000000 run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers ok 191/191 rc"
assert_contains "cset name=DSP Volume 1500000000" "$AMIXER_LOG" "fix_mixers ok raises DSP Volume"
assert_contains "cset name=Left Speaker Switch on" "$AMIXER_LOG" "fix_mixers ok enables Left Speaker"
assert_contains "cset name=Right Speaker Switch on" "$AMIXER_LOG" "fix_mixers ok enables Right Speaker"
assert_contains "cset name=Left Amplifier Boost Switch on" "$AMIXER_LOG" "fix_mixers ok enables Left Boost"
assert_contains "cset name=Right Amplifier Boost Switch on" "$AMIXER_LOG" "fix_mixers ok enables Right Boost"
assert_contains "store" "$ALSACTL_LOG" "fix_mixers ok runs alsactl store"
assert_not_contains "2147483647" "$AMIXER_LOG" "fix_mixers ok skips 2147483647 fallback when DSP non-zero"
assert_log_before "cset name=Left Master Playback Volume 191" "cget name=Left Master Playback Volume" "$MIXER_ORDER_LOG" "fix_mixers ok Left set precedes cget"
assert_log_before "cset name=Right Master Playback Volume 191" "cget name=Right Master Playback Volume" "$MIXER_ORDER_LOG" "fix_mixers ok Right set precedes cget"
assert_log_before "cget name=Left Master Playback Volume" "cset name=DSP Volume 1500000000" "$MIXER_ORDER_LOG" "fix_mixers ok Left cget precedes DSP raise"
assert_log_before "cget name=Right Master Playback Volume" "cset name=DSP Volume 1500000000" "$MIXER_ORDER_LOG" "fix_mixers ok Right cget precedes DSP raise"
assert_log_before "cset name=DSP Volume 1500000000" "cset name=Left Speaker Switch on" "$MIXER_ORDER_LOG" "fix_mixers ok DSP raise precedes Left Speaker on"
assert_log_before "cset name=DSP Volume 1500000000" "cset name=Right Speaker Switch on" "$MIXER_ORDER_LOG" "fix_mixers ok DSP raise precedes Right Speaker on"
assert_log_before "cset name=DSP Volume 1500000000" "cset name=Left Amplifier Boost Switch on" "$MIXER_ORDER_LOG" "fix_mixers ok DSP raise precedes Left Boost on"
assert_log_before "cset name=DSP Volume 1500000000" "cset name=Right Amplifier Boost Switch on" "$MIXER_ORDER_LOG" "fix_mixers ok DSP raise precedes Right Boost on"
assert_log_before "cset name=Left Speaker Switch on" "alsactl store" "$MIXER_ORDER_LOG" "fix_mixers ok Left Speaker on precedes alsactl store"
assert_log_before "cset name=Right Speaker Switch on" "alsactl store" "$MIXER_ORDER_LOG" "fix_mixers ok Right Speaker on precedes alsactl store"
assert_log_before "cset name=Left Amplifier Boost Switch on" "alsactl store" "$MIXER_ORDER_LOG" "fix_mixers ok Left Boost on precedes alsactl store"
assert_log_before "cset name=Right Amplifier Boost Switch on" "alsactl store" "$MIXER_ORDER_LOG" "fix_mixers ok Right Boost on precedes alsactl store"

# Multi-channel DSP zero -> 2147483647 fallback fires after 1500000000 + cget.
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE="0,100" run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers DSP 0,100 rc"
assert_contains "cset name=DSP Volume 2147483647" "$AMIXER_LOG" "fix_mixers multi-channel DSP 0,100 triggers 2147483647 fallback"
assert_log_before "cset name=DSP Volume 1500000000" "cget name=DSP Volume" "$MIXER_ORDER_LOG" "fix_mixers DSP 0,100 sets 1500000000 before cget"
assert_log_before "cget name=DSP Volume" "cset name=DSP Volume 2147483647" "$MIXER_ORDER_LOG" "fix_mixers DSP 0,100 cgets before 2147483647 fallback"

# Left or Right cset write failure -> unsafe mute + skip alsactl store + rc 1.
for side_env in AMIXER_LEFT_CSET_FAIL AMIXER_RIGHT_CSET_FAIL; do
    if [ "$side_env" = "AMIXER_LEFT_CSET_FAIL" ]; then
        AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CSET_FAIL=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_fix_mixers_case
    else
        AMIXER_CARD_PRESENT=1 AMIXER_RIGHT_CSET_FAIL=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_fix_mixers_case
    fi
    assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers $side_env rc"
    assert_not_contains "cset name=DSP Volume" "$AMIXER_LOG" "fix_mixers $side_env skips DSP raise"
    assert_all_switches_off "fix_mixers $side_env"
    assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers $side_env skips alsactl store"
done

# Readback failure (rc=2) on Left or Right -> unsafe mute (all 4) + rc 1.
for side_cget in AMIXER_LEFT_CGET_FAIL AMIXER_RIGHT_CGET_FAIL; do
    if [ "$side_cget" = "AMIXER_LEFT_CGET_FAIL" ]; then
        AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CGET_FAIL=1 run_fix_mixers_case
    else
        AMIXER_CARD_PRESENT=1 AMIXER_RIGHT_CGET_FAIL=1 run_fix_mixers_case
    fi
    assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers $side_cget rc=2"
    assert_not_contains "cset name=DSP Volume" "$AMIXER_LOG" "fix_mixers $side_cget skips DSP raise"
    assert_all_switches_off "fix_mixers $side_cget"
    assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers $side_cget skips alsactl store"
done

for bad_rb in 255 200 "191,255" 10000000000000000000; do
    AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE="$bad_rb" AMIXER_MASTER_RIGHT_VALUE=191 run_fix_mixers_case
    assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers Left bad readback '$bad_rb' rc"
    assert_not_contains "cset name=DSP Volume" "$AMIXER_LOG" "fix_mixers Left '$bad_rb' skips DSP raise"
    assert_all_switches_off "fix_mixers Left '$bad_rb'"
    assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers Left '$bad_rb' skips alsactl store"

    AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE="$bad_rb" run_fix_mixers_case
    assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers Right bad readback '$bad_rb' rc"
    assert_not_contains "cset name=DSP Volume" "$AMIXER_LOG" "fix_mixers Right '$bad_rb' skips DSP raise"
    assert_all_switches_off "fix_mixers Right '$bad_rb'"
    assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers Right '$bad_rb' skips alsactl store"
done

# Readback 0/0 -> logs info muted (not "mixer unmuted"), all 4 switches enabled, rc 0.
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=0 AMIXER_MASTER_RIGHT_VALUE=0 run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers 0/0 rc"
assert_contains "Master Playback Volume is 0 / muted" "$INFO_LOG" "fix_mixers 0/0 logs info muted"
assert_not_contains "mixer unmuted" "$SUCCESS_LOG" "fix_mixers 0/0 must not log 'mixer unmuted'"
assert_contains "cset name=Left Speaker Switch on" "$AMIXER_LOG" "fix_mixers 0/0 enables Left Speaker"
assert_contains "cset name=Right Speaker Switch on" "$AMIXER_LOG" "fix_mixers 0/0 enables Right Speaker"
assert_contains "cset name=Left Amplifier Boost Switch on" "$AMIXER_LOG" "fix_mixers 0/0 enables Left Boost"
assert_contains "cset name=Right Amplifier Boost Switch on" "$AMIXER_LOG" "fix_mixers 0/0 enables Right Boost"
assert_contains "store" "$ALSACTL_LOG" "fix_mixers 0/0 runs alsactl store"
log_success() { :; }

# Build a PATH that keeps sandbox sudo/alsactl and host tools while omitting amixer.
noamixer_bin="$SANDBOX/noamixer-bin"
rm -rf "$noamixer_bin"
mkdir -p "$noamixer_bin"
_old_ifs="$IFS"
IFS=:
for _d in $PATH; do
    [ -d "$_d" ] || continue
    for _t in "$_d"/*; do
        [ -e "$_t" ] || continue
        _bn="${_t##*/}"
        [ "$_bn" = "amixer" ] && continue
        [ -e "$noamixer_bin/$_bn" ] || ln -s "$_t" "$noamixer_bin/$_bn"
    done
done
IFS="$_old_ifs"
if [ -x "$noamixer_bin/sudo" ] && [ -x "$noamixer_bin/alsactl" ] && [ ! -e "$noamixer_bin/amixer" ]; then
    ok
else
    fail "noamixer-bin must contain sudo and alsactl and omit amixer"
fi
: > "$SANDBOX/noamixer-sanity.log"
assert_success env LC_ALL=C PATH="$noamixer_bin" ALSACTL_LOG="$SANDBOX/noamixer-sanity.log" sudo alsactl store
assert_contains "store" "$SANDBOX/noamixer-sanity.log" "noamixer-bin sudo alsactl store hits sandbox stub"

# Deterministic CROS_ASOUND_CARDS_FILE tests (100% host-independent).
# (1) SSM4567 present: amixer absent and info fail both fail closed.
PATH="$noamixer_bin" CROS_ASOUND_CARDS_FILE="$CARDS_SSM" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers amixer absent fails closed when SSM4567 present"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "fix_mixers amixer absent leaves SAFE=0"
assert_contains "amixer unavailable" "$WARN_LOG" "fix_mixers amixer absent warns"
assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers amixer absent skips alsactl store"

CROS_ASOUND_CARDS_FILE="$CARDS_ALL" AMIXER_INFO_FAIL=1 run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers info fail fails closed when SSM4567 present"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "fix_mixers info fail leaves SAFE=0"
assert_contains "present in ALSA card table while 'amixer -cSSM4567 info' failed" "$WARN_LOG" "fix_mixers info fail warns"
assert_contains "-cSSM4567 info" "$AMIXER_LOG" "fix_mixers probed -cSSM4567 info"
assert_not_contains "store SSM4567" "$ALSACTL_LOG" "fix_mixers info fail skips alsactl store SSM4567"

# (2) SSM4567 confirmed absent: amixer absent succeeds; NAU8825/DMIC still configure & store.
PATH="$noamixer_bin" CROS_ASOUND_CARDS_FILE="$CARDS_EMPTY" run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers amixer absent succeeds when SSM4567 confirmed absent"
assert_eq "1" "$FIX_MIXERS_SSM_SAFE" "fix_mixers absent sets SAFE=1"
assert_eq "0" "$FIX_MIXERS_SSM_PRESENT" "fix_mixers absent sets PRESENT=0"
assert_not_contains "store SSM4567" "$ALSACTL_LOG" "fix_mixers absent skips store SSM4567"

CROS_ASOUND_CARDS_FILE="$CARDS_NAU_DMIC_ONLY" AMIXER_NAU_PRESENT=1 AMIXER_DMIC_PRESENT=1 run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers succeeds when SSM4567 absent and NAU/DMIC present"
assert_not_contains "-cSSM4567 info" "$AMIXER_LOG" "fix_mixers does not probe absent SSM4567"
assert_contains "cset name=Headphone Volume 63,63" "$AMIXER_LOG" "fix_mixers NAU8825 configured when SSM4567 absent"
assert_contains "cset name=DMIC Volume 1500000000" "$AMIXER_LOG" "fix_mixers DMIC configured when SSM4567 absent"
assert_contains "store NAU8825" "$ALSACTL_LOG" "fix_mixers NAU8825 card-scoped store"
assert_contains "store DMIC" "$ALSACTL_LOG" "fix_mixers DMIC card-scoped store"
assert_not_contains "store SSM4567" "$ALSACTL_LOG" "fix_mixers skips store SSM4567 when absent"

# (3) Unreadable cards file: fails closed, no alsactl store.
PATH="$noamixer_bin" CROS_ASOUND_CARDS_FILE="$SANDBOX/nonexistent-cards" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers unreadable cards fails closed"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "fix_mixers unreadable cards sets SAFE=0"
assert_contains "Cannot read ALSA card table" "$WARN_LOG" "fix_mixers unreadable cards warns"
assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers unreadable cards skips alsactl store"

# (4) Ambiguous cards file: fails closed, no alsactl store.
CROS_ASOUND_CARDS_FILE="$CARDS_AMBIG" AMIXER_CARD_PRESENT=1 run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers ambiguous cards fails closed"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "fix_mixers ambiguous cards sets SAFE=0"
assert_contains "ambiguous or inconsistent" "$WARN_LOG" "fix_mixers ambiguous cards warns"
assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers ambiguous cards skips alsactl store"

# NAU8825 & DMIC still succeed with isolated card-scoped stores when SSM4567 readback fails (SAFE=0).
CROS_ASOUND_CARDS_FILE="$CARDS_ALL" AMIXER_CARD_PRESENT=1 AMIXER_NAU_PRESENT=1 AMIXER_DMIC_PRESENT=1 AMIXER_LEFT_CGET_FAIL=1 run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers SAFE=0 returns 1"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "fix_mixers SAFE=0 leaves FIX_MIXERS_SSM_SAFE=0"
assert_contains "cset name=Headphone Volume 63,63" "$AMIXER_LOG" "fix_mixers NAU8825 runs despite SAFE=0"
assert_contains "cset name=DMIC Volume 1500000000" "$AMIXER_LOG" "fix_mixers DMIC runs despite SAFE=0"
assert_contains "store NAU8825" "$ALSACTL_LOG" "fix_mixers NAU8825 card-scoped store succeeds despite SSM4567 SAFE=0"
assert_contains "store DMIC" "$ALSACTL_LOG" "fix_mixers DMIC card-scoped store succeeds despite SSM4567 SAFE=0"
assert_not_contains "store SSM4567" "$ALSACTL_LOG" "fix_mixers SAFE=0 skips alsactl store SSM4567"

# e) Metadata-only fingerprint TOCTOU, ok+MISMATCH TOCTOU, and live-unreadable compare-backup.
reset_boot_sandbox
chmod 0644 "$UCM_DST/$BOOT_REL"
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-meta-before.conf"
meta_toctou_out="$SANDBOX/meta-toctou.out"
if (
    backup_file_manifest_aware() {
        chmod 0640 "$UCM_DST/$BOOT_REL"
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$meta_toctou_out" 2>&1; then
    fail "metadata-only chmod drift during backup must abort replacement"
else
    ok
fi
assert_contains "changed during backup; aborting replacement" "$meta_toctou_out" "metadata-only TOCTOU logs abort message"
assert_eq "640" "$(stat -c '%a' "$UCM_DST/$BOOT_REL")" "metadata-only TOCTOU abort keeps chmod 0640"
assert_cmp_files "$SANDBOX/boot-meta-before.conf" "$UCM_DST/$BOOT_REL" "metadata-only TOCTOU abort leaves bytes untouched"
assert_eq "0" "$(boot_backup_count)" "metadata-only TOCTOU mock backup left backup count 0"
assert_no_boot_leftovers "metadata-only TOCTOU"

# ok + MISMATCH refresh TOCTOU: mutate target to 255 or chmod during backup.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
write_boot_fixture 191 191
printf '# v2-native-refresh-toctou\n' >> "$UCM_DST/$BOOT_REL"
chmod 0644 "$UCM_DST/$BOOT_REL"
refresh_255_out="$SANDBOX/refresh-toctou-255.out"
if (
    backup_file_manifest_aware() {
        write_boot_fixture 255 255
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$refresh_255_out" 2>&1; then
    fail "ok+MISMATCH refresh TOCTOU (mutated to 255) must fail closed"
else
    ok
fi
assert_contains "changed during backup baseline refresh" "$refresh_255_out" "ok+MISMATCH refresh TOCTOU (255) logs message"
assert_contains "Left Master Playback Volume' 255" "$UCM_DST/$BOOT_REL" "ok+MISMATCH refresh TOCTOU (255) preserves concurrent 255"
assert_eq "1" "$(boot_backup_count)" "ok+MISMATCH refresh TOCTOU (255) mock backup keeps count 1"

reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
write_boot_fixture 191 191
printf '# v2-native-refresh-chmod\n' >> "$UCM_DST/$BOOT_REL"
chmod 0644 "$UCM_DST/$BOOT_REL"
refresh_chmod_out="$SANDBOX/refresh-toctou-chmod.out"
if (
    backup_file_manifest_aware() {
        chmod 0640 "$UCM_DST/$BOOT_REL"
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$refresh_chmod_out" 2>&1; then
    fail "ok+MISMATCH refresh TOCTOU (chmod drift) must fail closed"
else
    ok
fi
assert_contains "changed during backup baseline refresh" "$refresh_chmod_out" "ok+MISMATCH refresh TOCTOU (chmod) logs message"
assert_eq "640" "$(stat -c '%a' "$UCM_DST/$BOOT_REL")" "ok+MISMATCH refresh TOCTOU (chmod) preserves 0640"
assert_eq "1" "$(boot_backup_count)" "ok+MISMATCH refresh TOCTOU (chmod) mock backup keeps count 1"

# Live file unreadable (chmod 000 when non-root) in compare-backup -> rc=3 (not 4).
if [ "$(id -u)" -ne 0 ]; then
    reset_boot_sandbox
    DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    b1="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
    chmod 000 "$UCM_DST/$BOOT_REL"
    set +e
    SUDO_N_TRUE_FAIL=1 ssm4567_bootsequence_compare_backup "$UCM_DST/$BOOT_REL" "$b1"
    live_unr_rc=$?
    set -e
    chmod 644 "$UCM_DST/$BOOT_REL"
    assert_eq "3" "$live_unr_rc" "compare-backup must return 3 (not 4) when live file is unreadable"
fi

# f) bootsequence_pkg_id provenance tests (isolated PATH excluding host pkg managers).
BASE_PKG_BIN="$SANDBOX/base-pkg-bin"
rm -rf "$BASE_PKG_BIN"
mkdir -p "$BASE_PKG_BIN"
_old_ifs="$IFS"
IFS=:
for _d in $PATH; do
    [ -d "$_d" ] || continue
    for _t in "$_d"/*; do
        [ -e "$_t" ] || continue
        _bn="${_t##*/}"
        case "$_bn" in
            dpkg-query | rpm | pacman) continue ;;
        esac
        [ -e "$BASE_PKG_BIN/$_bn" ] || ln -s "$_t" "$BASE_PKG_BIN/$_bn"
    done
done
IFS="$_old_ifs"

PKG_STUB_BIN="$SANDBOX/pkg-stub-bin"
rm -rf "$PKG_STUB_BIN"
mkdir -p "$PKG_STUB_BIN"
PKG_PATH="$PKG_STUB_BIN:$BASE_PKG_BIN"

make_dpkg_stub() {
    rm -f "$PKG_STUB_BIN/dpkg-query" "$PKG_STUB_BIN/rpm" "$PKG_STUB_BIN/pacman"
    cat > "$PKG_STUB_BIN/dpkg-query" << 'EOF'
#!/bin/sh
if [ "${DPKG_MODE:-}" = "dberr" ]; then
    echo "dpkg-query: error: failed to open lock" >&2
    exit 2
fi
if [ "${1:-}" = "-S" ]; then
    target="${3:-}"
    case "${DPKG_MODE:-owned}" in
        unowned)
            echo "dpkg-query: no path found matching pattern $target" >&2
            exit 1
            ;;
        div_from)
            echo "diversion by otherpkg from: $target"
            echo "alsa-ucm-conf: $target"
            exit 0
            ;;
        div_to)
            echo "diversion by otherpkg to: $target"
            echo "alsa-ucm-conf: $target"
            exit 0
            ;;
        local_div)
            echo "local diversion from: $target"
            echo "alsa-ucm-conf: $target"
            exit 0
            ;;
        local_div_to)
            echo "local diversion to: $target"
            echo "alsa-ucm-conf: $target"
            exit 0
            ;;
        *)
            echo "alsa-ucm-conf: $target"
            exit 0
            ;;
    esac
fi
if [ "${1:-}" = "-W" ]; then
    printf '%s\n' "${DPKG_VER:-1.0}"
    exit 0
fi
exit 2
EOF
    chmod +x "$PKG_STUB_BIN/dpkg-query"
}

make_rpm_stub() {
    rm -f "$PKG_STUB_BIN/dpkg-query" "$PKG_STUB_BIN/rpm" "$PKG_STUB_BIN/pacman"
    cat > "$PKG_STUB_BIN/rpm" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "-qf" ]; then
    printf 'alsa-ucm-conf=0:%s-1.fc42.noarch\n' "${RPM_VER:-1.0}"
    exit 0
fi
if [ "${1:-}" = "-Vf" ]; then
    target="${3:-}"
    case "${RPM_VF_MODE:-match}" in
        match)
            exit 0
            ;;
        sibling_suffix)
            printf 'S.5....T.    /prefix%s\n' "$target"
            exit 1
            ;;
        target5)
            printf 'S.5....T.    %s\n' "$target"
            exit 1
            ;;
        perm_only)
            printf '.M.......    %s\n' "$target"
            exit 1
            ;;
        missing)
            printf 'missing     %s\n' "$target"
            exit 1
            ;;
        *)
            exit 2
            ;;
    esac
fi
exit 2
EOF
    chmod +x "$PKG_STUB_BIN/rpm"
}

make_pacman_stub() {
    rm -f "$PKG_STUB_BIN/dpkg-query" "$PKG_STUB_BIN/rpm" "$PKG_STUB_BIN/pacman"
    cat > "$PKG_STUB_BIN/pacman" << 'EOF'
#!/bin/sh
case "${1:-}" in
    -Qoq)
        printf 'alsa-ucm-conf\n'
        exit 0
        ;;
    -Q)
        printf 'alsa-ucm-conf %s-1\n' "${PAC_VER:-1.0}"
        exit 0
        ;;
    -Qkk)
        target="${PAC_TARGET:-}"
        case "${PAC_QKK_MODE:-nomtree}" in
            nomtree)
                printf 'warning: alsa-ucm-conf: no mtree file\n'
                exit 1
                ;;
            mtime_and_md5)
                printf 'warning: alsa-ucm-conf: %s (Modification time mismatch)\n' "$target"
                printf 'warning: alsa-ucm-conf: %s (MD5 checksum mismatch)\n' "$target"
                printf 'alsa-ucm-conf: 10 total files, 1 altered file\n'
                exit 1
                ;;
            sibling_bak)
                printf 'warning: alsa-ucm-conf: %s.bak (MD5 checksum mismatch)\n' "$target"
                printf 'alsa-ucm-conf: 10 total files, 10 altered files\n'
                exit 1
                ;;
            *)
                exit 2
                ;;
        esac
        ;;
esac
exit 2
EOF
    chmod +x "$PKG_STUB_BIN/pacman"
}

# Fresh install on 255 with dpkg v1 -> records bootsequence_pkg_id=dpkg:alsa-ucm-conf=1.0.
make_dpkg_stub
reset_boot_sandbox
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "fresh install records dpkg v1 provenance"
b1_pkg="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"

# Idempotent reinstall on same v1 -> keeps B1 and pkg_id=v1 (backup count = 1).
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "1" "$(boot_backup_count)" "same pkg v1 reinstall keeps backup count 1"
assert_eq "$b1_pkg" "$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)" "same pkg v1 keeps B1"
assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "same pkg v1 keeps pkg_id"

# cur_pkg DB error (rc=2) or unowned (rc=1) with non-empty rec_pkg -> distinct warnings, --uninstall guidance, keeps B1 + rec_pkg.
for bad_pkg_case in "dberr:2:Cannot verify current package ownership for tracked" "unowned:1:No package currently owns tracked"; do
    IFS=: read -r bad_pkg_mode bad_pkg_rc bad_pkg_msg <<< "$bad_pkg_case"
    : > "$WARN_LOG"
    PATH="$PKG_PATH" DPKG_MODE="$bad_pkg_mode" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    assert_contains "$bad_pkg_msg" "$WARN_LOG" "dpkg $bad_pkg_mode warns distinctly"
    assert_contains "do NOT run --uninstall directly" "$WARN_LOG" "dpkg $bad_pkg_mode warns not to run --uninstall directly"
    if [ "$bad_pkg_rc" = "2" ]; then
        assert_contains "rc=$bad_pkg_rc)" "$WARN_LOG" "dpkg $bad_pkg_mode logs rc=$bad_pkg_rc"
    fi
    assert_eq "1" "$(boot_backup_count)" "dpkg $bad_pkg_mode keeps backup count 1"
    assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "dpkg $bad_pkg_mode keeps rec_pkg"
done

# dpkg diversion lines -> rc=2.
for div_mode in div_from div_to local_div local_div_to; do
    set +e
    PATH="$PKG_PATH" DPKG_MODE="$div_mode" ssm4567_bootsequence_pkg_id "$UCM_DST/$BOOT_REL" > /dev/null
    div_rc=$?
    set -e
    assert_eq "2" "$div_rc" "dpkg diversion ($div_mode) returns rc=2"
done

# Byte-identical native-191 upgrade (cur_pkg=v2 != rec_pkg=v1) WITH matching md5sums -> refreshes B2 & updates pkg_id=v2; rollback preserves v2 191.
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/boot-v2-native-identical.conf"
rm -rf "$CROS_DPKG_INFO_DIR"
mkdir -p "$CROS_DPKG_INFO_DIR"
v2_real_path="$(readlink -f "$UCM_DST/$BOOT_REL")"
v2_rel_path="${v2_real_path#/}"
v2_md5="$(md5sum "$UCM_DST/$BOOT_REL" | awk '{print $1}')"
printf '%s  %s\n' "$v2_md5" "$v2_rel_path" > "$CROS_DPKG_INFO_DIR/alsa-ucm-conf.md5sums"
PATH="$PKG_PATH" DPKG_VER="2.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "2" "$(boot_backup_count)" "byte-identical v2 upgrade (ship_rc=0) creates refreshed baseline B2"
b2_pkg="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
if [ "$b2_pkg" != "$b1_pkg" ]; then ok; else fail "v2 upgrade baseline B2 must differ from B1"; fi
assert_eq "dpkg:alsa-ucm-conf=2.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "v2 upgrade updates pkg_id"
set +e
rollback_component "audio" > "$SANDBOX/rollback-pkg-v2.out" 2>&1
rb_v2_rc=$?
set -e
assert_eq "0" "$rb_v2_rc" "rollback after byte-identical v2 upgrade succeeds"
assert_cmp_files "$SANDBOX/boot-v2-native-identical.conf" "$UCM_DST/$BOOT_REL" "rollback preserves byte-identical v2 191"

# pacman -Qkk edge cases.
make_pacman_stub
reset_boot_sandbox
write_boot_fixture 191 191
for pac_case in "nomtree:2" "mtime_and_md5:1" "sibling_bak:0"; do
    pac_mode="${pac_case%%:*}"
    pac_exp="${pac_case#*:}"
    set +e
    PATH="$PKG_PATH" PAC_QKK_MODE="$pac_mode" PAC_TARGET="$UCM_DST/$BOOT_REL" \
        ssm4567_bootsequence_pkg_matches_shipped "$UCM_DST/$BOOT_REL" "pacman:alsa-ucm-conf=1.0"
    pac_rc=$?
    set -e
    assert_eq "$pac_exp" "$pac_rc" "pacman -Qkk $pac_mode returns rc=$pac_exp"
done

# rpm -Vf edge cases.
make_rpm_stub
reset_boot_sandbox
write_boot_fixture 191 191
for rpm_case in "sibling_suffix:0" "target5:1" "perm_only:2" "missing:2"; do
    rpm_mode="${rpm_case%%:*}"
    rpm_exp="${rpm_case#*:}"
    set +e
    PATH="$PKG_PATH" RPM_VF_MODE="$rpm_mode" \
        ssm4567_bootsequence_pkg_matches_shipped "$UCM_DST/$BOOT_REL" "rpm:alsa-ucm-conf=1.0"
    rpm_rc=$?
    set -e
    assert_eq "$rpm_exp" "$rpm_rc" "rpm -Vf $rpm_mode returns rc=$rpm_exp"
done

# atomic force=1 clears stale bootsequence_pkg_id.
make_dpkg_stub
reset_boot_sandbox
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "before force=1 pkg_id set"
assert_success backup_file_manifest_aware "$UCM_DST/$BOOT_REL" "audio" 1
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "force=1 clears stale bootsequence_pkg_id atomically"

# Pre-provenance (rec_pkg="") with pkg_matches_shipped via rpm:
#   rc=0 refreshes baseline; rc=1 keeps B1 and stamps pkg_id; rc=2 leaves pre-provenance.
make_rpm_stub
for ship_mode in "match:2:rpm:alsa-ucm-conf=0:1.0-1.fc42.noarch" "target5:1:rpm:alsa-ucm-conf=0:1.0-1.fc42.noarch" "missing:1:"; do
    IFS=: read -r vf_m exp_cnt exp_pid <<< "$ship_mode"
    reset_boot_sandbox
    DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "pre-provenance ($vf_m) starts with empty pkg_id"
    PATH="$PKG_PATH" RPM_VER="1.0" RPM_VF_MODE="$vf_m" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    assert_eq "$exp_cnt" "$(boot_backup_count)" "pre-provenance ($vf_m) backup count"
    assert_eq "$exp_pid" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "pre-provenance ($vf_m) resulting pkg_id"
done

# cur_pkg TOCTOU during patch -> aborts rc=1 without stamping wrong pkg_id.
reset_boot_sandbox
toctou_pkg_cnt="$SANDBOX/toctou-pkg-cnt"
printf '0\n' > "$toctou_pkg_cnt"
patch_pkg_toctou_out="$SANDBOX/patch-pkg-toctou.out"
if (
    ssm4567_bootsequence_pkg_id() {
        local c
        c="$(cat "$toctou_pkg_cnt")"
        printf '%s\n' "$((c + 1))" > "$toctou_pkg_cnt"
        if [ "$c" -eq 0 ]; then
            printf 'dpkg:alsa-ucm-conf=1.0\n'
        else
            printf 'dpkg:alsa-ucm-conf=2.0\n'
        fi
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$patch_pkg_toctou_out" 2>&1; then
    fail "cur_pkg TOCTOU during patch must abort rc=1"
else
    ok
fi
assert_contains "Package ownership for" "$patch_pkg_toctou_out" "cur_pkg TOCTOU during patch logs ownership error"
assert_contains "changed while patching" "$patch_pkg_toctou_out" "cur_pkg TOCTOU during patch mentions changed while patching"
assert_eq "1" "$(boot_backup_count)" "cur_pkg TOCTOU during patch recorded backup"
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "cur_pkg TOCTOU during patch must not stamp wrong pkg_id"

# cur_pkg TOCTOU during refresh -> aborts rc=1 without stamping wrong pkg_id.
reset_boot_sandbox
PATH="$PKG_PATH" RPM_VER="1.0" RPM_VF_MODE="match" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
write_boot_fixture 191 191
printf '# refresh-pkg-toctou\n' >> "$UCM_DST/$BOOT_REL"
printf '0\n' > "$toctou_pkg_cnt"
refresh_pkg_toctou_out="$SANDBOX/refresh-pkg-toctou.out"
if (
    ssm4567_bootsequence_pkg_id() {
        local c
        c="$(cat "$toctou_pkg_cnt")"
        printf '%s\n' "$((c + 1))" > "$toctou_pkg_cnt"
        if [ "$c" -eq 0 ]; then
            printf 'rpm:alsa-ucm-conf=2.0\n'
        else
            printf 'rpm:alsa-ucm-conf=3.0\n'
        fi
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$refresh_pkg_toctou_out" 2>&1; then
    fail "cur_pkg TOCTOU during refresh must abort rc=1"
else
    ok
fi
assert_contains "Package ownership for" "$refresh_pkg_toctou_out" "cur_pkg TOCTOU during refresh logs ownership error"
assert_contains "changed during backup baseline refresh" "$refresh_pkg_toctou_out" "cur_pkg TOCTOU during refresh mentions changed during refresh"
assert_eq "2" "$(boot_backup_count)" "cur_pkg TOCTOU during refresh recorded refreshed backup B2"
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "cur_pkg TOCTOU during refresh must not stamp wrong pkg_id"

# DRY_RUN=1 never writes bootsequence_pkg_id on paths that would stamp it under DRY_RUN=0:
# (a) pre-provenance rpm ship_rc=1 (target5) under DRY_RUN=1 leaves pkg_id empty.
make_rpm_stub
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "dry-run (a) starts without pkg_id"
PATH="$PKG_PATH" RPM_VER="1.0" RPM_VF_MODE="target5" DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "DRY_RUN=1 pre-provenance target5 must not stamp pkg_id"
assert_eq "1" "$(boot_backup_count)" "DRY_RUN=1 pre-provenance target5 keeps backup count 1"

# (b) fresh 255 -> 191 patch with dpkg v1 under DRY_RUN=1 leaves target, backups, and manifest untouched.
make_dpkg_stub
reset_boot_sandbox
cp -a "$UCM_DST/$BOOT_REL" "$SANDBOX/dry-run-fresh-255.before"
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=1 assert_success fix_ucm_ssm4567_bootsequence
assert_cmp_files "$SANDBOX/dry-run-fresh-255.before" "$UCM_DST/$BOOT_REL" "DRY_RUN=1 fresh 255 leaves target untouched"
assert_eq "0" "$(boot_backup_count)" "DRY_RUN=1 fresh 255 creates 0 backups"
assert_eq "0" "$(boot_manifest_count)" "DRY_RUN=1 fresh 255 creates 0 manifest entries"
if [ -f "$SANDBOX/manifest/install-manifest.json" ]; then
    fail "DRY_RUN=1 fresh 255 must not create manifest"
else
    ok
fi

# Direct DRY_RUN=1 set_pkg_id call is a no-op.
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
DRY_RUN=1 assert_success ssm4567_bootsequence_manifest_set_pkg_id "$UCM_DST/$BOOT_REL" "dpkg:alsa-ucm-conf=9.9"
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "DRY_RUN=1 set_pkg_id is a no-op"

# Non-string pre-existing bootsequence_pkg_id rejected rc=2.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
python3 - "$SANDBOX/manifest/install-manifest.json" "$UCM_DST/$BOOT_REL" << 'PY'
import json, sys
p, target = sys.argv[1], sys.argv[2]
data = json.load(open(p))
for r in data["records"]:
    if r.get("target") == target:
        r["bootsequence_pkg_id"] = 123
json.dump(data, open(p, "w"))
PY
set +e
ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL" > /dev/null
ns_get_rc=$?
DRY_RUN=0 ssm4567_bootsequence_manifest_set_pkg_id "$UCM_DST/$BOOT_REL" "dpkg:alsa-ucm-conf=1.0" > /dev/null 2> "$SANDBOX/nonstring-set.err"
ns_set_rc=$?
set -e
assert_eq "2" "$ns_get_rc" "non-string bootsequence_pkg_id get returns rc=2"
assert_eq "2" "$ns_set_rc" "non-string bootsequence_pkg_id set returns rc=2"
assert_contains '"bootsequence_pkg_id" is not a string' "$SANDBOX/nonstring-set.err" "non-string bootsequence_pkg_id set reports exact error"

# SUDO_PYTHON_FAIL=1 triggers on set_pkg_id (proves direct 'sudo python3 -c', no env wrapper).
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
set +e
SUDO_PYTHON_FAIL=1 DRY_RUN=0 ssm4567_bootsequence_manifest_set_pkg_id "$UCM_DST/$BOOT_REL" "dpkg:alsa-ucm-conf=1.0" > /dev/null 2>&1
sudo_py_rc=$?
set -e
assert_eq "1" "$sudo_py_rc" "SUDO_PYTHON_FAIL=1 fails set_pkg_id with exact rc=1"
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "SUDO_PYTHON_FAIL=1 leaves bootsequence_pkg_id unchanged"

echo ""
# ---------------------------------------------------------------------------
# 14. Round 3 tests: R3-01 (<...> includes), R3-02 (card-ID resolution),
#     Dot P2/P3 (pre-mute, DSP readback, step 3/4/5 gating, R3-03 pkg checks)
# ---------------------------------------------------------------------------

# 14a) R3-01: ALSA native '<...>' include directives rejected everywhere
#      outside '#' comments and quoted strings.
for r3_inc_case in \
    'bare:<inc.conf>\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'confdir:<confdir:x.conf>\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'spaced:< inc.conf >\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'newline:<\ninc.conf>\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'after_comment:# comment\n<inc.conf>\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'after_splice:\\\n<inc.conf>\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'mid_dotted:a.<inc.conf>BootSequence\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'double_angle:<<inc.conf>>\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'unclosed:<inc.conf\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n'; do
    r3_lbl="${r3_inc_case%%:*}"
    r3_body="${r3_inc_case#*:}"
    run_r2_reject "r3:$r3_lbl" "$r3_body" "ALSA '<...>' include directive"
done
for r3_fbs_case in \
    'fixed_bs_bracket:FixedBootSequence [ <inc.conf> ]\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'fixed_bs_rbracket:FixedBootSequence [ <a]b.conf> ]\nBootSequence [\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n'; do
    r3_lbl="${r3_fbs_case%%:*}"
    r3_body="${r3_fbs_case#*:}"
    run_r2_reject "r3:$r3_lbl" "$r3_body" "ALSA '<...>' include directive inside FixedBootSequence"
done
for r3_bs_case in \
    'cset_inc:BootSequence [\n\tcset <inc.conf>\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n' \
    'cset_eq_inc:BootSequence [\n\tcset=<inc.conf>\n\tcset "name='\''Left Master Playback Volume'\'' 191"\n\tcset "name='\''Right Master Playback Volume'\'' 191"\n]\n'; do
    r3_lbl="${r3_bs_case%%:*}"
    r3_body="${r3_bs_case#*:}"
    run_r2_reject "r3:$r3_lbl" "$r3_body" "ALSA '<...>' include directive inside BootSequence"
done
run_r2_reject "r3:attached_bs" "BootSequence<inc.conf>\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "BootSequence not followed by '['"
run_r2_reject "r3:bs_eq" "BootSequence=<inc.conf>\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "BootSequence not followed by '['"
run_r2_reject "r3:cset_quoted_inc" "BootSequence [\n\tcset \"x\"<inc.conf>\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "unexpected trailing characters after quoted cset argument in BootSequence"
run_r2_reject "r3:fixed_bs_brace" "FixedBootSequence { <inc.conf> }\nBootSequence [\n\tcset \"name='Left Master Playback Volume' 191\"\n\tcset \"name='Right Master Playback Volume' 191\"\n]\n" "FixedBootSequence not followed by '['"

# Allow cases: '<...>' inside '#' comment and inside quoted cset string.
reset_boot_sandbox
cat > "$UCM_DST/$BOOT_REL" << 'EOF'
Syntax 6
# Contact <email@example.com>
BootSequence [
	cset "name='Aux <foo>' 0"
	cset "name='Left Master Playback Volume' 191"
	cset "name='Right Master Playback Volume' 191"
]
EOF
: > "$WARN_LOG"
assert_success check_ucm_ssm4567_bootsequence
assert_eq "0" "$(wc -l < "$WARN_LOG")" "r3: comment <email@example.com> and quoted Aux <foo> accepted"

# 14b) R3-02: avs_is_valid_card_id and avs_resolve_card_id unit tests.
for bad_cid in "" "-h" "--help" "-I" "." ".." "bad/id" "bad id"; do
    if avs_is_valid_card_id "$bad_cid"; then
        fail "avs_is_valid_card_id must reject '$bad_cid'"
    else
        ok
    fi
done
for good_cid in "SSM4567" "avsssm4567" "my.card-1"; do
    if avs_is_valid_card_id "$good_cid"; then
        ok
    else
        fail "avs_is_valid_card_id must accept '$good_cid'"
    fi
done

run_resolve_case() {
    # $1=label $2=role $3=cards_file $4=expected_rc $5=expected_out [$6=sysfs_dir]
    local label="$1" role="$2" cfile="$3" exp_rc="$4" exp_out="$5" sdir="${6:-}"
    local out="" rc=0
    set +e
    if [ -n "$sdir" ]; then
        out="$(CROS_ASOUND_CARDS_FILE="$cfile" CROS_ASOUND_SYSFS_DIR="$sdir" avs_resolve_card_id "$role")"
    else
        out="$(CROS_ASOUND_CARDS_FILE="$cfile" CROS_ASOUND_SYSFS_DIR="" avs_resolve_card_id "$role")"
    fi
    rc=$?
    set -e
    assert_eq "$exp_rc" "$rc" "resolve($label) rc"
    assert_eq "$exp_out" "$out" "resolve($label) stdout"
}

cards_r3="$SANDBOX/r3-cards"
printf ' 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567\n' > "$cards_r3"
run_resolve_case "modern" ssm4567 "$cards_r3" 0 "SSM4567"
run_resolve_case "legacy" ssm4567 "$CARDS_LEGACY" 0 "avsssm4567"
printf ' 0 [SSM4567_1      ]: avs_ssm4567 - AVS I2S SSM4567\n' > "$cards_r3"
run_resolve_case "collision" ssm4567 "$cards_r3" 0 "SSM4567_1"
printf ' 0 [speakers       ]: avs_ssm4567 - Custom Speakers\n' > "$cards_r3"
run_resolve_case "custom ID" ssm4567 "$cards_r3" 0 "speakers"
printf ' 0 [SSM4567        ]: snd_dummy - Dummy\n' > "$cards_r3"
run_resolve_case "spoofed SSM4567" ssm4567 "$cards_r3" 3 ""
printf ' 0 [my_ssm4567_x   ]: snd_dummy - Dummy\n' > "$cards_r3"
run_resolve_case "spoofed *ssm4567*" ssm4567 "$cards_r3" 3 ""
printf ' 0 [bad line avs_ssm4567\n' > "$cards_r3"
run_resolve_case "malformed w/ avs_ssm4567" ssm4567 "$cards_r3" 3 ""
printf ' 0 [bad line avs_ssm4567_foo\n' > "$cards_r3"
run_resolve_case "malformed w/ avs_ssm4567_foo" ssm4567 "$cards_r3" 1 ""
printf ' 0 [PCH            ]: HDA-Intel - HDA Intel PCH [HDMI]\n' > "$cards_r3"
run_resolve_case "HDA-Intel [HDMI] not false-positived" hdmi "$cards_r3" 1 ""
run_resolve_case "unreadable" ssm4567 "$SANDBOX/does-not-exist-cards" 2 ""
mkdir -p "$SANDBOX/cards-is-dir"
run_resolve_case "dir as cards file" ssm4567 "$SANDBOX/cards-is-dir" 2 ""
run_resolve_case ">1 match" ssm4567 "$CARDS_AMBIG" 3 ""
run_resolve_case "absent" ssm4567 "$CARDS_EMPTY" 1 ""

# sysfs cross-checks (id mismatch, driver mismatch, extra card, matching, missing readlink).
sysfs_r3="$SANDBOX/r3-sysfs"
rm -rf "$sysfs_r3"
mkdir -p "$sysfs_r3/card0/device" "$sysfs_r3/drivers/avs_ssm4567" "$sysfs_r3/drivers/other_drv"
printf ' 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567\n' > "$cards_r3"
printf 'SSM4567\n' > "$sysfs_r3/card0/id"
ln -s "$sysfs_r3/drivers/avs_ssm4567" "$sysfs_r3/card0/device/driver"
run_resolve_case "sysfs matching" ssm4567 "$cards_r3" 0 "SSM4567" "$sysfs_r3"

printf 'WRONGID\n' > "$sysfs_r3/card0/id"
run_resolve_case "sysfs id mismatch" ssm4567 "$cards_r3" 3 "" "$sysfs_r3"

printf 'SSM4567\n' > "$sysfs_r3/card0/id"
rm -f "$sysfs_r3/card0/device/driver"
ln -s "$sysfs_r3/drivers/other_drv" "$sysfs_r3/card0/device/driver"
run_resolve_case "sysfs driver mismatch" ssm4567 "$cards_r3" 3 "" "$sysfs_r3"

# Missing readlink skips driver symlink check (id still matches -> rc 0).
noreadlink_bin="$SANDBOX/noreadlink-bin"
rm -rf "$noreadlink_bin"
mkdir -p "$noreadlink_bin"
_old_ifs="$IFS"
IFS=:
for _d in $PATH; do
    [ -d "$_d" ] || continue
    for _t in "$_d"/*; do
        [ -e "$_t" ] || continue
        _bn="${_t##*/}"
        [ "$_bn" = "readlink" ] && continue
        [ -e "$noreadlink_bin/$_bn" ] || ln -s "$_t" "$noreadlink_bin/$_bn"
    done
done
IFS="$_old_ifs"
PATH="$noreadlink_bin" run_resolve_case "missing readlink skips driver check" ssm4567 "$cards_r3" 0 "SSM4567" "$sysfs_r3"

# sysfs extra card with avs_ssm4567 driver -> rc 3.
rm -f "$sysfs_r3/card0/device/driver"
ln -s "$sysfs_r3/drivers/avs_ssm4567" "$sysfs_r3/card0/device/driver"
mkdir -p "$sysfs_r3/card1/device"
printf 'SSM4567_1\n' > "$sysfs_r3/card1/id"
ln -s "$sysfs_r3/drivers/avs_ssm4567" "$sysfs_r3/card1/device/driver"
run_resolve_case "sysfs extra card" ssm4567 "$cards_r3" 3 "" "$sysfs_r3"

# Source-time CROS_ASOUND_SYSFS_DIR="" sets ASOUND_SYSFS_DIR to empty.
sysfs_src_val="$(env -u CROS_ASOUND_CARDS_FILE CROS_ASOUND_SYSFS_DIR="" bash -c 'source "$1"; printf "<%s>\n" "$ASOUND_SYSFS_DIR"' _ "$INSTALLER")"
assert_eq "<>" "$sysfs_src_val" "source-time CROS_ASOUND_SYSFS_DIR=\"\" disables sysfs"

# Legacy avsssm4567 through fix_mixers and install_audio (safe 191 vs unsafe 255).
CROS_ASOUND_CARDS_FILE="$CARDS_LEGACY" AMIXER_CARD_ID="avsssm4567" AMIXER_CARD_PRESENT=1 \
    AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers legacy avsssm4567 191 rc"
assert_eq "1" "$FIX_MIXERS_SSM_SAFE" "fix_mixers legacy avsssm4567 191 SAFE=1"
assert_eq "avsssm4567" "$FIX_MIXERS_SSM_CARD" "fix_mixers legacy card captured"
assert_contains "-cavsssm4567 cset name=Left Master Playback Volume 191" "$AMIXER_LOG" "fix_mixers uses -cavsssm4567"
assert_contains "store avsssm4567" "$ALSACTL_LOG" "fix_mixers stores avsssm4567"

CROS_ASOUND_CARDS_FILE="$CARDS_LEGACY" AMIXER_CARD_ID="avsssm4567" AMIXER_CARD_PRESENT=1 \
    AMIXER_MASTER_LEFT_VALUE=255 AMIXER_MASTER_RIGHT_VALUE=191 run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "fix_mixers legacy avsssm4567 unsafe 255 rc"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "fix_mixers legacy avsssm4567 unsafe 255 SAFE=0"
assert_not_contains "store" "$ALSACTL_LOG" "fix_mixers legacy unsafe skips store"

# 14c) Dot P2 / Dot #2 P2: full pre-mute ordering + fault injection.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE=1500000000 run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers full order rc"
assert_eq "1" "$FIX_MIXERS_SSM_SAFE" "fix_mixers full order SAFE=1"
assert_log_before "cset name=Left Speaker Switch off" "cget name=Left Speaker Switch" "$MIXER_ORDER_LOG" "order: Left Speaker off before readback"
assert_log_before "cset name=Right Speaker Switch off" "cget name=Right Speaker Switch" "$MIXER_ORDER_LOG" "order: Right Speaker off before readback"
assert_log_before "cset name=Left Amplifier Boost Switch off" "cget name=Left Amplifier Boost Switch" "$MIXER_ORDER_LOG" "order: Left Boost off before readback"
assert_log_before "cset name=Right Amplifier Boost Switch off" "cget name=Right Amplifier Boost Switch" "$MIXER_ORDER_LOG" "order: Right Boost off before readback"
assert_log_before "cget name=Right Amplifier Boost Switch" "cset name=Left Master Playback Volume 191" "$MIXER_ORDER_LOG" "order: pre-mute readback before Master cset"
assert_log_before "cset name=DSP Volume 1500000000" "cget name=DSP Volume" "$MIXER_ORDER_LOG" "order: DSP cset before DSP cget"
assert_log_before "cget name=DSP Volume" "cset name=Left Speaker Switch on" "$MIXER_ORDER_LOG" "order: DSP cget before Left Speaker on"
assert_log_before "cset name=Right Amplifier Boost Switch on" "alsactl store SSM4567" "$MIXER_ORDER_LOG" "order: switches on before card-scoped store"

# Fallback ordering: DSP 0,100 -> 2147483647 -> post-fallback cget -> switches on -> store SSM4567.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE="0,100" AMIXER_DSP_FALLBACK_VALUE="2147483647,2147483647" run_fix_mixers_case
assert_eq "0" "$FIX_MIXERS_RC" "fix_mixers DSP fallback ok rc"
assert_log_before "cset name=DSP Volume 2147483647" "cset name=Left Speaker Switch on" "$MIXER_ORDER_LOG" "order: DSP fallback before switch on"
assert_eq "2" "$(grep -cF 'cget name=DSP Volume' "$MIXER_ORDER_LOG")" "DSP fallback performs post-fallback cget"
dsp_fb_cget2_line="$(grep -n -F -- 'cget name=DSP Volume' "$MIXER_ORDER_LOG" | sed -n '2p' | cut -d: -f1)"
dsp_fb_sw_on_line="$(grep -n -F -- 'cset name=Left Speaker Switch on' "$MIXER_ORDER_LOG" | head -n 1 | cut -d: -f1)"
dsp_fb_store_line="$(grep -n -F -- 'alsactl store SSM4567' "$MIXER_ORDER_LOG" | head -n 1 | cut -d: -f1)"
if [ -n "$dsp_fb_cget2_line" ] && [ -n "$dsp_fb_sw_on_line" ] && [ -n "$dsp_fb_store_line" ] \
    && [ "$dsp_fb_cget2_line" -lt "$dsp_fb_sw_on_line" ] && [ "$dsp_fb_sw_on_line" -lt "$dsp_fb_store_line" ]; then
    ok
else
    fail "DSP fallback 2nd cget must precede Left Speaker Switch on and alsactl store SSM4567 (got lines $dsp_fb_cget2_line / $dsp_fb_sw_on_line / $dsp_fb_store_line)"
fi

# pre_mute fail: lowers Master to 191, skips DSP/enable/store, SAFE=0, rc=1, never says 'confirmed off'/'left muted'.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 \
    AMIXER_SW_CSET_OFF_FAIL="Left Speaker Switch" AMIXER_SW_STUCK_ON="Right Speaker Switch" \
    AMIXER_SW_CGET_FAIL="Left Amplifier Boost Switch" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "pre_mute fail rc"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "pre_mute fail SAFE=0"
assert_contains "cset name=Left Master Playback Volume 191" "$AMIXER_LOG" "pre_mute fail still lowers Left Master to 191"
assert_contains "cset name=Right Master Playback Volume 191" "$AMIXER_LOG" "pre_mute fail still lowers Right Master to 191"
assert_not_contains "cset name=DSP Volume" "$AMIXER_LOG" "pre_mute fail skips DSP"
assert_not_contains "Switch on" "$AMIXER_LOG" "pre_mute fail skips switch on"
assert_not_contains "store" "$ALSACTL_LOG" "pre_mute fail skips alsactl store"
assert_contains "could NOT verify all 4 Speaker/Boost switches are off" "$WARN_LOG" "pre_mute fail states mute unverified"
assert_not_contains "confirmed off" "$WARN_LOG" "pre_mute fail must never claim confirmed off"
assert_not_contains "left muted" "$WARN_LOG" "pre_mute fail must never claim left muted"

# master_ok=0: confirmed off vs unverified mute distinct messages.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CSET_FAIL=1 run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "master_ok=0 confirmed off rc"
assert_contains "all 4 Speaker/Boost switches confirmed off" "$WARN_LOG" "master_ok=0 confirmed off message"

CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CSET_FAIL=1 \
    AMIXER_SW_CGET_FAIL="Left Speaker Switch" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "master_ok=0 unverified mute rc"
assert_contains "could NOT verify all 4 Speaker/Boost switches are off" "$WARN_LOG" "master_ok=0 unverified mute message"
assert_not_contains "confirmed off" "$WARN_LOG" "master_ok=0 unverified mute must not claim confirmed off"

# DSP Volume faults: fail / missing / multiple / malformed / 00 / post-fallback 0 / fb cset fail / fb cget fail.
for dsp_fault_case in \
    "cset_fail|Failed to set DSP Volume on SSM4567" \
    "missing|Could not read back DSP Volume on SSM4567" \
    "multiple|DSP Volume readback on SSM4567 is malformed or missing values (parse_rc=2)" \
    "malformed|DSP Volume readback on SSM4567 is malformed or missing values (parse_rc=2)" \
    "leading_zero|DSP Volume readback on SSM4567 is malformed or missing values (parse_rc=2)" \
    "fb_still_zero|DSP Volume on SSM4567 still muted or malformed after fallback to 2147483647 (parse_rc=1)" \
    "fb_cset_fail|Failed to raise muted DSP Volume on SSM4567 to 2147483647" \
    "fb_cget_fail|DSP Volume on SSM4567 unreadable after fallback to 2147483647"; do
    df_name="${dsp_fault_case%%|*}"
    df_warn="${dsp_fault_case#*|}"
    case "$df_name" in
        fb_still_zero)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE=0 AMIXER_DSP_FALLBACK_VALUE=0 run_fix_mixers_case
            assert_contains "cset name=DSP Volume 2147483647" "$AMIXER_LOG" "DSP fault $df_name invoked fallback"
            assert_eq "2" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name performed 2nd DSP cget"
            ;;
        fb_cset_fail)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE=0 AMIXER_DSP_FB_CSET_FAIL=1 run_fix_mixers_case
            assert_contains "cset name=DSP Volume 2147483647" "$AMIXER_LOG" "DSP fault $df_name attempted fallback"
            assert_eq "1" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name skipped 2nd DSP cget after fallback cset fail"
            ;;
        fb_cget_fail)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE=0 AMIXER_DSP_FB_CGET_FAIL=1 run_fix_mixers_case
            assert_contains "cset name=DSP Volume 2147483647" "$AMIXER_LOG" "DSP fault $df_name invoked fallback"
            assert_eq "2" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name attempted 2nd DSP cget"
            ;;
        cset_fail)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_CSET_FAIL=1 run_fix_mixers_case
            assert_contains "cset name=DSP Volume 1500000000" "$AMIXER_LOG" "DSP fault $df_name attempted DSP cset"
            assert_not_contains "cget name=DSP Volume" "$AMIXER_LOG" "DSP fault $df_name skipped DSP cget"
            ;;
        missing)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_CGET_FAIL=1 run_fix_mixers_case
            assert_eq "1" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name attempted DSP cget"
            ;;
        multiple)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_RAW=$'numid=1\n  : values=1500\n  : values=1500\n' run_fix_mixers_case
            assert_eq "1" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name read DSP once"
            ;;
        malformed)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE="bad" run_fix_mixers_case
            assert_eq "1" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name read DSP once"
            ;;
        leading_zero)
            CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
                AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_DSP_VALUE="00" run_fix_mixers_case
            assert_eq "1" "$(grep -cF 'cget name=DSP Volume' "$AMIXER_LOG")" "DSP fault $df_name read DSP once"
            ;;
    esac
    assert_eq "1" "$FIX_MIXERS_RC" "DSP fault $df_name rc"
    assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "DSP fault $df_name SAFE=0"
    assert_contains "$df_warn" "$WARN_LOG" "DSP fault $df_name distinct warning"
    assert_not_contains "Switch on" "$AMIXER_LOG" "DSP fault $df_name leaves switches off"
    assert_not_contains "store" "$ALSACTL_LOG" "DSP fault $df_name skips alsactl store"
done

# switch on #2 fail: re-mutes + verifies, skips store, SAFE=0, rc=1.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_SW_CSET_ON_FAIL="Right Speaker Switch" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "switch on #2 fail rc"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "switch on #2 fail SAFE=0"
assert_not_contains "store" "$ALSACTL_LOG" "switch on #2 fail skips alsactl store"
assert_contains "confirmed back off" "$WARN_LOG" "switch on #2 fail confirms back off"
sw_on2_line="$(grep -n -F -- 'cset name=Right Speaker Switch on' "$MIXER_ORDER_LOG" | head -n 1 | cut -d: -f1)"
sw_remute_line="$(awk -v start="${sw_on2_line:-0}" 'NR > start && index($0, "cset name=Right Speaker Switch off") { print NR; exit }' "$MIXER_ORDER_LOG")"
if [ -n "$sw_on2_line" ] && [ -n "$sw_remute_line" ] && [ "$sw_remute_line" -gt "$sw_on2_line" ]; then
    ok
else
    fail "switch on #2 fail must attempt Right Speaker Switch on before re-mute off (got $sw_on2_line vs $sw_remute_line)"
fi

CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 AMIXER_SW_CSET_ON_FAIL="Right Speaker Switch" \
    AMIXER_SW_STUCK_ON_AFTER_ON_FAIL="Left Speaker Switch" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "switch on #2 fail + re-mute unverified rc"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "switch on #2 fail + re-mute unverified SAFE=0"
assert_contains "could NOT verify all 4 Speaker/Boost switches are back off" "$WARN_LOG" "switch on #2 fail unverified message"

# alsactl store fail -> SAFE=0, rc=1.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 ALSACTL_STORE_FAIL_CARD="SSM4567" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "alsactl store fail rc"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "alsactl store fail SAFE=0"
assert_contains "store SSM4567" "$ALSACTL_LOG" "alsactl store fail attempted card-scoped store"
assert_contains "Failed to store ALSA state for SSM4567" "$WARN_LOG" "alsactl store fail warns explicitly"

# ssm_init_failed=1 -> skips Master/DSP/enable/store, attempts defensive mute (confirmed vs unverified).
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 FIX_MIXERS_INIT_FAILED=1 run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "ssm_init_failed=1 rc"
assert_eq "0" "$FIX_MIXERS_SSM_SAFE" "ssm_init_failed=1 SAFE=0"
assert_not_contains "Master Playback Volume" "$AMIXER_LOG" "ssm_init_failed=1 skips Master cset"
assert_not_contains "DSP Volume" "$AMIXER_LOG" "ssm_init_failed=1 skips DSP"
assert_not_contains "Switch on" "$AMIXER_LOG" "ssm_init_failed=1 skips switch on"
assert_not_contains "store" "$ALSACTL_LOG" "ssm_init_failed=1 skips store"
assert_contains "all 4 Speaker/Boost switches confirmed off" "$WARN_LOG" "ssm_init_failed=1 confirms switches off"

CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 FIX_MIXERS_INIT_FAILED=1 \
    AMIXER_SW_CGET_FAIL="Right Amplifier Boost Switch" run_fix_mixers_case
assert_eq "1" "$FIX_MIXERS_RC" "ssm_init_failed=1 unverified mute rc"
assert_contains "could NOT verify all 4 Speaker/Boost switches are off" "$WARN_LOG" "ssm_init_failed=1 unverified mute warning"

# 14d) Step 3/4/5 real install_audio flow tests.
run_step345_case() {
    # $1=label $2=restart_rc (caller sets env)
    local label="$1" r_rc="$2"
    rm -rf "$AMIXER_SW_STATE_DIR"
    mkdir -p "$AMIXER_SW_STATE_DIR"
    : > "$AMIXER_LOG"
    : > "$ALSACTL_LOG"
    : > "$MIXER_ORDER_LOG"
    : > "$INFO_LOG"
    : > "$WARN_LOG"
    rm -f "$SANDBOX/restart-called" "$SANDBOX/pin-called" "$SANDBOX/post-restart-marker"
    STEP_OUT="$SANDBOX/step345.out"
    STEP_RC=0
    set +e
    (
        log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
        log_success() { printf '%s\n' "$*"; }
        check_dmi_board() { :; }
        syscheck_require_mutation_allowed() { :; }
        check_avs_modules_local() { :; }
        check_avs_firmware_local() { :; }
        snapshot_asound_state() { return 0; }
        capture_wpctl_configured() {
            if [ -e "$SANDBOX/pin-called" ]; then
                printf 'configured\nalsa_output.platform-avs_ssm4567.0.auto.HiFi__Speaker__sink\n'
            else
                printf 'unset\n\n'
            fi
        }
        snapshot_wpctl_default() { return 0; }
        fix_ucm_fallbacks() { return 0; }
        fix_ucm_pcm_index() { return 0; }
        fix_ucm_ssm4567_bootsequence() { return 0; }
        deploy_wireplumber() { return 0; }
        restart_pw_for_user() {
            : > "$SANDBOX/restart-called"
            if [ "${WRITE_POST_RESTART_MARKER:-0}" = "1" ]; then
                : > "$SANDBOX/post-restart-marker"
            fi
            return "$r_rc"
        }
        wpctl_as_real_user() {
            if [ "${2:-}" = "status" ] && [ "${3:-}" = "-n" ]; then
                printf 'Audio\n ├─ Sinks:\n │  *   45. alsa_output.platform-avs_ssm4567.0.auto.HiFi__Speaker__sink [vol: 0.50]\n'
                return 0
            fi
            if [ "${2:-}" = "set-default" ]; then
                : > "$SANDBOX/pin-called"
                return 0
            fi
            return 1
        }
        wpctl_set_default_for_user() {
            : > "$SANDBOX/pin-called"
            return 0
        }
        get_real_user() { id -un; }
        get_real_user_uid() { id -u; }
        DRY_RUN=0 install_audio
    ) > "$STEP_OUT" 2>&1
    STEP_RC=$?
    set -e
}

# Unrelated avs_probe_mb card untouched by card-scoped alsactl init.
cards_with_probe="$SANDBOX/cards-with-probe"
cat > "$cards_with_probe" << 'CARDS_EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
 1 [PROBE          ]: avs_probe_mb - AVS Probe
                      AVS Probe
CARDS_EOF
CROS_ASOUND_CARDS_FILE="$cards_with_probe" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 run_step345_case "probe untouched" 0
assert_eq "0" "$STEP_RC" "step345 probe untouched rc"
assert_contains "init SSM4567" "$ALSACTL_LOG" "step345 inits SSM4567 card-scoped"
assert_not_contains "PROBE" "$ALSACTL_LOG" "step345 does not touch avs_probe_mb"
assert_not_contains "avs_probe_mb" "$ALSACTL_LOG" "step345 does not touch avs_probe_mb driver"
assert_contains "AVS audio configuration complete!" "$STEP_OUT" "step345 ok prints banner"
assert_contains "speaker-test -D plughw:SSM4567,0" "$INFO_LOG" "step345 ok prints plughw:SSM4567,0"

# Legacy avsssm4567 end-to-end install_audio: safe 191 vs unsafe 255.
CROS_ASOUND_CARDS_FILE="$CARDS_LEGACY" AMIXER_CARD_ID="avsssm4567" APLAY_SSM_ID="avsssm4567" \
    AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 \
    run_step345_case "legacy install 191" 0
assert_eq "0" "$STEP_RC" "legacy install 191 rc"
assert_contains "init avsssm4567" "$ALSACTL_LOG" "legacy install 191 inits avsssm4567"
assert_contains "store avsssm4567" "$ALSACTL_LOG" "legacy install 191 stores avsssm4567"
assert_contains "speaker-test -D plughw:avsssm4567,0" "$INFO_LOG" "legacy install prints plughw:avsssm4567,0"
assert_contains "AVS audio configuration complete!" "$STEP_OUT" "legacy install 191 prints banner"

CROS_ASOUND_CARDS_FILE="$CARDS_LEGACY" AMIXER_CARD_ID="avsssm4567" APLAY_SSM_ID="avsssm4567" \
    AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=255 AMIXER_MASTER_RIGHT_VALUE=191 \
    run_step345_case "legacy install 255" 0
assert_eq "1" "$STEP_RC" "legacy install 255 rc"
assert_not_contains "store" "$ALSACTL_LOG" "legacy install 255 skips store"
if [ ! -e "$SANDBOX/restart-called" ]; then ok; else fail "legacy install 255 must skip restart"; fi
if [ ! -e "$SANDBOX/pin-called" ]; then ok; else fail "legacy install 255 must skip pin"; fi
assert_not_contains "speaker-test" "$INFO_LOG" "legacy install 255 withholds speaker-test"
assert_not_contains "AVS audio configuration complete!" "$STEP_OUT" "legacy install 255 no banner"

# alsactl init SSM4567 fail -> no DSP/enable/store, no restart, no pin, step 5 still reads live Master.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 ALSACTL_INIT_FAIL_CARD="SSM4567" \
    AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_step345_case "init fail" 0
assert_eq "1" "$STEP_RC" "step345 init fail rc"
assert_not_contains "DSP Volume" "$AMIXER_LOG" "step345 init fail skips DSP"
assert_not_contains "Switch on" "$AMIXER_LOG" "step345 init fail skips switch on"
assert_not_contains "store" "$ALSACTL_LOG" "step345 init fail skips store"
if [ ! -e "$SANDBOX/restart-called" ]; then ok; else fail "step345 init fail must skip restart"; fi
if [ ! -e "$SANDBOX/pin-called" ]; then ok; else fail "step345 init fail must skip pin"; fi
assert_contains "verified Left=191, Right=191 <= 191" "$WARN_LOG" "step345 init fail still runs step 5 live readback"
assert_not_contains "speaker-test" "$INFO_LOG" "step345 init fail withholds speaker-test"
assert_not_contains "AVS audio configuration complete!" "$STEP_OUT" "step345 init fail no banner"

# fix_mixers fail -> no store, no restart, no pin, no speaker-test, no banner.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=255 \
    AMIXER_MASTER_RIGHT_VALUE=191 run_step345_case "fix_mixers fail" 0
assert_eq "1" "$STEP_RC" "step345 fix_mixers fail rc"
assert_not_contains "store" "$ALSACTL_LOG" "step345 fix_mixers fail skips store"
if [ ! -e "$SANDBOX/restart-called" ]; then ok; else fail "step345 fix_mixers fail must skip restart"; fi
if [ ! -e "$SANDBOX/pin-called" ]; then ok; else fail "step345 fix_mixers fail must skip pin"; fi
assert_not_contains "speaker-test" "$INFO_LOG" "step345 fix_mixers fail withholds speaker-test"
assert_not_contains "AVS audio configuration complete!" "$STEP_OUT" "step345 fix_mixers fail no banner"

# restart_rc=1 -> partial=1, no pin, step 5 still runs live readback.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 run_step345_case "restart_rc=1" 1
assert_eq "1" "$STEP_RC" "step345 restart_rc=1 rc"
if [ -e "$SANDBOX/restart-called" ]; then ok; else fail "step345 restart_rc=1 attempted restart"; fi
if [ ! -e "$SANDBOX/pin-called" ]; then ok; else fail "step345 restart_rc=1 must skip pin"; fi
assert_contains "verified Left=191, Right=191 <= 191" "$WARN_LOG" "step345 restart_rc=1 still runs step 5 live readback"
assert_not_contains "speaker-test" "$INFO_LOG" "step345 restart_rc=1 withholds speaker-test"
assert_not_contains "AVS audio configuration complete!" "$STEP_OUT" "step345 restart_rc=1 no banner"

# Post-restart Master jump to 255 -> no pin, partial=1, rc=1, no banner.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 \
    AMIXER_MASTER_RIGHT_VALUE=191 WRITE_POST_RESTART_MARKER=1 \
    AMIXER_POST_RESTART_MARKER="$SANDBOX/post-restart-marker" AMIXER_POST_RESTART_LEFT=255 \
    run_step345_case "post-restart jump 255" 0
assert_eq "1" "$STEP_RC" "step345 post-restart jump 255 rc"
if [ ! -e "$SANDBOX/pin-called" ]; then ok; else fail "step345 post-restart jump 255 must refuse pin"; fi
assert_contains "exceeds 191 (Left=255, Right=191)" "$WARN_LOG" "step345 post-restart jump 255 reports live 255 in step 5"
assert_not_contains "AVS audio configuration complete!" "$STEP_OUT" "step345 post-restart jump 255 no banner"

# ssm_aplay_found=0 omits speculative plughw:<card>,0.
CROS_ASOUND_CARDS_FILE="$CARDS_SSM" APLAY_NO_SSM=1 AMIXER_CARD_PRESENT=1 \
    AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_step345_case "aplay missing ssm" 0
assert_eq "0" "$STEP_RC" "step345 aplay missing ssm rc"
assert_not_contains "plughw:SSM4567,0" "$INFO_LOG" "step345 aplay missing ssm omits speculative plughw"
assert_contains "No matching 'aplay -l' playback device found" "$INFO_LOG" "step345 aplay missing ssm logs guidance"

# 14e) Dot P3 + R3-03: rec_pkg=v1 -> cur_pkg=v2 shipped checks, cur_pkg_rc=1 vs 2,
#      expected_fp TOCTOU guards, and DRY_RUN=1 skipping fingerprint.
make_dpkg_stub
write_dpkg_md5() {
    # $1=file $2=md5hex (optional; default actual md5)
    local f="$1" hex="${2:-}" rp="" rel=""
    rm -rf "$CROS_DPKG_INFO_DIR"
    mkdir -p "$CROS_DPKG_INFO_DIR"
    rp="$(readlink -f "$f")"
    rel="${rp#/}"
    [ -n "$hex" ] || hex="$(md5sum "$f" | awk '{print $1}')"
    printf '%s  %s\n' "$hex" "$rel" > "$CROS_DPKG_INFO_DIR/alsa-ucm-conf.md5sums"
}

# rec_pkg=v1 -> cur_pkg=v2: ship_rc=1 (mismatch / kept-old 191) keeps B1 + v1 + warns NOT to run --uninstall directly.
reset_boot_sandbox
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
b1_r3="$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)"
write_dpkg_md5 "$UCM_DST/$BOOT_REL" "00000000000000000000000000000000"
: > "$WARN_LOG"
PATH="$PKG_PATH" DPKG_VER="2.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "1" "$(boot_backup_count)" "r3 v1->v2 ship_rc=1 keeps backup count 1"
assert_eq "$b1_r3" "$(manifest_recorded_backup "$UCM_DST/$BOOT_REL" require-original)" "r3 v1->v2 ship_rc=1 keeps B1"
assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "r3 v1->v2 ship_rc=1 keeps v1"
assert_contains "does NOT match shipped content" "$WARN_LOG" "r3 v1->v2 ship_rc=1 warns mismatch"
assert_contains "do NOT run --uninstall directly" "$WARN_LOG" "r3 v1->v2 ship_rc=1 warns against direct uninstall"

# rec_pkg=v1 -> cur_pkg=v2: ship_rc=2 (missing .md5sums) keeps B1 + v1 + warns NOT to run --uninstall directly.
rm -f "$CROS_DPKG_INFO_DIR/alsa-ucm-conf.md5sums"
: > "$WARN_LOG"
PATH="$PKG_PATH" DPKG_VER="2.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
assert_eq "1" "$(boot_backup_count)" "r3 v1->v2 ship_rc=2 keeps backup count 1"
assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "r3 v1->v2 ship_rc=2 keeps v1"
assert_contains "indeterminate" "$WARN_LOG" "r3 v1->v2 ship_rc=2 warns indeterminate"
assert_contains "do NOT run --uninstall directly" "$WARN_LOG" "r3 v1->v2 ship_rc=2 warns against direct uninstall"

# pre-provenance (rec_pkg="") with cur_pkg_rc=1 (unowned) vs rc=2 (indeterminate): distinct warnings, keeps B1 + empty pkg_id.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
for pp_case in "unowned:No package currently owns tracked" "dberr:Cannot verify current package ownership for tracked"; do
    pp_mode="${pp_case%%:*}"
    pp_msg="${pp_case#*:}"
    : > "$WARN_LOG"
    PATH="$PKG_PATH" DPKG_MODE="$pp_mode" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    assert_contains "$pp_msg" "$WARN_LOG" "r3 pre-provenance $pp_mode distinct warning"
    assert_contains "do NOT run --uninstall directly" "$WARN_LOG" "r3 pre-provenance $pp_mode uninstall guidance"
    if [ "$pp_mode" = "dberr" ]; then
        assert_contains "rc=2)" "$WARN_LOG" "r3 pre-provenance dberr logs rc=2)"
    fi
    assert_eq "1" "$(boot_backup_count)" "r3 pre-provenance $pp_mode keeps backup count 1"
    assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "r3 pre-provenance $pp_mode keeps pkg_id empty"
done

# expected_fp TOCTOU guard: (a) refresh_baseline (rec_pkg=v1 -> cur_pkg=v2, ship_rc=0) fails closed when file changes.
reset_boot_sandbox
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
toctou_r3_out="$SANDBOX/r3-refresh-expected-fp.out"
: > "$WARN_LOG"
if (
    ssm4567_bootsequence_pkg_id() {
        printf 'dpkg:alsa-ucm-conf=2.0\n'
        return 0
    }
    ssm4567_bootsequence_pkg_matches_shipped() {
        printf '# concurrent-edit\n' >> "$UCM_DST/$BOOT_REL"
        return 0
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$toctou_r3_out" 2>&1; then
    fail "r3 expected_fp TOCTOU in refresh_baseline must fail closed"
else
    ok
fi
assert_contains "changed between package-content verification and backup baseline refresh" "$WARN_LOG" "r3 refresh_baseline expected_fp TOCTOU message"
assert_eq "1" "$(boot_backup_count)" "r3 refresh_baseline expected_fp TOCTOU keeps backup count 1"
assert_eq "dpkg:alsa-ucm-conf=1.0" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "r3 refresh_baseline expected_fp TOCTOU keeps v1"

# expected_fp TOCTOU guard: (b) pre-provenance ship_rc=1 stamp_fp fails closed when file changes.
reset_boot_sandbox
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
stamp_toctou_out="$SANDBOX/r3-stamp-fp.out"
: > "$WARN_LOG"
if (
    ssm4567_bootsequence_pkg_id() {
        printf 'rpm:alsa-ucm-conf=1.0\n'
        return 0
    }
    ssm4567_bootsequence_pkg_matches_shipped() {
        printf '# concurrent-stamp-edit\n' >> "$UCM_DST/$BOOT_REL"
        return 1
    }
    DRY_RUN=0 fix_ucm_ssm4567_bootsequence
) > "$stamp_toctou_out" 2>&1; then
    fail "r3 stamp_fp TOCTOU on pre-provenance ship_rc=1 must fail closed"
else
    ok
fi
assert_contains "changed between package-content verification and provenance stamp" "$WARN_LOG" "r3 stamp_fp TOCTOU message"
assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "r3 stamp_fp TOCTOU leaves record pre-provenance"

# refresh_baseline (cmp_rc=1) distinct warnings for cur_pkg_rc=1 vs cur_pkg_rc=2.
for rb_case in "unowned:No package currently owns" "dberr:Cannot verify package ownership for"; do
    rb_mode="${rb_case%%:*}"
    rb_msg="${rb_case#*:}"
    reset_boot_sandbox
    DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    printf '# distinct-191-refresh\n' >> "$UCM_DST/$BOOT_REL"
    : > "$WARN_LOG"
    PATH="$PKG_PATH" DPKG_MODE="$rb_mode" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
    assert_contains "$rb_msg" "$WARN_LOG" "r3 refresh_baseline cmp_rc=1 $rb_mode distinct warning"
    if [ "$rb_mode" = "dberr" ]; then
        assert_contains "rc=2)" "$WARN_LOG" "r3 refresh_baseline cmp_rc=1 dberr logs rc=2)"
    fi
    assert_eq "2" "$(boot_backup_count)" "r3 refresh_baseline cmp_rc=1 $rb_mode refreshed backup"
    assert_eq "" "$(ssm4567_bootsequence_manifest_get_pkg_id "$UCM_DST/$BOOT_REL")" "r3 refresh_baseline cmp_rc=1 $rb_mode left pre-provenance"
done

# DRY_RUN=1 does not call ssm4567_bootsequence_fingerprint (both rec_pkg v1->v2 and pre-provenance).
make_dpkg_stub
reset_boot_sandbox
PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
write_dpkg_md5 "$UCM_DST/$BOOT_REL"
: > "$DRYRUN_LOG"
: > "$WARN_LOG"
if (
    ssm4567_bootsequence_fingerprint() {
        echo "BUG: fingerprint called during DRY_RUN=1" >&2
        return 99
    }
    PATH="$PKG_PATH" DPKG_VER="2.0" DRY_RUN=1 fix_ucm_ssm4567_bootsequence
) > "$SANDBOX/r3-dry-fp-v2.out" 2>&1; then
    ok
else
    fail "DRY_RUN=1 v1->v2 must not call ssm4567_bootsequence_fingerprint"
fi
assert_not_contains "BUG: fingerprint called" "$SANDBOX/r3-dry-fp-v2.out" "DRY_RUN=1 v1->v2 skipped fingerprint"
assert_contains "Would refresh backup baseline" "$DRYRUN_LOG" "DRY_RUN=1 v1->v2 entered refresh branch"

reset_boot_sandbox
rm -rf "$CROS_DPKG_INFO_DIR"
mkdir -p "$CROS_DPKG_INFO_DIR"
DRY_RUN=0 assert_success fix_ucm_ssm4567_bootsequence
: > "$DRYRUN_LOG"
: > "$WARN_LOG"
if (
    ssm4567_bootsequence_fingerprint() {
        echo "BUG: fingerprint called during DRY_RUN=1" >&2
        return 99
    }
    PATH="$PKG_PATH" DPKG_VER="1.0" DRY_RUN=1 fix_ucm_ssm4567_bootsequence
) > "$SANDBOX/r3-dry-fp-pp.out" 2>&1; then
    ok
else
    fail "DRY_RUN=1 pre-provenance must not call ssm4567_bootsequence_fingerprint"
fi
assert_not_contains "BUG: fingerprint called" "$SANDBOX/r3-dry-fp-pp.out" "DRY_RUN=1 pre-provenance skipped fingerprint"
assert_contains "leaving record pre-provenance" "$WARN_LOG" "DRY_RUN=1 pre-provenance entered shipped-check branch"

echo ""
echo "audio UCM PCM index tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
