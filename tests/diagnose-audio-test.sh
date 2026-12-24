#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/diagnose-audio-test.sh - Hermetic behavior tests for
# audio/diagnose-audio.sh (sink detection, numbering mode, -o handling,
# SSM4567 BootSequence gain & live mixer checks).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIAG="$REPO_ROOT/audio/diagnose-audio.sh"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/diagnose-audio-test.XXXXXX")"
trap 'chmod -R u+rwx "$SANDBOX" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT

PASS=0
FAIL=0
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}
ok() { PASS=$((PASS + 1)); }
assert_eq_rc() {
    if [ "$1" = "$2" ]; then ok; else fail "$3 (expected rc $1, got $2)"; fi
}
assert_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then ok; else fail "$3 (missing: $1)"; fi
}
assert_not_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then fail "$3 (unexpected: $1)"; else ok; fi
}
assert_exact_line() {
    # $1=exact line $2=haystack $3=message
    if printf '%s\n' "$2" | grep -qxF -- "$1"; then ok; else fail "$3 (missing exact line: $1)"; fi
}
assert_count() {
    # $1=expected matching lines $2=fixed substring $3=haystack $4=message
    local actual
    actual="$(printf '%s\n' "$3" | grep -cF -- "$2" || true)"
    if [ "$actual" = "$1" ]; then ok; else fail "$4 (expected $1 matching lines for '$2', got $actual)"; fi
}

export SANDBOX
mkdir -p "$SANDBOX/bin" "$SANDBOX/minbin" "$SANDBOX/nopybin" "$SANDBOX/ucm" "$SANDBOX/modprobe"
: > "$SANDBOX/cmdline"
# Deliberately omit host audio/systemd/kernel/privilege tools (amixer, aplay,
# arecord, alsaucm, systemctl, lsmod, dmesg, sudo, wpctl, pw-dump, pw-link)
# from minbin so the minimal-PATH test stays hermetic and exercises missing tools.
for c in cat grep sed ls uname awk touch tr head cut sort readlink python3 dirname basename tail; do
    for base in /usr/bin /bin; do
        if [ -x "$base/$c" ] && [ ! -e "$SANDBOX/minbin/$c" ]; then
            ln -s "$base/$c" "$SANDBOX/minbin/$c"
        fi
    done
done
for req in cat grep sed ls uname awk touch tr head cut sort readlink python3 dirname basename tail; do
    if [ ! -x "$SANDBOX/minbin/$req" ]; then
        echo "FAIL: minbin missing required tool $req" >&2
        exit 1
    fi
done
# Same minimal PATH without python3 to exercise fail-closed parser absence.
for c in cat grep sed ls uname awk touch tr head cut sort readlink dirname basename tail; do
    ln -s "$SANDBOX/minbin/$c" "$SANDBOX/nopybin/$c"
done

cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
while [ $# -gt 0 ]; do
    case "$1" in -n|-E|-H) shift ;; -u) shift 2 ;; --) shift; break ;; *) break ;; esac
done
exec "$@"
EOF
cat > "$SANDBOX/bin/wpctl" << 'EOF'
#!/bin/sh
case "$1" in
    status)
        if [ "${2:-}" = "-n" ]; then cat "${WPCTL_NAMES_FILE:-/dev/null}" 2>/dev/null || true
        else cat "${WPCTL_STATUS_FILE:-/dev/null}" 2>/dev/null || true; fi
        ;;
    get-volume) printf '%s\n' "${WPCTL_VOLUME:-}" ;;
esac
EOF
cat > "$SANDBOX/bin/pw-dump" << 'EOF'
#!/bin/sh
if [ -n "${PWP_DUMP_FILE:-}" ] && [ -f "$PWP_DUMP_FILE" ]; then cat "$PWP_DUMP_FILE"; else exit 1; fi
EOF
cat > "$SANDBOX/bin/pw-link" << 'EOF'
#!/bin/sh
if [ -n "${PW_LINK_FILE:-}" ] && [ -f "$PW_LINK_FILE" ]; then cat "$PW_LINK_FILE"; else exit 1; fi
EOF
cat > "$SANDBOX/bin/aplay" << 'EOF'
#!/bin/sh
[ "${1:-}" = "-l" ] && printf 'card 0: SSM4567 [AVS I2S SSM4567]\n'
EOF
cat > "$SANDBOX/bin/arecord" << 'EOF'
#!/bin/sh
[ "${1:-}" = "-l" ] && printf 'card 0: DMIC [AVS DMIC]\n'
EOF
cat > "$SANDBOX/bin/amixer" << 'EOF'
#!/bin/sh
# Strict realistic 4-line ALSA amixer stub (including metadata header decoy
# '; type=...,values=<count>,...' and ': values=<N>'). Validates -c<card> on
# info/cget and exact argv shape on cget; records LC_ALL for verification.
printf 'LC_ALL=%s %s\n' "${LC_ALL:-}" "$*" >> "${AMIXER_LOG:-/dev/null}"
card_arg="${1:-}"
subcmd="${2:-}"
count_values() {
    case "$1" in
        '') printf '%s\n' 1 ;;
        *) printf '%s\n' "$1" | awk -F',' '{ print NF }' ;;
    esac
}
emit_4line() {
    # $1=numid $2=name $3=max $4=value
    hdr_values="$(count_values "$4")"
    printf "numid=%s,iface=MIXER,name='%s'\n" "$1" "$2"
    printf "  ; type=INTEGER,access=rw---R--,values=%s,min=0,max=%s,step=0\n" "$hdr_values" "$3"
    printf "  : values=%s\n" "$4"
    printf "  | dBscale-min=-71.62dB,step=0.375dB,mute=0\n"
}
case "$subcmd" in
    info)
        if [ "$#" -ne 2 ]; then
            printf 'stub amixer: unexpected argc on info: %s\n' "$*" >&2
            exit 1
        fi
        case "$card_arg" in
            "-c${AMIXER_SSM_CARD:-SSM4567}" | -cSSM4567 | -cNAU8825 | -cDMIC | -cHDMI) ;;
            *)
                printf 'stub amixer: missing or invalid card flag on info: %s\n' "$card_arg" >&2
                exit 1
                ;;
        esac
        if [ "${AMIXER_INFO_FAIL:-}" = "1" ]; then exit 1; fi
        printf "Card hw:0 '%s'/'%s'\n" "${card_arg#-c}" "${card_arg#-c}"
        exit 0
        ;;
    scontrols)
        case "$card_arg" in
            "-c${AMIXER_SSM_CARD:-SSM4567}" | -cSSM4567 | -cNAU8825 | -cDMIC | -cHDMI) ;;
            *) exit 1 ;;
        esac
        printf "Simple mixer control 'DSP',0\n"
        exit 0
        ;;
    contents)
        case "$card_arg" in
            "-c${AMIXER_SSM_CARD:-SSM4567}" | -cSSM4567 | -cNAU8825 | -cDMIC | -cHDMI) ;;
            *) exit 1 ;;
        esac
        emit_4line 1 "DSP Volume" 2147483647 "${AMIXER_DSP_VALUE:-1500000000}"
        exit 0
        ;;
    cget)
        if [ "$#" -ne 3 ]; then
            printf 'stub amixer: expected exactly 3 args on cget, got %s: %s\n' "$#" "$*" >&2
            exit 1
        fi
        if [ "$card_arg" != "-c${AMIXER_SSM_CARD:-SSM4567}" ]; then
            printf 'stub amixer: expected -c%s on cget, got: %s\n' "${AMIXER_SSM_CARD:-SSM4567}" "$card_arg" >&2
            exit 1
        fi
        if [ "${AMIXER_CGET_FAIL:-}" = "1" ]; then exit 1; fi
        if [ "${AMIXER_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
        case "$3" in
            "name=Left Master Playback Volume")
                if [ "${AMIXER_LEFT_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_LEFT_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_MASTER_LEFT_RAW+x}" ]; then
                    printf '%s' "$AMIXER_MASTER_LEFT_RAW"
                else
                    emit_4line 12 "Left Master Playback Volume" 255 "${AMIXER_MASTER_LEFT_VALUE:-191}"
                fi
                ;;
            "name=Right Master Playback Volume")
                if [ "${AMIXER_RIGHT_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_RIGHT_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_MASTER_RIGHT_RAW+x}" ]; then
                    printf '%s' "$AMIXER_MASTER_RIGHT_RAW"
                else
                    emit_4line 13 "Right Master Playback Volume" 255 "${AMIXER_MASTER_RIGHT_VALUE:-191}"
                fi
                ;;
            "name=DSP Volume")
                if [ "${AMIXER_DSP_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_DSP_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_DSP_RAW+x}" ]; then
                    printf '%s' "$AMIXER_DSP_RAW"
                else
                    emit_4line 1 "DSP Volume" 2147483647 "${AMIXER_DSP_VALUE:-1500000000}"
                fi
                ;;
            *)
                printf 'stub amixer: unexpected cget control arg: %s\n' "$3" >&2
                exit 1
                ;;
        esac
        ;;
    *)
        printf 'stub amixer: unexpected subcommand: %s\n' "$*" >&2
        exit 1
        ;;
esac
EOF
cat > "$SANDBOX/bin/alsaucm" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${ALSAUCM_LOG:-/dev/null}"
echo "  Verb.HiFi"
EOF
cat > "$SANDBOX/bin/lsmod" << 'EOF'
#!/bin/sh
echo "snd_soc_avs 12345 0"
echo "i915 12345 0"
EOF
cat > "$SANDBOX/bin/systemctl" << 'EOF'
#!/bin/sh
echo "active active"
EOF
cat > "$SANDBOX/bin/dmesg" << 'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SANDBOX/bin/uname" << 'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_KERNEL:-7.0.0-38-generic}"
EOF
chmod +x "$SANDBOX/bin"/*
export PATH="$SANDBOX/bin:$PATH"

BOOT_DIAG_FILE="$SANDBOX/ucm/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf"

write_boot_diag_fixture() {
    # $1=Left Master value $2=Right Master value — real upstream structure.
    rm -rf "$BOOT_DIAG_FILE"
    mkdir -p "$(dirname "$BOOT_DIAG_FILE")"
    cat > "$BOOT_DIAG_FILE" << EOF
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

reset_diag_sandbox() {
    chmod -R u+rwx "$SANDBOX/ucm" 2> /dev/null || true
    rm -rf "$SANDBOX/ucm" "$SANDBOX/boot-target.conf" "$SANDBOX"/*.out
    rm -f "$SANDBOX"/amixer-* "$SANDBOX"/wp-* "$SANDBOX"/obsolete "$SANDBOX/amixer.log" \
        "$SANDBOX/alsaucm.log" "$SANDBOX/asound-cards"
    rm -rf "$SANDBOX/modprobe"
    mkdir -p "$SANDBOX/modprobe" "$SANDBOX/ucm/Intel/avs/avs_ssm4567" "$SANDBOX/ucm/Intel/avs/avs_dmic"
    : > "$SANDBOX/cmdline"
    : > "$SANDBOX/amixer.log"
    : > "$SANDBOX/alsaucm.log"
    cat > "$SANDBOX/asound-cards" << 'EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
 1 [NAU8825        ]: avs_nau8825 - AVS I2S NAU8825
                      AVS I2S NAU8825
 2 [DMIC           ]: avs_dmic - AVS DMIC
                      AVS DMIC
 3 [HDMI           ]: avs_hdaudio - AVS HDMI
                      AVS HDMI
EOF
    unset CROS_ASOUND_CARDS_FILE CROS_ASOUND_SYSFS_DIR CROS_DPKG_INFO_DIR
    printf 'PlaybackPCM "hw:${CardId},0"\n' > "$SANDBOX/ucm/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
    printf 'CapturePCM "hw:${CardId},0"\n' > "$SANDBOX/ucm/Intel/avs/avs_dmic/DMIC-2ch-HiFi.conf"
    write_boot_diag_fixture 191 191
}

run_diag() {
    local -a env_args=(
        -u CROS_ASOUND_CARDS_FILE
        -u CROS_ASOUND_SYSFS_DIR
        -u CROS_DPKG_INFO_DIR
        -u AMIXER_SSM_CARD
        -u AMIXER_INFO_FAIL
        -u AMIXER_CGET_FAIL
        -u AMIXER_LEFT_CGET_FAIL
        -u AMIXER_RIGHT_CGET_FAIL
        -u AMIXER_DSP_CGET_FAIL
        -u AMIXER_CGET_EMPTY
        -u AMIXER_LEFT_CGET_EMPTY
        -u AMIXER_RIGHT_CGET_EMPTY
        -u AMIXER_DSP_CGET_EMPTY
        -u AMIXER_MASTER_LEFT_VALUE
        -u AMIXER_MASTER_RIGHT_VALUE
        -u AMIXER_DSP_VALUE
        -u AMIXER_MASTER_LEFT_RAW
        -u AMIXER_MASTER_RIGHT_RAW
        -u AMIXER_DSP_RAW
        -u WPCTL_VOLUME
        -u PWP_DUMP_FILE
        -u PW_LINK_FILE
        "CROS_UCM_DIR=$SANDBOX/ucm"
        "CROS_ASOUND_CARDS_FILE=$SANDBOX/asound-cards"
        "CROS_AVS_OBSOLETE_PARAM_FILE=$SANDBOX/obsolete"
        "CROS_AVS_KERNEL_RELEASE=${FAKE_KERNEL:-7.0.0-38-generic}"
        "CROS_AVS_MODPROBE_DIR=$SANDBOX/modprobe"
        "CROS_AVS_CMDLINE_FILE=$SANDBOX/cmdline"
        "WPCTL_STATUS_FILE=$SANDBOX/wp-status"
        "WPCTL_NAMES_FILE=$SANDBOX/wp-names"
        "AMIXER_LOG=$SANDBOX/amixer.log"
        "ALSAUCM_LOG=$SANDBOX/alsaucm.log"
        "FAKE_KERNEL=${FAKE_KERNEL:-7.0.0-38-generic}"
        "PATH=$PATH"
    )
    [ -f "$SANDBOX/amixer-ssm-card" ] && env_args+=("AMIXER_SSM_CARD=$(cat "$SANDBOX/amixer-ssm-card")")
    [ -f "$SANDBOX/wp-volume" ] && env_args+=("WPCTL_VOLUME=$(cat "$SANDBOX/wp-volume")")
    [ -f "$SANDBOX/amixer-dsp" ] && env_args+=("AMIXER_DSP_VALUE=$(cat "$SANDBOX/amixer-dsp")")
    [ -f "$SANDBOX/amixer-dsp-raw" ] && env_args+=("AMIXER_DSP_RAW=$(cat "$SANDBOX/amixer-dsp-raw")")
    [ -f "$SANDBOX/amixer-dsp-cget-fail" ] && env_args+=("AMIXER_DSP_CGET_FAIL=$(cat "$SANDBOX/amixer-dsp-cget-fail")")
    [ -f "$SANDBOX/amixer-dsp-cget-empty" ] && env_args+=("AMIXER_DSP_CGET_EMPTY=$(cat "$SANDBOX/amixer-dsp-cget-empty")")
    [ -f "$SANDBOX/amixer-master-left" ] && env_args+=("AMIXER_MASTER_LEFT_VALUE=$(cat "$SANDBOX/amixer-master-left")")
    [ -f "$SANDBOX/amixer-master-right" ] && env_args+=("AMIXER_MASTER_RIGHT_VALUE=$(cat "$SANDBOX/amixer-master-right")")
    [ -f "$SANDBOX/amixer-master-left-raw" ] && env_args+=("AMIXER_MASTER_LEFT_RAW=$(cat "$SANDBOX/amixer-master-left-raw")")
    [ -f "$SANDBOX/amixer-master-right-raw" ] && env_args+=("AMIXER_MASTER_RIGHT_RAW=$(cat "$SANDBOX/amixer-master-right-raw")")
    [ -f "$SANDBOX/amixer-info-fail" ] && env_args+=("AMIXER_INFO_FAIL=$(cat "$SANDBOX/amixer-info-fail")")
    [ -f "$SANDBOX/amixer-cget-fail" ] && env_args+=("AMIXER_CGET_FAIL=$(cat "$SANDBOX/amixer-cget-fail")")
    [ -f "$SANDBOX/amixer-left-cget-fail" ] && env_args+=("AMIXER_LEFT_CGET_FAIL=$(cat "$SANDBOX/amixer-left-cget-fail")")
    [ -f "$SANDBOX/amixer-right-cget-fail" ] && env_args+=("AMIXER_RIGHT_CGET_FAIL=$(cat "$SANDBOX/amixer-right-cget-fail")")
    [ -f "$SANDBOX/amixer-cget-empty" ] && env_args+=("AMIXER_CGET_EMPTY=$(cat "$SANDBOX/amixer-cget-empty")")
    [ -f "$SANDBOX/amixer-left-cget-empty" ] && env_args+=("AMIXER_LEFT_CGET_EMPTY=$(cat "$SANDBOX/amixer-left-cget-empty")")
    [ -f "$SANDBOX/amixer-right-cget-empty" ] && env_args+=("AMIXER_RIGHT_CGET_EMPTY=$(cat "$SANDBOX/amixer-right-cget-empty")")
    if [ -n "${DIAG_TIMEOUT:-}" ]; then
        timeout "$DIAG_TIMEOUT" env "${env_args[@]}" bash "$DIAG" 2>&1
    else
        env "${env_args[@]}" bash "$DIAG" 2>&1
    fi
}

run_diag_checked() {
    # $1=label — populates global `out` and asserts diagnose exits 0.
    local rc=0
    set +e
    out="$(run_diag)"
    rc=$?
    set -e
    assert_eq_rc 0 "$rc" "$1 should exit 0"
}

assert_boot_diag_malformed() {
    # $1=label $2=expected detail substring
    assert_contains "[WARN] SSM4567 UCM BootSequence Master Playback Volume is malformed" "$out" "$1 should warn as malformed"
    assert_contains "$2" "$out" "$1 should report detail '$2'"
    assert_contains "alsa-ucm-conf" "$out" "$1 should advise reinstalling alsa-ucm-conf"
    assert_not_contains "to patch to 191" "$out" "$1 must not advise --install to patch malformed file"
    assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "$1 must not report OK"
}

# ---------------------------------------------------------------------------
# 1. New numbering: stale PCM index is reported; exact amixer argv + LC_ALL=C
# ---------------------------------------------------------------------------
reset_diag_sandbox
printf 'PlaybackPCM "hw:${CardId},1"\n' > "$SANDBOX/ucm/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
printf 'CapturePCM "hw:${CardId},2"\n' > "$SANDBOX/ucm/Intel/avs/avs_dmic/DMIC-2ch-HiFi.conf"
run_diag_checked "stale PCM new numbering"
assert_contains "contains hw:\${CardId},1" "$out" "stale ,1 should be reported on new numbering"
assert_contains "contains hw:\${CardId},2" "$out" "stale ,2 should be reported on new numbering"
amixer_log_text="$(cat "$SANDBOX/amixer.log")"
assert_exact_line "LC_ALL=C -cSSM4567 info" "$amixer_log_text" "diagnose must pass LC_ALL=C and -cSSM4567 to amixer info"
if printf '%s\n' "$amixer_log_text" | grep -vq '^LC_ALL=C '; then
    fail "every amixer call must receive LC_ALL=C"
else
    ok
fi
assert_exact_line "LC_ALL=C -cSSM4567 cget name=Left Master Playback Volume" "$amixer_log_text" "diagnose must pass LC_ALL=C and -cSSM4567 to Left Master cget"
assert_exact_line "LC_ALL=C -cSSM4567 cget name=Right Master Playback Volume" "$amixer_log_text" "diagnose must pass LC_ALL=C and -cSSM4567 to Right Master cget"
assert_exact_line "LC_ALL=C -cSSM4567 cget name=DSP Volume" "$amixer_log_text" "diagnose must pass LC_ALL=C and -cSSM4567 to DSP Volume cget"

# ---------------------------------------------------------------------------
# 2. Fixed UCM + real sink node: OK, low volume, muted sink, and DSP muted
# ---------------------------------------------------------------------------
reset_diag_sandbox
cat > "$SANDBOX/wp-status" << 'EOF'
Audio
 ├─ Sinks:
 │  *   64. Built-in Speakers (SSM4567) [vol: 0.02]
 │  
 ├─ Sources:
 │  *   61. Internal Mic (DMIC) [vol: 0.55]
EOF
cat > "$SANDBOX/wp-names" << 'EOF'
Audio
 ├─ Sinks:
 │  *   64. alsa_output.platform-avs_ssm4567.7.auto.HiFi__Speaker__sink [vol: 0.02]
 │  
 ├─ Sources:
 │  *   61. alsa_input.platform-avs_dmic.5.auto.HiFi__Mic__source [vol: 0.55]
EOF
printf 'Volume: 0.02 [MUTED]\n' > "$SANDBOX/wp-volume"
printf '0\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "fixed UCM + muted DSP"
assert_contains "PipeWire exposes the AVS speaker sink (SSM4567)" "$out" "real sink node should be reported"
assert_contains "Default sink volume is very low" "$out" "low volume should warn"
assert_contains "Default sink is muted" "$out" "muted sink should warn"
assert_contains "[WARN] SSM4567 DSP Volume is 0 (muted) - run install-audio.sh to unmute" "$out" "DSP Volume 0 should warn"

# ---------------------------------------------------------------------------
# 3. Missing sink (only Dummy Output): WARN, no false OK, no stale DSP mute
# ---------------------------------------------------------------------------
reset_diag_sandbox
cat > "$SANDBOX/wp-status" << 'EOF'
Audio
 ├─ Sinks:
 │  *   42. Dummy Output [vol: 1.00]
 │  
 ├─ Sources:
EOF
cat > "$SANDBOX/wp-names" << 'EOF'
Audio
 ├─ Sinks:
 │  *   42. auto_null [vol: 1.00]
 │  
 ├─ Sources:
EOF
printf 'Volume: 1.00\n' > "$SANDBOX/wp-volume"
run_diag_checked "missing sink"
assert_contains "No SSM4567 speaker sink in PipeWire" "$out" "missing sink should warn"
assert_not_contains "PipeWire exposes the AVS speaker sink (SSM4567)" "$out" "missing sink must not be reported as OK"
assert_not_contains "DSP Volume is 0 (muted)" "$out" "reset_diag_sandbox must clear stale amixer-dsp=0"
assert_contains "[OK] SSM4567 DSP Volume non-zero" "$out" "default DSP Volume should report OK"

# ---------------------------------------------------------------------------
# 4. Description lacks SSM4567 but node name has it: still OK
# ---------------------------------------------------------------------------
reset_diag_sandbox
cat > "$SANDBOX/wp-status" << 'EOF'
Audio
 ├─ Sinks:
 │  *   64. Built-in Speakers [vol: 0.50]
 │  
 ├─ Sources:
EOF
cat > "$SANDBOX/wp-names" << 'EOF'
Audio
 ├─ Sinks:
 │  *   64. alsa_output.platform-avs_ssm4567.7.auto.HiFi__Speaker__sink [vol: 0.50]
 │  
 ├─ Sources:
EOF
printf 'Volume: 0.50\n' > "$SANDBOX/wp-volume"
run_diag_checked "node-name detection"
assert_contains "PipeWire exposes the AVS speaker sink (SSM4567)" "$out" "node-name detection should win over description"

# ---------------------------------------------------------------------------
# 5. Legacy numbering: ,1/,2 accepted
# ---------------------------------------------------------------------------
reset_diag_sandbox
printf 'Y\n' > "$SANDBOX/obsolete"
printf 'PlaybackPCM "hw:${CardId},1"\n' > "$SANDBOX/ucm/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0-HiFi.conf"
printf 'CapturePCM "hw:${CardId},2"\n' > "$SANDBOX/ucm/Intel/avs/avs_dmic/DMIC-2ch-HiFi.conf"
FAKE_KERNEL=6.15.0 run_diag_checked "legacy numbering"
assert_count 2 "legacy hw:\${CardId},1/,2" "$out" "legacy ,1 and ,2 should both be accepted"

# ---------------------------------------------------------------------------
# 6. -o missing argument
# ---------------------------------------------------------------------------
set +e
bash "$DIAG" -o > "$SANDBOX/o-missing.out" 2>&1
rc=$?
set -e
assert_eq_rc 2 "$rc" "-o without an argument should exit 2"

# ---------------------------------------------------------------------------
# 7. -o unwritable path
# ---------------------------------------------------------------------------
set +e
bash "$DIAG" -o /proc/nonexistent/report.txt > "$SANDBOX/o-bad.out" 2>&1
rc=$?
set -e
assert_eq_rc 1 "$rc" "unwritable -o path should exit 1"

# ---------------------------------------------------------------------------
# 8. Minimal PATH (no wpctl/pw/amixer/aplay/arecord/alsaucm/systemctl/lsmod/dmesg)
#    and python3-absent fail-closed smoke test
# ---------------------------------------------------------------------------
reset_diag_sandbox
set +e
PATH="$SANDBOX/minbin" \
    CROS_UCM_DIR="$SANDBOX/ucm" \
    CROS_ASOUND_CARDS_FILE="$SANDBOX/asound-cards" \
    CROS_ASOUND_SYSFS_DIR="" \
    CROS_AVS_OBSOLETE_PARAM_FILE="$SANDBOX/obsolete" \
    CROS_AVS_KERNEL_RELEASE="7.0.0-38-generic" \
    CROS_AVS_MODPROBE_DIR="$SANDBOX/modprobe" \
    CROS_AVS_CMDLINE_FILE="$SANDBOX/cmdline" \
    /bin/bash "$DIAG" > "$SANDBOX/no-tools.out" 2>&1
rc=$?
set -e
assert_eq_rc 0 "$rc" "minimal PATH run should exit 0"
min_out="$(cat "$SANDBOX/no-tools.out")"
assert_contains "Cannot read the PipeWire Sinks section" "$min_out" "missing wpctl/pw tools should be reported as unknown"
assert_contains "[WARN] amixer not available; cannot verify SSM4567 live mixer values" "$min_out" "missing amixer in minimal PATH should warn cleanly"
assert_not_contains "SSM4567 Left Master" "$min_out" "missing amixer must not emit Left Master line"
assert_not_contains "SSM4567 DSP Volume" "$min_out" "missing amixer must not emit DSP Volume line"
assert_not_contains "Card SSM4567 not present" "$min_out" "missing amixer must not emit card-absent line"
assert_contains "[OK] SSM4567 UCM BootSequence Master Playback Volume 191 (0 dB)" "$min_out" "minimal PATH with python3 should still verify BootSequence"

reset_diag_sandbox
set +e
PATH="$SANDBOX/nopybin" \
    CROS_UCM_DIR="$SANDBOX/ucm" \
    CROS_ASOUND_CARDS_FILE="$SANDBOX/asound-cards" \
    CROS_ASOUND_SYSFS_DIR="" \
    CROS_AVS_OBSOLETE_PARAM_FILE="$SANDBOX/obsolete" \
    CROS_AVS_KERNEL_RELEASE="7.0.0-38-generic" \
    CROS_AVS_MODPROBE_DIR="$SANDBOX/modprobe" \
    CROS_AVS_CMDLINE_FILE="$SANDBOX/cmdline" \
    /bin/bash "$DIAG" > "$SANDBOX/no-py.out" 2>&1
rc=$?
set -e
assert_eq_rc 0 "$rc" "python3-absent run should exit 0"
nopy_out="$(cat "$SANDBOX/no-py.out")"
assert_contains "[WARN] SSM4567 UCM BootSequence could not be verified" "$nopy_out" "python3-absent run should warn BootSequence unverifiable"
assert_contains "python3 unavailable" "$nopy_out" "python3-absent run should name python3 unavailable"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$nopy_out" "python3-absent run must not report BootSequence OK"

# ---------------------------------------------------------------------------
# 9. SSM4567 BootSequence gain & live mixer matrix (#90)
# ---------------------------------------------------------------------------

# (1) File BootSequence 255/255 warns Left/Right even when live is 191/191.
reset_diag_sandbox
write_boot_diag_fixture 255 255
run_diag_checked "BootSequence 255/255 file"
assert_contains "[WARN] SSM4567 UCM BootSequence sets Left/Right Master Playback Volume to 255 (+24 dB, near full-scale)" "$out" "file BootSequence 255/255 should warn with Left/Right"
assert_contains "re-run sudo ./audio/install-audio.sh --install to patch to 191" "$out" "stale BootSequence should recommend --install"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "file BootSequence 255/255 must not print OK"
assert_not_contains "SSM4567 Left Master Playback Volume is 255" "$out" "live Left 191 must not warn when only file is stale"
assert_not_contains "SSM4567 Right Master Playback Volume is 255" "$out" "live Right 191 must not warn when only file is stale"
assert_contains "[OK] SSM4567 Left Master Playback Volume is 191 (0 dB)" "$out" "live Left 191 should report OK"
assert_contains "[OK] SSM4567 Right Master Playback Volume is 191 (0 dB)" "$out" "live Right 191 should report OK"

# (1a) Symmetric single-side stale files: 191/255 (Right) and 255/191 (Left).
reset_diag_sandbox
write_boot_diag_fixture 191 255
run_diag_checked "BootSequence 191/255 file"
assert_contains "[WARN] SSM4567 UCM BootSequence sets Right Master Playback Volume to 255 (+24 dB, near full-scale)" "$out" "file BootSequence 191/255 should name Right"
assert_not_contains "sets Left/Right Master" "$out" "file BootSequence 191/255 must not blame Left"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "file BootSequence 191/255 must not print OK"

reset_diag_sandbox
write_boot_diag_fixture 255 191
run_diag_checked "BootSequence 255/191 file"
assert_contains "[WARN] SSM4567 UCM BootSequence sets Left Master Playback Volume to 255 (+24 dB, near full-scale)" "$out" "file BootSequence 255/191 should name Left"
assert_not_contains "sets Left/Right Master" "$out" "file BootSequence 255/191 must not blame Right"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "file BootSequence 255/191 must not print OK"

# (2) File 191/191, live Left=255 / Right=191.
reset_diag_sandbox
printf '255\n' > "$SANDBOX/amixer-master-left"
printf '191\n' > "$SANDBOX/amixer-master-right"
run_diag_checked "live Left 255"
assert_contains "[WARN] SSM4567 Left Master Playback Volume is 255 (+24 dB, near full-scale)" "$out" "live Left 255 should warn"
assert_not_contains "SSM4567 Right Master Playback Volume is 255" "$out" "live Right 191 must not warn"
assert_contains "[OK] SSM4567 Right Master Playback Volume is 191 (0 dB)" "$out" "live Right 191 should report OK"

# (2a) File 191/191, live Left=191 / Right=255.
reset_diag_sandbox
printf '191\n' > "$SANDBOX/amixer-master-left"
printf '255\n' > "$SANDBOX/amixer-master-right"
run_diag_checked "live Right 255"
assert_contains "[WARN] SSM4567 Right Master Playback Volume is 255 (+24 dB, near full-scale)" "$out" "live Right 255 should warn"
assert_not_contains "SSM4567 Left Master Playback Volume is 255" "$out" "live Left 191 must not warn"
assert_contains "[OK] SSM4567 Left Master Playback Volume is 191 (0 dB)" "$out" "live Left 191 should report OK"

# (2b) File 191/191, live Left=255 / Right=255.
reset_diag_sandbox
printf '255\n' > "$SANDBOX/amixer-master-left"
printf '255\n' > "$SANDBOX/amixer-master-right"
run_diag_checked "live both 255"
assert_contains "[WARN] SSM4567 Left Master Playback Volume is 255 (+24 dB, near full-scale)" "$out" "live both 255 should warn Left"
assert_contains "[WARN] SSM4567 Right Master Playback Volume is 255 (+24 dB, near full-scale)" "$out" "live both 255 should warn Right"

# (3) File 191/191 and live 191/191: BootSequence OK, no BootSequence WARN.
reset_diag_sandbox
run_diag_checked "BootSequence 191/191 and live 191/191"
assert_contains "[OK] SSM4567 UCM BootSequence Master Playback Volume 191 (0 dB)" "$out" "file BootSequence 191 should report OK"
assert_not_contains "[WARN] SSM4567 UCM BootSequence" "$out" "file BootSequence 191 must not warn"

# (4) Boundary values: file 2550/2550 is malformed/unexpected; live 2550 and
#     live 254 warn as above 191 (NOT as 255 (+24 dB)).
reset_diag_sandbox
write_boot_diag_fixture 2550 2550
printf '2550\n' > "$SANDBOX/amixer-master-left"
printf '254\n' > "$SANDBOX/amixer-master-right"
run_diag_checked "boundary 2550/254"
assert_boot_diag_malformed "file BootSequence 2550/2550" "unexpected Left value '2550'"
assert_contains "[WARN] SSM4567 Left Master Playback Volume is 2550 (above 191 / 0 dB target)" "$out" "live Left 2550 should warn as above 191"
assert_not_contains "Left Master Playback Volume is 255 (+24 dB" "$out" "live Left 2550 must not warn as 255 (+24 dB)"
assert_contains "[WARN] SSM4567 Right Master Playback Volume is 254 (above 191 / 0 dB target)" "$out" "live Right 254 should warn as above 191"
assert_not_contains "Right Master Playback Volume is 255 (+24 dB" "$out" "live Right 254 must not warn as 255 (+24 dB)"

# (4a) Mixed malformed file values and malformed beats stale (191/200, 200/191, 255/200, 200/255).
for pair in "191:200:Right" "200:191:Left" "255:200:Right" "200:255:Left"; do
    IFS=: read -r lv rv side <<< "$pair"
    reset_diag_sandbox
    write_boot_diag_fixture "$lv" "$rv"
    run_diag_checked "mixed file $lv/$rv"
    assert_boot_diag_malformed "file $lv/$rv" "unexpected $side value '200'"
done

# (4b) Missing sides, malformed beats stale, empty BootSequence, commented-only, EnableSequence-only.
reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
Syntax 6
BootSequence [
    cset "name='Right Master Playback Volume' 191"
]
EOF
run_diag_checked "missing Left"
assert_boot_diag_malformed "missing Left" "missing Left"

reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
Syntax 6
BootSequence [
    cset "name='Right Master Playback Volume' 255"
]
EOF
run_diag_checked "missing Left + Right 255"
assert_boot_diag_malformed "missing Left + Right 255" "missing Left"

reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
Syntax 6
BootSequence [
    cset "name='Left Master Playback Volume' 255"
]
EOF
run_diag_checked "Left 255 + missing Right"
assert_boot_diag_malformed "Left 255 + missing Right" "missing Right"

reset_diag_sandbox
printf 'Syntax 6\nSectionUseCase."HiFi" {\n    File "x"\n}\n' > "$BOOT_DIAG_FILE"
run_diag_checked "neither element"
assert_boot_diag_malformed "neither element" "missing Left and Right"

reset_diag_sandbox
printf 'Syntax 6\nBootSequence [\n]\n' > "$BOOT_DIAG_FILE"
run_diag_checked "empty BootSequence block"
assert_boot_diag_malformed "empty BootSequence block" "missing Left and Right"

reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
Syntax 6
BootSequence [
    # cset "name='Left Master Playback Volume' 191"
    # cset "name='Right Master Playback Volume' 191"
]
EOF
run_diag_checked "commented-only 191/191"
assert_boot_diag_malformed "commented-only 191/191" "missing Left and Right"

reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
Syntax 6
SectionVerb."HiFi" {
    EnableSequence [
        cset "name='Left Master Playback Volume' 191"
        cset "name='Right Master Playback Volume' 191"
    ]
}
EOF
run_diag_checked "EnableSequence-only 191/191"
assert_boot_diag_malformed "EnableSequence-only 191/191" "missing Left and Right"

# (4c) Same-line 200+191 (malformed) and 255+191 (stale).
reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 200" cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
run_diag_checked "same-line 200+191"
assert_boot_diag_malformed "same-line 200+191" "unexpected Left value '200'"

reset_diag_sandbox
cat > "$BOOT_DIAG_FILE" << 'EOF'
BootSequence [
    cset "name='Left Master Playback Volume' 255" cset "name='Left Master Playback Volume' 191"
    cset "name='Right Master Playback Volume' 191"
]
EOF
run_diag_checked "same-line 255+191"
assert_contains "[WARN] SSM4567 UCM BootSequence sets Left Master Playback Volume to 255 (+24 dB, near full-scale)" "$out" "same-line 255+191 should warn as stale Left 255"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "same-line 255+191 must not report OK"

# (4d) Live Master edge cases: 0 (info/muted), 100 (ok below), multi-value,
#      leading zero, suffix, duplicate ': values=', missing ': values=' (rc=3),
#      empty cget, cget failure while info ok.
reset_diag_sandbox
printf '0\n' > "$SANDBOX/amixer-master-left"
printf '100\n' > "$SANDBOX/amixer-master-right"
run_diag_checked "live 0 and 100"
assert_contains "[INFO] SSM4567 Left Master Playback Volume is 0 (muted)" "$out" "live 0 should log INFO muted"
assert_not_contains "[WARN] SSM4567 Left Master Playback Volume" "$out" "live 0 must not warn"
assert_contains "[OK] SSM4567 Right Master Playback Volume is 100 (below 191 / 0 dB target)" "$out" "live 100 should report OK below 191"

reset_diag_sandbox
printf '191,255\n' > "$SANDBOX/amixer-master-left"
printf '0255\n' > "$SANDBOX/amixer-master-right"
run_diag_checked "live 191,255 and 0255"
assert_contains "[WARN] SSM4567 Left Master Playback Volume has an unexpected/unparseable value format" "$out" "live 191,255 should warn as unparseable"
assert_contains "[WARN] SSM4567 Right Master Playback Volume has an unexpected/unparseable value format" "$out" "live 0255 should warn as unparseable"

reset_diag_sandbox
printf '191dB\n' > "$SANDBOX/amixer-master-left"
cat > "$SANDBOX/amixer-master-right-raw" << 'EOF'
numid=13,iface=MIXER,name='Right Master Playback Volume'
  ; type=INTEGER,access=rw---R--,values=1,min=0,max=255,step=0
  : values=191
  : values=255
EOF
run_diag_checked "live 191dB and duplicate values"
assert_contains "[WARN] SSM4567 Left Master Playback Volume has an unexpected/unparseable value format" "$out" "live 191dB should warn as unparseable"
assert_contains "[WARN] SSM4567 Right Master Playback Volume has an unexpected/unparseable value format" "$out" "live duplicate values should warn as unparseable"

reset_diag_sandbox
cat > "$SANDBOX/amixer-master-left-raw" << 'EOF'
numid=12,iface=MIXER,name='Left Master Playback Volume'
  ; type=INTEGER,access=rw---R--,values=1,min=0,max=255,step=0
  | dBscale-min=-71.62dB,step=0.375dB,mute=0
EOF
run_diag_checked "live non-empty output lacking ': values='"
assert_contains "[WARN] SSM4567 Left Master Playback Volume has an unexpected/unparseable value format" "$out" "live missing ': values=' should warn as rc=3"

reset_diag_sandbox
printf '1\n' > "$SANDBOX/amixer-left-cget-fail"
printf '1\n' > "$SANDBOX/amixer-right-cget-empty"
run_diag_checked "live cget fail and empty"
assert_contains "[WARN] Cannot verify SSM4567 Left Master Playback Volume (control missing or read failed)" "$out" "Left cget fail should warn"
assert_contains "[WARN] Cannot verify SSM4567 Right Master Playback Volume (control missing or read failed)" "$out" "Right empty cget should warn"

# (4e) DSP Volume header decoy, multi-channel muted (both orders), trailing comma,
#      leading zero, malformed, duplicate, cget fail, cget empty.
reset_diag_sandbox
printf '1500000000,1500000000\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "DSP multi-channel non-zero"
assert_contains "[OK] SSM4567 DSP Volume non-zero" "$out" "DSP multi-channel non-zero should report OK"

reset_diag_sandbox
printf '0,1500000000\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "DSP multi-channel first muted"
assert_contains "[WARN] SSM4567 DSP Volume is 0 (muted) - run install-audio.sh to unmute" "$out" "DSP with first channel muted should warn"

reset_diag_sandbox
printf '1500000000,0\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "DSP multi-channel second muted"
assert_contains "[WARN] SSM4567 DSP Volume is 0 (muted) - run install-audio.sh to unmute" "$out" "DSP with second channel muted should warn"

reset_diag_sandbox
printf '1500000000,\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "DSP trailing comma"
assert_contains "[WARN] Cannot verify DSP Volume on SSM4567 (unexpected value format)" "$out" "DSP trailing comma should warn"

reset_diag_sandbox
printf '01500000000\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "DSP leading zero"
assert_contains "[WARN] Cannot verify DSP Volume on SSM4567 (unexpected value format)" "$out" "DSP leading zero should warn"

reset_diag_sandbox
cat > "$SANDBOX/amixer-dsp-raw" << 'EOF'
numid=1,iface=MIXER,name='DSP Volume'
  ; type=INTEGER,access=rw---R--,values=0,min=0,max=2147483647,step=0
  : values=1500000000
  | dBscale-min=0dB
EOF
run_diag_checked "DSP header decoy values=0"
assert_contains "[OK] SSM4567 DSP Volume non-zero" "$out" "DSP header decoy values=0 must not trigger mute warning"

reset_diag_sandbox
printf 'bad\n' > "$SANDBOX/amixer-dsp"
run_diag_checked "DSP malformed value"
assert_contains "[WARN] Cannot verify DSP Volume on SSM4567 (unexpected value format)" "$out" "DSP malformed value should warn"

reset_diag_sandbox
cat > "$SANDBOX/amixer-dsp-raw" << 'EOF'
numid=1,iface=MIXER,name='DSP Volume'
  ; type=INTEGER,access=rw---R--,values=2,min=0,max=2147483647,step=0
  : values=1500000000
  : values=1500000000
EOF
run_diag_checked "DSP duplicate values"
assert_contains "[WARN] Cannot verify DSP Volume on SSM4567 (unexpected value format)" "$out" "DSP duplicate values should warn"

reset_diag_sandbox
printf '1\n' > "$SANDBOX/amixer-dsp-cget-fail"
run_diag_checked "DSP cget fail"
assert_contains "[WARN] Cannot verify DSP Volume on SSM4567 (control missing or read failed)" "$out" "DSP cget fail should warn"

reset_diag_sandbox
printf '1\n' > "$SANDBOX/amixer-dsp-cget-empty"
run_diag_checked "DSP cget empty"
assert_contains "[WARN] Cannot verify DSP Volume on SSM4567 (control missing or read failed)" "$out" "DSP cget empty should warn"

# (5) Card present with amixer info fail vs confirmed absent: single warning, no cget calls, rc 0.
reset_diag_sandbox
printf '255\n' > "$SANDBOX/amixer-master-left"
printf '255\n' > "$SANDBOX/amixer-master-right"
printf '1\n' > "$SANDBOX/amixer-info-fail"
run_diag_checked "card present but amixer info fails"
assert_count 1 "Cannot query mixer for SSM4567 ('amixer -cSSM4567 info' failed)" "$out" "info fail with card present should emit one query warning"
assert_not_contains "Card SSM4567 not present" "$out" "info fail with card present must not claim absent"
assert_not_contains "SSM4567 DSP Volume" "$out" "info fail must not emit DSP Volume line"
assert_not_contains "SSM4567 Left Master Playback Volume" "$out" "info fail must not emit Left Master line"
assert_not_contains "SSM4567 Right Master Playback Volume" "$out" "info fail must not emit Right Master line"
assert_not_contains "cget" "$(cat "$SANDBOX/amixer.log")" "info fail must not invoke amixer cget"
assert_contains "[OK] SSM4567 UCM BootSequence Master Playback Volume 191 (0 dB)" "$out" "info fail run should still complete the file BootSequence check"

reset_diag_sandbox
: > "$SANDBOX/asound-cards"
run_diag_checked "card confirmed absent"
assert_count 1 "Card SSM4567 not present; cannot verify DSP Volume or Master Playback Volume" "$out" "card absent should emit exactly one warning"
assert_not_contains "SSM4567 DSP Volume" "$out" "card absent must not emit DSP Volume line"
assert_not_contains "SSM4567 Left Master Playback Volume" "$out" "card absent must not emit Left Master line"
assert_not_contains "SSM4567 Right Master Playback Volume" "$out" "card absent must not emit Right Master line"
assert_not_contains "cget" "$(cat "$SANDBOX/amixer.log")" "card absent must not invoke amixer cget"
assert_contains "[OK] SSM4567 UCM BootSequence Master Playback Volume 191 (0 dB)" "$out" "card absent run should still complete the file BootSequence check"

# (6) File guards: missing, empty, symlink, dir, FIFO (timeout 5), unreadable file/parent, binary NUL.
reset_diag_sandbox
rm -f "$BOOT_DIAG_FILE"
run_diag_checked "missing BootSequence file"
assert_contains "[WARN] SSM4567 top-level UCM conf missing" "$out" "missing BootSequence file should warn"
assert_contains "cannot verify BootSequence gain" "$out" "missing BootSequence warning should say unverifiable"
assert_contains "alsa-ucm-conf" "$out" "missing BootSequence warning should advise reinstalling alsa-ucm-conf"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "missing BootSequence file must not report OK"

reset_diag_sandbox
: > "$BOOT_DIAG_FILE"
run_diag_checked "empty BootSequence file"
assert_contains "[WARN] SSM4567 top-level UCM conf empty" "$out" "empty BootSequence file should warn"
assert_contains "cannot verify BootSequence gain" "$out" "empty BootSequence warning should say unverifiable"
assert_contains "alsa-ucm-conf" "$out" "empty BootSequence warning should advise reinstalling alsa-ucm-conf"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "empty BootSequence file must not report OK"

reset_diag_sandbox
rm -f "$BOOT_DIAG_FILE"
printf 'BootSequence [\n    cset "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$SANDBOX/boot-target.conf"
ln -s "$SANDBOX/boot-target.conf" "$BOOT_DIAG_FILE"
run_diag_checked "symlink BootSequence file"
assert_contains "[WARN] SSM4567 top-level UCM conf is a symlink" "$out" "symlink BootSequence file should warn"
assert_contains "refusing to follow or rewrite" "$out" "symlink BootSequence warning should say refusing to follow or rewrite"
assert_contains "alsa-ucm-conf" "$out" "symlink BootSequence warning should advise reinstalling alsa-ucm-conf"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "symlink BootSequence file must not report OK"

reset_diag_sandbox
rm -f "$BOOT_DIAG_FILE"
mkdir -p "$BOOT_DIAG_FILE"
run_diag_checked "directory BootSequence path"
assert_contains "[WARN] SSM4567 top-level UCM conf is not a regular file" "$out" "directory BootSequence path should warn"
assert_contains "alsa-ucm-conf" "$out" "directory BootSequence warning should advise reinstalling alsa-ucm-conf"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "directory BootSequence path must not report OK"

reset_diag_sandbox
rm -f "$BOOT_DIAG_FILE"
mkfifo "$BOOT_DIAG_FILE"
set +e
out="$(DIAG_TIMEOUT=5 run_diag)"
rc=$?
set -e
assert_eq_rc 0 "$rc" "FIFO BootSequence path should exit 0 promptly without hang"
assert_contains "[WARN] SSM4567 top-level UCM conf is not a regular file" "$out" "FIFO BootSequence path should warn"
assert_contains "alsa-ucm-conf" "$out" "FIFO BootSequence warning should advise reinstalling alsa-ucm-conf"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "FIFO BootSequence path must not report OK"

if [ "$(id -u)" -ne 0 ]; then
    reset_diag_sandbox
    chmod 000 "$BOOT_DIAG_FILE"
    run_diag_checked "unreadable BootSequence file"
    assert_contains "[WARN] SSM4567 top-level UCM conf unreadable" "$out" "unreadable BootSequence file should warn"
    assert_contains "alsa-ucm-conf" "$out" "unreadable BootSequence warning should advise reinstalling alsa-ucm-conf"
    assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "unreadable BootSequence file must not report OK"
    chmod 644 "$BOOT_DIAG_FILE"

    reset_diag_sandbox
    chmod 000 "$(dirname "$BOOT_DIAG_FILE")"
    run_diag_checked "unreadable BootSequence parent dir"
    assert_contains "[WARN] SSM4567 top-level UCM conf unreadable" "$out" "unreadable parent dir should warn"
    assert_contains "alsa-ucm-conf" "$out" "unreadable parent dir warning should advise reinstalling alsa-ucm-conf"
    assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "unreadable parent dir must not report OK"
    chmod 755 "$(dirname "$BOOT_DIAG_FILE")"
fi

reset_diag_sandbox
printf 'BootSequence [\n    # nul\000byte\n    cset "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$BOOT_DIAG_FILE"
run_diag_checked "binary NUL BootSequence file"
assert_contains "[WARN] SSM4567 top-level UCM conf contains NUL/binary bytes" "$out" "binary BootSequence file should warn"
assert_contains "alsa-ucm-conf" "$out" "binary BootSequence warning should advise reinstalling alsa-ucm-conf"
assert_not_contains "[OK] SSM4567 UCM BootSequence" "$out" "binary BootSequence file must not report OK"

# ---------------------------------------------------------------------------
# 10. Round 3: legacy card ID resolution, unreadable/ambiguous card table,
#     and ALSA '<...>' include directive warning
# ---------------------------------------------------------------------------
reset_diag_sandbox
cat > "$SANDBOX/asound-cards" << 'EOF'
 0 [avsssm4567     ]: avs_ssm4567 - avs_ssm4567
                      avs_ssm4567
 1 [NAU8825        ]: avs_nau8825 - AVS I2S NAU8825
                      AVS I2S NAU8825
 2 [DMIC           ]: avs_dmic - AVS DMIC
                      AVS DMIC
EOF
printf 'avsssm4567\n' > "$SANDBOX/amixer-ssm-card"
run_diag_checked "legacy avsssm4567 card ID"
assert_contains "[OK] hw:avsssm4567 Verb.HiFi" "$out" "legacy card ID should pass hw:avsssm4567 to alsaucm"
assert_exact_line "-c hw:avsssm4567 dump text" "$(cat "$SANDBOX/alsaucm.log")" "alsaucm stub must receive -c hw:avsssm4567"
assert_exact_line "LC_ALL=C -cavsssm4567 info" "$(cat "$SANDBOX/amixer.log")" "amixer must receive -cavsssm4567 info"
assert_exact_line "LC_ALL=C -cavsssm4567 cget name=Left Master Playback Volume" "$(cat "$SANDBOX/amixer.log")" "amixer must receive -cavsssm4567 Left cget"
assert_exact_line "LC_ALL=C -cavsssm4567 cget name=Right Master Playback Volume" "$(cat "$SANDBOX/amixer.log")" "amixer must receive -cavsssm4567 Right cget"
assert_exact_line "LC_ALL=C -cavsssm4567 cget name=DSP Volume" "$(cat "$SANDBOX/amixer.log")" "amixer must receive -cavsssm4567 DSP cget"
assert_contains "[OK] SSM4567 (avsssm4567) DSP Volume non-zero" "$out" "legacy card ID should use SSM4567 (avsssm4567) label for DSP"
assert_contains "[OK] SSM4567 (avsssm4567) Left Master Playback Volume is 191 (0 dB)" "$out" "legacy card ID should use SSM4567 (avsssm4567) label for Left Master"

reset_diag_sandbox
rm -f "$SANDBOX/asound-cards"
run_diag_checked "unreadable card table"
assert_contains "Cannot read ALSA card table to identify SSM4567" "$out" "unreadable card table should warn explicitly"
assert_not_contains "Card SSM4567 not present" "$out" "unreadable card table must not claim card absent"
assert_not_contains "SSM4567" "$(cat "$SANDBOX/alsaucm.log")" "unreadable card table must not invoke alsaucm for SSM4567"
assert_not_contains "SSM4567" "$(cat "$SANDBOX/amixer.log")" "unreadable card table must not invoke amixer for SSM4567"

reset_diag_sandbox
cat > "$SANDBOX/asound-cards" << 'EOF'
 0 [SSM4567        ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
 1 [SSM4567_1      ]: avs_ssm4567 - AVS I2S SSM4567
                      AVS I2S SSM4567
EOF
run_diag_checked "ambiguous card table"
assert_contains "Card SSM4567 identity is ambiguous or inconsistent" "$out" "ambiguous card table should warn explicitly"
assert_not_contains "Card SSM4567 not present" "$out" "ambiguous card table must not claim card absent"
assert_not_contains "SSM4567" "$(cat "$SANDBOX/alsaucm.log")" "ambiguous card table must not invoke alsaucm for SSM4567"
assert_not_contains "SSM4567" "$(cat "$SANDBOX/amixer.log")" "ambiguous card table must not invoke amixer for SSM4567"

reset_diag_sandbox
printf '<inc.conf>\nBootSequence [\n    cset "name='\''Left Master Playback Volume'\'' 191"\n    cset "name='\''Right Master Playback Volume'\'' 191"\n]\n' > "$BOOT_DIAG_FILE"
run_diag_checked "R3-01 <inc.conf> include directive"
assert_boot_diag_malformed "R3-01 <inc.conf>" "ALSA '<...>' include directive"

echo ""
echo "diagnose audio tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
