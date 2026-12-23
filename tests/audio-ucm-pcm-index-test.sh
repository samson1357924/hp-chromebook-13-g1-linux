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
export HOME="$SANDBOX/home"
export LOG_FILE="$SANDBOX/test.log"
export MV_LOG="$SANDBOX/mv.log"
export SUDO_ORDER_LOG="$SANDBOX/order.log"
REAL_MV="$(command -v mv)"
export REAL_MV
mkdir -p "$SANDBOX/bin" "$SANDBOX/backups" "$SANDBOX/manifest" "$SANDBOX/run" "$SANDBOX/home"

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
exit 0
EOF
cat > "$SANDBOX/bin/aplay" << 'EOF'
#!/bin/sh
[ "${1:-}" = "-l" ] && printf 'card 0: SSM4567 [AVS I2S SSM4567]\n'
exit 0
EOF
cat > "$SANDBOX/bin/arecord" << 'EOF'
#!/bin/sh
[ "${1:-}" = "-l" ] && printf 'card 0: DMIC [AVS DMIC]\n'
exit 0
EOF
cat > "$SANDBOX/bin/amixer" << 'EOF'
#!/bin/sh
# Realistic 4-line ALSA amixer stub for the SSM4567 live-value helper (#90).
# The card is absent (info fails) unless AMIXER_CARD_PRESENT=1, so unrelated
# sections keep the hermetic no-card behavior. Enforces -cSSM4567 on cget
# and valid -c<card> on info so missing/wrong card flags fail loudly.
printf '%s\n' "$*" >> "${AMIXER_LOG:-/dev/null}"
card_arg="${1:-}"
subcmd="${2:-}"
emit_4line() {
    # $1=numid $2=name $3=header_values $4=max $5=value
    printf "numid=%s,iface=MIXER,name='%s'\n" "$1" "$2"
    printf "  ; type=INTEGER,access=rw---R--,values=%s,min=0,max=%s,step=0\n" "$3" "$4"
    printf "  : values=%s\n" "$5"
    printf "  | dBscale-min=-71.62dB,step=0.375dB,mute=0\n"
}
case "$subcmd" in
    info)
        case "$card_arg" in
            -cSSM4567 | -cNAU8825 | -cDMIC | -cHDMI) ;;
            *)
                printf 'stub amixer: missing or invalid card flag on info: %s\n' "$card_arg" >&2
                exit 1
                ;;
        esac
        if [ "${AMIXER_INFO_FAIL:-}" = "1" ]; then exit 1; fi
        if [ "${AMIXER_CARD_PRESENT:-}" = "1" ] && [ "$card_arg" = "-cSSM4567" ]; then
            printf "Card hw:0 'SSM4567'/'SSM4567'\n"
            exit 0
        fi
        exit 1
        ;;
    scontrols)
        case "$card_arg" in
            -cSSM4567 | -cNAU8825 | -cDMIC | -cHDMI) ;;
            *) exit 1 ;;
        esac
        printf "Simple mixer control 'DSP',0\n"
        exit 0
        ;;
    cget)
        if [ "$#" -ne 3 ]; then
            printf 'stub amixer: expected exactly 3 args on cget, got %s: %s\n' "$#" "$*" >&2
            exit 1
        fi
        if [ "$card_arg" != "-cSSM4567" ]; then
            printf 'stub amixer: expected -cSSM4567 on cget, got: %s\n' "$card_arg" >&2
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
                    emit_4line 12 "Left Master Playback Volume" 1 255 "${AMIXER_MASTER_LEFT_VALUE:-191}"
                fi
                ;;
            "name=Right Master Playback Volume")
                if [ "${AMIXER_RIGHT_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_RIGHT_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_MASTER_RIGHT_RAW+x}" ]; then
                    printf '%s' "$AMIXER_MASTER_RIGHT_RAW"
                else
                    emit_4line 13 "Right Master Playback Volume" 1 255 "${AMIXER_MASTER_RIGHT_VALUE:-191}"
                fi
                ;;
            "name=DSP Volume")
                if [ "${AMIXER_DSP_CGET_FAIL:-}" = "1" ]; then exit 1; fi
                if [ "${AMIXER_DSP_CGET_EMPTY:-}" = "1" ]; then exit 0; fi
                if [ -n "${AMIXER_DSP_RAW+x}" ]; then
                    printf '%s' "$AMIXER_DSP_RAW"
                else
                    emit_4line 1 "DSP Volume" 2 2147483647 "${AMIXER_DSP_VALUE:-1500000000}"
                fi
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

AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=255 run_live_case "live Left 255" 0 "255" Left
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=1910 run_live_case "live Right 1910" 0 "1910" Right
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=0 run_live_case "live Left 0" 0 "0" Left
AMIXER_CARD_PRESENT=1 run_live_case "live invalid side" 3 "" Invalid
AMIXER_CARD_PRESENT=1 AMIXER_INFO_FAIL=1 run_live_case "live card absent" 1 "" Left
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
AMIXER_CARD_PRESENT=1 AMIXER_INFO_FAIL=1 run_mixer_report_case "report card absent" 1 warn "Card SSM4567 not present"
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
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_RIGHT_VALUE=1000000000 run_mixer_report_case "report Right >9 digits" 3 warn "SSM4567 Right Master Playback Volume is 1000000000 (above 191 / 0 dB target)"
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
    # $1=label $2=expect_rc $3=expect_speaker_test(0|1) $4=fix_mixers_rc (env overrides set by caller)
    local label="$1" expect_rc="$2" expect_spk="$3" fm_rc="$4" rc=0
    : > "$INFO_LOG"
    : > "$WARN_LOG"
    set +e
    (
        log_info() { printf '%s\n' "$*" >> "$INFO_LOG"; }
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
        fix_mixers() { return "$fm_rc"; }
        restart_pw_for_user() { return 3; }
        wpctl_as_real_user() { return 1; }
        get_real_user() { id -un; }
        get_real_user_uid() { id -u; }
        DRY_RUN=0 install_audio
    ) > /dev/null 2>&1
    rc=$?
    set -e
    assert_eq "$expect_rc" "$rc" "$label rc"
    if [ "$expect_spk" = "1" ]; then
        assert_contains "speaker-test" "$INFO_LOG" "$label should print speaker-test"
    else
        assert_not_contains "speaker-test" "$INFO_LOG" "$label must withhold speaker-test"
        assert_contains "Playback test recommendation withheld" "$WARN_LOG" "$label should warn why withheld"
    fi
}

AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate ok 191/191" 0 1 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate partial=1" 1 0 1
assert_contains "install is incomplete" "$WARN_LOG" "gate partial=1 should state install is incomplete"
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=255 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left 255" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=255 run_install_gate_case "gate live Right 255" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE=200 run_install_gate_case "gate live Right 200" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=1000000000 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left >9 digits" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_LEFT_CGET_FAIL=1 AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left rc=2" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE="191,255" AMIXER_MASTER_RIGHT_VALUE=191 run_install_gate_case "gate live Left rc=3" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_RIGHT_CGET_FAIL=1 run_install_gate_case "gate live Right rc=2" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_MASTER_LEFT_VALUE=191 AMIXER_MASTER_RIGHT_VALUE="191,255" run_install_gate_case "gate live Right rc=3" 0 0 0
AMIXER_CARD_PRESENT=1 AMIXER_INFO_FAIL=1 run_install_gate_case "gate card absent rc=1" 0 0 0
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

echo ""
echo "audio UCM PCM index tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
