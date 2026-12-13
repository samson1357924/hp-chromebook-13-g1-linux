#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/sysreport.sh - Unified System Diagnostic & Hardware Report Generator for HP Chromebook 13 G1
set -e
# Neutralize ambient failglob/nullglob (startup options can enable them):
# an unmatched glob (e.g. /dev/cros_* on a host without EC devices) would
# then abort the whole run despite the call-site "|| true", and nullglob
# would make that ls list the current directory instead.
shopt -u failglob nullglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"

# Test seams: override input paths / output location without changing the
# normal CLI behaviour (defaults are the live system paths and repo root).
SYSREPORT_DMI_DIR="${SYSREPORT_DMI_DIR:-/sys/class/dmi/id}"
SYSREPORT_PROC_CMDLINE="${SYSREPORT_PROC_CMDLINE:-/proc/cmdline}"
SYSREPORT_OS_RELEASE="${SYSREPORT_OS_RELEASE:-/etc/os-release}"
SYSREPORT_MEM_SLEEP="${SYSREPORT_MEM_SLEEP:-/sys/power/mem_sleep}"
SYSREPORT_ASOUND_CARDS="${SYSREPORT_ASOUND_CARDS:-/proc/asound/cards}"
SYSREPORT_BAT0_DIR="${SYSREPORT_BAT0_DIR:-/sys/class/power_supply/BAT0}"
SYSREPORT_WIREPLUMBER_CONF_DIR="${SYSREPORT_WIREPLUMBER_CONF_DIR:-/etc/wireplumber/wireplumber.conf.d}"
SYSREPORT_PROC_HOSTNAME="${SYSREPORT_PROC_HOSTNAME:-/proc/sys/kernel/hostname}"
SYSREPORT_OUTPUT_DIR="${SYSREPORT_OUTPUT_DIR:-$ROOT_DIR}"

REPORT_DIR="$(mktemp -d -t chell-sysreport-XXXXXX)"
ARCHIVE_TMP=""
LIST_TMP=""

# Fail closed: remove the unredacted staging dir (and any partial archive or
# redaction file list) when the script exits early.
cleanup_report() {
    rm -rf "$REPORT_DIR"
    if [ -n "$ARCHIVE_TMP" ]; then
        rm -f "$ARCHIVE_TMP"
    fi
    if [ -n "$LIST_TMP" ]; then
        rm -f "$LIST_TMP"
    fi
}
trap cleanup_report EXIT

ARCHIVE_NAME="${SYSREPORT_ARCHIVE_NAME:-chell-diagnostic-$(date '+%Y%m%d_%H%M%S').tar.gz}"
case "$ARCHIVE_NAME" in
    "." | ".." | */*)
        log_error "Invalid archive name (must be a plain filename): $ARCHIVE_NAME"
        exit 1
        ;;
esac
ARCHIVE_PATH="$SYSREPORT_OUTPUT_DIR/$ARCHIVE_NAME"

# sed rules applied to every collected text file before bundling. They reduce
# common personal identifiers (MAC/IP/email/hostname/home dirs/serial
# numbers/UUIDs), but that is not a guarantee that no personal information
# ships: review the bundle before sharing it. Retained ALSA node.name values
# may still contain device identifiers beyond the masked usb- segments, and
# wpctl sink/source descriptions are minimized to Audio Sinks/Sources; a
# description matching a canonical Chell/system phrase or a chip token is
# emitted as a canonical label derived from that match, unknown device
# names become <DEVICE>, and free-text personal descriptions do not ship.
REDACT_HOSTNAME="$(hostname 2> /dev/null || true)"
if [ -z "$REDACT_HOSTNAME" ]; then
    REDACT_HOSTNAME="$(uname -n 2> /dev/null || true)"
fi
if [ -z "$REDACT_HOSTNAME" ]; then
    REDACT_HOSTNAME="$(cat "$SYSREPORT_PROC_HOSTNAME" 2> /dev/null || true)"
fi
if [ -z "$REDACT_HOSTNAME" ]; then
    log_error "Cannot determine hostname for redaction; aborting without creating a diagnostic bundle."
    exit 1
fi
if ! REDACT_HOSTNAME="$(printf '%s' "$REDACT_HOSTNAME" | sed 's/[][\.|$(){}?+*^]/\\&/g')"; then
    log_error "Failed to prepare hostname redaction rule; aborting without creating a diagnostic bundle."
    exit 1
fi
# Bare-serial heuristic: a token of at least 3 characters following a
# serial label is masked fail-closed by the generic rule below,
# restoring prior coverage for digit-bearing, hyphenated, uppercase
# and lowercase/mixed alphabetic values. Only the chosen benign
# phrases connection/console/port after a serial label are protected
# (marker-protected below, restored verbatim); any other following
# word (e.g. 'Serial USB device', 'serial portable') is masked.
# Equals-form multiword values stop at a ,/; delimiter or spill to
# the next key=; a value containing '=' is an accepted ambiguity.
# A literal apostrophe inside a single cmdline token (e.g. root=LABEL=O'Brien)
# is not shell quoting; it is masked as an embedded-quote value so the rest of
# the argument (quiet loglevel=4) survives. Genuinely unterminated single
# quotes with internal spaces (e.g. root=LABEL='My Private quiet) are a fail-
# closed weakening: only the leading word is masked and later words survive.
# Colon-form bare ",TOKEN" after a serial value is treated as part of that
# value (delimiter ambiguity); the iSerial to-EOL mask is intentional for the
# lsusb -tv format. Literal ~connection/~console/~port in unrelated text are
# preserved; only the marker-protected serial phrases are restored.
REDACT_ARGS=(
    -E
    -e 's/("hostname=)((\\.|[^"\\])*)(")[^[:space:]]*/\1<HOSTNAME>\4/gI'
    -e 's/('\''hostname=)((\\.|[^'\''\\])*)('\'')[^[:space:]]*/\1<HOSTNAME>\4/gI'
    -e 's/("hostname=)((\\.|[^"\\])*)$/\1<HOSTNAME>/gI'
    -e 's/('\''hostname=)((\\.|[^'\''\\])*)$/\1<HOSTNAME>/gI'
    -e 's/("(root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)((\\.|[^"\\])*)(")[^[:space:]]*/\1<DEVICE>\5/gI'
    -e 's/('\''(root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)((\\.|[^'\''\\])*)('\'')[^[:space:]]*/\1<DEVICE>\5/gI'
    -e 's/("(root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)((\\.|[^"\\])*)$/\1<DEVICE>/gI'
    -e 's/('\''(root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)((\\.|[^'\''\\])*)$/\1<DEVICE>/gI'
    -e 's/\b(hostname=")((\\.|[^"\\])*)(")[^[:space:]]*/\1<HOSTNAME>\4/gI'
    -e 's/\b(hostname='\'')((\\.|[^'\''\\])*)('\'')[^[:space:]]*/\1<HOSTNAME>\4/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=")((\\.|[^"\\])*)(")[^[:space:]]*/\1<DEVICE>\5/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)='\'')((\\.|[^'\''\\])*)('\'')[^[:space:]]*/\1<DEVICE>\5/gI'
    -e 's/\b(hostname=)[^[:space:]\"<][^[:space:]"]*"((\\.|[^"\\])*)"[^[:space:]]*/\1<HOSTNAME>/gI'
    -e 's/\b(hostname=)[^[:space:]'\''<][^[:space:]'\'' ]*'\''((\\.|[^'\''\\])*)'\''[^[:space:]]*/\1<HOSTNAME>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)[^[:space:]\"<][^[:space:]"]*"((\\.|[^"\\])*)"[^[:space:]]*/\1<DEVICE>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)[^[:space:]'\''<][^[:space:]'\'' ]*'\''((\\.|[^'\''\\])*)'\''[^[:space:]]*/\1<DEVICE>/gI'
    -e 's/\b(hostname=")((\\.|[^"\\])*)$/\1<HOSTNAME>/gI'
    -e 's/\b(hostname='\'')((\\.|[^'\''\\])*)$/\1<HOSTNAME>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=")((\\.|[^"\\])*)$/\1<DEVICE>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)='\'')((\\.|[^'\''\\])*)$/\1<DEVICE>/gI'
    -e 's/\b(hostname=)[^[:space:]"<][^[:space:]"]*"((\\.|[^"\\])*)$/\1<HOSTNAME>/gI'
    -e 's/\b(hostname=)([^[:space:]\"'\'']+'\''[^[:space:]\"'\'']+)/\1<HOSTNAME>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)([^[:space:]\"'\'']+'\''[^[:space:]\"'\'']+)/\1<DEVICE>/gI'
    -e 's/\b(hostname=)[^[:space:]'\''<][^[:space:]'\'']*'\''((\\.|[^'\''\\])*)$/\1<HOSTNAME>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)[^[:space:]"<][^[:space:]"]*"((\\.|[^"\\])*)$/\1<DEVICE>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)[^[:space:]'\''<][^[:space:]'\'']*'\''((\\.|[^'\''\\])*)$/\1<DEVICE>/gI'
    -e 's/\b(hostname=)((\\.|[^[:space:]\"'\''])+)/\1<HOSTNAME>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)((\\.|[^[:space:]\"'\''])+)/\1<DEVICE>/gI'
    -e 's#/dev/disk/by-[A-Za-z]+/((\\.|[^[:space:],;])+)#<DEVICE>#g'
    -e 's#/dev/mapper/((\\.|[^[:space:],;"])+)#<DEVICE>#g'
    -e 's#/dev/serial/by-id/((\\.|[^[:space:],;"])+)#<DEVICE>#g'
    -e 's/(alsa[^"]*usb-)[A-Za-z0-9._:-]+/\1<SERIAL>/gI'
    -e 's/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/<UUID>/g'
    -e 's/(UUID=)[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}\b/\1<UUID>/gI'
    -e 's/\b[0-9A-Fa-f]{32}\b/<UUID>/g'
    -e 's/\b((mac|hwaddr|ether|ethernet|wlan|nic)[A-Za-z0-9_-]*[[:space:]_.:=-]*((address)[[:space:]_.:=-]*)?)([0-9A-Fa-f]{12,16})\b/\1<MAC>/gI'
    -e 's/([0-9A-Fa-f]{2}:){7}[0-9A-Fa-f]{2}/<MAC>/g'
    -e 's/([0-9A-Fa-f]{2}-){7}[0-9A-Fa-f]{2}/<MAC>/g'
    -e 's/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/<MAC>/g'
    -e 's/([0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}/<MAC>/g'
    -e 's/([0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4}/<MAC>/g'
    -e 's/::[Ff]{4}:([0-9]{1,3}\.){3}[0-9]{1,3}/<IP6>/g'
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<IP>/g'
    -e 's/[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4})*::[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{1,4})*/<IP6>/g'
    -e 's/::[0-9][0-9A-Fa-f]{0,3}(:[0-9A-Fa-f]{1,4})*/<IP6>/g'
    -e 's/::[Ff]{4}:([0-9]{1,3}\.){3}[0-9]{1,3}/<IP6>/g'
    -e 's/::[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4})+/<IP6>/g'
    -e 's/[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4}){3,}/<IP6>/g'
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<EMAIL>/g'
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9][A-Za-z0-9-]*/<EMAIL>/g'
    -e 's|/home/[A-Za-z0-9._%+-]+|/home/<USER>|g'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)s?([[:space:]_.-]*short)?)?[[:space:]"'\'' ]*[:=][[:space:]]*)\[[^]]*\]/\1[<SERIAL>]/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]"'\'']*[:=][[:space:]]*")((\\.|[^"\\])*)(")/\1<SERIAL>\7/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]\"'\'']*[:=][[:space:]]*'\'')((\\.|[^'\''\\])*)('\'')/\1<SERIAL>\7/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]"'\'' ]*[:=][[:space:]]*)[^[:space:]"]+"((\\.|[^"\\])*)"[^[:space:]]*/\1<SERIAL>/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]\"'\'' ]*[:=][[:space:]]*)[^[:space:]'\'' ]+'\''((\\.|[^'\''\\])*)'\''[^[:space:]]*/\1<SERIAL>/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)s?([[:space:]_.-]*short)?)?[[:space:]"\'\'' ]*[:][[:space:]]*)([^[:space:],;"'\''}'\''][^],;"'\''}'\'']*)(,[^[:space:],;"'\''=][^],;"'\''=]*)*/\1<SERIAL>/I'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)s?([[:space:]_.-]*short)?)?[[:space:]"\'\'' ]*=[[:space:]]*)([^[:space:],;"'\''=][^],;"'\''=]*)$/\1<SERIAL>/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)s?([[:space:]_.-]*short)?)?[[:space:]"\'\'' ]*=[[:space:]]*)([^=]*[^=[:space:]])([[:space:]][A-Za-z0-9_.-]+=)/\1<SERIAL>\6/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)s?([[:space:]_.-]*short)?)?[[:space:]"'\'' ]*=[[:space:]]*)([^[:space:],;"'\''=<][^],;"'\''}]*)([,;]|$)/\1<SERIAL>\6/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]\"'\'']*[:=][[:space:]]*['\''"]?)([^[:space:],;\"'\'']+)/\1<SERIAL>/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*(number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?[[:space:]]+)([A-Za-z0-9][A-Za-z0-9_-]{2,})/\1<SERIAL>/gI'
    -e 's/(iSerial(number)?[[:space:]]+([0-9]+[[:space:]]+)?)[^[:space:]].*$/\1<SERIAL>/I'
    -e 's/\b([A-Za-z]*serial)([[:space:]]+)(connection|console|port)([^A-Za-z0-9_-]|$)/\1\2~\3\4/gI'
    -e 's/\b([A-Za-z]*[Ss][Ee][Rr][Ii][Aa][Ll])([[:space:]]+)([A-Za-z0-9][A-Za-z0-9_-]{2,})/\1\2<SERIAL>/gI'
    -e 's/(\b[A-Za-z]*serial[[:space:]]+)~(connection|console|port)/\1\2/gI'
    -e 's/[Ss]erial[[:space:]]+[Nn]umber[[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][Nn][Uu][Mm][Bb][Ee][Rr][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss]erial[[:space:]]+[Nn][Oo]\.?[[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's|([Ss])/[Nn][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}|<SERIAL>|g'
    -e 's/[Ss][Nn][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][[:space:]]*[:=][[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
)
REDACT_ARGS+=(
    -e "s/(^|[^A-Za-z0-9_])${REDACT_HOSTNAME}([^A-Za-z0-9_]|$)/\1<HOSTNAME>\2/gI"
    -e "s/(^|[^A-Za-z0-9_])${REDACT_HOSTNAME}([^A-Za-z0-9_]|$)/\1<HOSTNAME>\2/gI"
)

redact() {
    sed "${REDACT_ARGS[@]}"
}

log_section "Generating HP Chromebook 13 G1 Linux Diagnostic Bundle"
log_info "Collecting system information into temporary folder: $REPORT_DIR..."

# 1. Hardware & DMI
mkdir -p "$REPORT_DIR/hardware"
cat "$SYSREPORT_DMI_DIR/board_name" > "$REPORT_DIR/hardware/dmi_board" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/product_name" > "$REPORT_DIR/hardware/dmi_product" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/product_family" > "$REPORT_DIR/hardware/dmi_family" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/sys_vendor" > "$REPORT_DIR/hardware/dmi_vendor" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/board_vendor" > "$REPORT_DIR/hardware/dmi_board_vendor" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/bios_version" > "$REPORT_DIR/hardware/bios_version" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/bios_vendor" > "$REPORT_DIR/hardware/bios_vendor" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/bios_date" > "$REPORT_DIR/hardware/bios_date" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/modalias" > "$REPORT_DIR/hardware/dmi_modalias" 2> /dev/null || true
cat "$SYSREPORT_DMI_DIR/uevent" > "$REPORT_DIR/hardware/dmi_uevent" 2> /dev/null || true
lspci -nnk > "$REPORT_DIR/hardware/lspci.txt" 2> /dev/null || true
lsusb -tv > "$REPORT_DIR/hardware/lsusb.txt" 2> /dev/null || true

# 2. Kernel & OS
mkdir -p "$REPORT_DIR/system"
uname -a > "$REPORT_DIR/system/uname.txt" 2> /dev/null || true
cat "$SYSREPORT_PROC_CMDLINE" > "$REPORT_DIR/system/cmdline.txt" 2> /dev/null || true
cat "$SYSREPORT_OS_RELEASE" > "$REPORT_DIR/system/os-release.txt" 2> /dev/null || true
cat "$SYSREPORT_MEM_SLEEP" > "$REPORT_DIR/system/mem_sleep.txt" 2> /dev/null || true

# Minimize `wpctl status` at collection time: only Audio Sinks/Sources
# survive, so free-text stream titles, client names, endpoint names and
# Video device names never enter the bundle (generic redaction cannot
# recognise them). A description matching a canonical Chell/system phrase
# (built-in speakers, internal mic, internal digital mic, dummy
# output/auto_null, or hdmi, plus a word boundary), a parenthesised chip
# token ((ssm4567), (dmic) or (nau8825)) at the end, or an exact bare chip
# token (ssm4567/dmic/nau8825) is emitted as a canonical label derived
# from that match (matched case-insensitively; phrases harvested from
# audio/wireplumber/50-avs-chell.conf, audio/docs/diagnostics.md,
# audio/diagnose-audio.sh and tests/diagnose-audio-test.sh). Free-text
# personal descriptions are never shipped; unknown device names become
# <DEVICE>. Bash builtins only (no awk), so this works under mawk-only CI
# and restricted PATHs. Both plain
# and tree-glyph wpctl layouts are handled by stripping any leading
# non-alphanumeric prefix; only lines
# positively classified as Sinks/Sources headers or parsed sink/source
# entries are emitted, everything else is dropped.
filter_wpctl_status() {
    local line trimmed audio_state section
    local default_marker entry_id rest desc vol lower_desc safe_desc out_line
    audio_state="unknown"
    section=""
    while IFS= read -r line || [ -n "$line" ]; do
        trimmed="$line"
        while [ -n "$trimmed" ]; do
            case "$trimmed" in
                [A-Za-z0-9*]*) break ;;
                *) trimmed="${trimmed:1}" ;;
            esac
        done
        if [[ $trimmed =~ ^(.*[^[:space:]])[[:space:]]*$ ]]; then
            trimmed="${BASH_REMATCH[1]}"
        else
            trimmed=""
        fi
        case "$trimmed" in
            "Audio" | "Audio:")
                audio_state="audio"
                section=""
                continue
                ;;
            "Video" | "Video:")
                audio_state="video"
                section=""
                continue
                ;;
            "Sinks:")
                if [ "$audio_state" = "video" ]; then
                    section="other"
                else
                    section="sinks"
                    printf '%s\n' "Sinks:"
                fi
                continue
                ;;
            "Sources:")
                if [ "$audio_state" = "video" ]; then
                    section="other"
                else
                    section="sources"
                    printf '%s\n' "Sources:"
                fi
                continue
                ;;
            *":")
                # Entry-shaped lines whose description ends in ':' (and
                # carry no [vol:] suffix) are entries, not headers; only
                # non-entry colon lines switch the section off.
                if [[ $trimmed =~ ^(\*)?[[:space:]]*[0-9]+\. ]]; then
                    :
                else
                    section="other"
                    continue
                fi
                ;;
        esac
        if [ -z "$trimmed" ]; then
            continue
        fi
        if [ "$section" != "sinks" ] && [ "$section" != "sources" ]; then
            continue
        fi
        if [[ $trimmed =~ ^(\*)?[[:space:]]*([0-9]+)\.[[:space:]]+(.*)$ ]]; then
            default_marker="${BASH_REMATCH[1]}"
            entry_id="${BASH_REMATCH[2]}"
            rest="${BASH_REMATCH[3]}"
        else
            continue
        fi
        desc="$rest"
        vol=""
        if [[ $rest =~ ^(.*[^[:space:]])[[:space:]]+(\[vol:[[:space:]]*[0-9]+\.?[0-9]*([[:space:]]+MUTED)?\])$ ]]; then
            desc="${BASH_REMATCH[1]}"
            vol="${BASH_REMATCH[2]}"
        elif [[ $rest =~ ^(\[vol:[[:space:]]*[0-9]+\.?[0-9]*([[:space:]]+MUTED)?\])$ ]]; then
            desc=""
            vol="${BASH_REMATCH[1]}"
        fi
        lower_desc="${desc,,}"
        # Emit a canonical label derived from the matched phrase/chip token,
        # never the free-text description (a personal suffix must not ship).
        # Match case-insensitively against lower_desc; emit canonical casing.
        chip=""
        if [[ $lower_desc =~ \((ssm4567|dmic|nau8825)\)[[:space:]]*$ ]]; then
            chip="${BASH_REMATCH[1]^^}"
        fi
        safe_desc=""
        if [[ $lower_desc =~ ^(built-in\ speakers|internal\ digital\ mic|internal\ mic|dummy\ output|auto_null)($|[^a-z0-9_]) ]]; then
            case "${BASH_REMATCH[1]}" in
                built-in\ speakers) safe_desc="Built-in Speakers" ;;
                internal\ digital\ mic) safe_desc="Internal Digital Mic" ;;
                internal\ mic) safe_desc="Internal Mic" ;;
                dummy\ output) safe_desc="Dummy Output" ;;
                auto_null) safe_desc="auto_null" ;;
            esac
            if [ -n "$chip" ]; then
                safe_desc+=" ($chip)"
            fi
        elif [[ $lower_desc =~ ^hdmi($|[^a-z0-9_]) ]]; then
            safe_desc="HDMI Audio Output"
        elif [[ $lower_desc =~ ^(ssm4567|dmic|nau8825)$ ]]; then
            safe_desc="${BASH_REMATCH[1]^^}"
        elif [ -n "$chip" ]; then
            # Paren chip token with no canonical phrase: keep the device noun
            # immediately preceding the token, then the token itself.
            case "$lower_desc" in
                *headphones\ \(*) safe_desc="Headphones" ;;
                *speakers\ \(*) safe_desc="Speakers" ;;
                *mic\ \(*) safe_desc="Mic" ;;
                *) safe_desc="" ;;
            esac
            if [ -n "$safe_desc" ]; then
                safe_desc+=" ($chip)"
            else
                safe_desc="($chip)"
            fi
        else
            safe_desc="<DEVICE>"
        fi
        out_line="  "
        if [ -n "$default_marker" ]; then
            out_line+="* "
        else
            out_line+="  "
        fi
        out_line+="$entry_id. $safe_desc"
        if [ -n "$vol" ]; then
            out_line+=" $vol"
        fi
        printf '%s\n' "$out_line"
    done
    return 0
}

# 3. Audio & PipeWire (AVS)
mkdir -p "$REPORT_DIR/audio"
if command -v aplay > /dev/null 2>&1; then
    LC_ALL=C aplay -l > "$REPORT_DIR/audio/aplay.txt" 2> /dev/null || true
    LC_ALL=C arecord -l > "$REPORT_DIR/audio/arecord.txt" 2> /dev/null || true
fi
for c in 0 2 3 4; do
    amixer -c"$c" contents > "$REPORT_DIR/audio/amixer-c${c}.txt" 2> /dev/null || true
    alsaucm -c "hw:$c" dump text > "$REPORT_DIR/audio/alsaucm-hw${c}.txt" 2> /dev/null || true
done
if command -v wpctl > /dev/null 2>&1; then
    LC_ALL=C wpctl status 2> /dev/null | (
        export LC_ALL=C
        filter_wpctl_status
    ) > "$REPORT_DIR/audio/wpctl.txt" || true
fi
if command -v pw-dump > /dev/null 2>&1; then
    # Full pw-dump JSON carries device properties (serials/USB ids); keep
    # only ALSA node.name lines, as audio/diagnose-audio.sh does. The
    # output is line-delimited fragments (one node.name fragment per
    # line), not valid JSON, hence pw-dump.txt. The redaction rules
    # additionally mask usb-… segments inside node names; other embedded
    # device identifiers may remain (see claim above).
    pw-dump 2> /dev/null | grep -oE '"node.name"[[:space:]]*:[[:space:]]*"alsa[^"]*"' | sort -u > "$REPORT_DIR/audio/pw-dump.txt" 2> /dev/null || true
fi
cat "$SYSREPORT_ASOUND_CARDS" > "$REPORT_DIR/audio/cards.txt" 2> /dev/null || true

# 4. ChromeOS EC & Battery (Chell has no fingerprint)
mkdir -p "$REPORT_DIR/ec"
ls -la /dev/cros_* > "$REPORT_DIR/ec/dev_nodes.txt" 2> /dev/null || true
if [ -d "$SYSREPORT_BAT0_DIR" ]; then
    # Allowlist only: uevent also carries serial/manufacturer/model fields.
    grep -E '^POWER_SUPPLY_(NAME|TYPE|STATUS|PRESENT|TECHNOLOGY|HEALTH|CYCLE_COUNT|VOLTAGE_MIN_DESIGN|VOLTAGE_MAX_DESIGN|VOLTAGE_NOW|VOLTAGE_AVG|CURRENT_NOW|CURRENT_AVG|POWER_NOW|CHARGE_TYPE|CHARGE_BEHAVIOUR|CHARGE_FULL_DESIGN|CHARGE_FULL|CHARGE_NOW|ENERGY_FULL_DESIGN|ENERGY_FULL|ENERGY_NOW|CAPACITY|CAPACITY_LEVEL|TEMP|TEMP_MIN|TEMP_MAX|TIME_TO_EMPTY_NOW|TIME_TO_FULL_NOW|TIME_TO_EMPTY_AVG|TIME_TO_FULL_AVG)=' "$SYSREPORT_BAT0_DIR/uevent" > "$REPORT_DIR/ec/battery.txt" 2> /dev/null || true
fi
ls -l "$SYSREPORT_WIREPLUMBER_CONF_DIR/" > "$REPORT_DIR/audio/wireplumber-confs.txt" 2> /dev/null || true

# 5. Dmesg Errors & Warnings
dmesg -T -l err,warn 2> /dev/null > "$REPORT_DIR/system/dmesg_warnings.txt" || true

# 6. Uniform privacy redaction across every collected file. Fail closed: a
# redaction (or rename) failure aborts with no archive, and the EXIT trap
# removes the unredacted staging dir. Every find record is validated (and an
# independent full-tree scan compared as a set) BEFORE anything is mutated,
# so a bad record can never cause an out-of-staging write.
log_info "Redacting personal information (MAC/IP/email/hostname/home/serial/UUID/device)..."
if ! CANON="$(cd -- "$REPORT_DIR" && pwd -P)"; then
    log_error "Failed to resolve the staging dir; aborting without creating a diagnostic bundle."
    exit 1
fi
# Materialize the file list to a checked temp file outside $REPORT_DIR and
# validate it before trusting it: a find failure (even exit 0 with empty,
# partial, or newline-separated output) must abort, not silently skip files
# that then ship unredacted. The EXIT trap also removes $LIST_TMP.
LIST_TMP="$(mktemp -t chell-sysreport-files-XXXXXX)"
if ! find "$CANON" -type f -print0 > "$LIST_TMP"; then
    log_error "Failed to enumerate collected files for redaction; aborting without creating a diagnostic bundle."
    exit 1
fi
if [ ! -s "$LIST_TMP" ]; then
    log_error "Redaction file list is empty; aborting without creating a diagnostic bundle."
    exit 1
fi
LAST_BYTE="$(tail -c 1 "$LIST_TMP" | od -An -tx1 | tr -d '[:space:]')"
if [ "$LAST_BYTE" != "00" ]; then
    log_error "Redaction file list is not NUL-terminated; aborting without creating a diagnostic bundle."
    exit 1
fi

# Validate one staging-relative path without following symlinks: reject
# empty/absolute paths and empty, "." or ".." components, require every
# ancestor to be a real directory and the leaf a real regular file (the
# -L checks run before any stat), and require the canonical parent to be
# exactly the literal parent under the canonical staging root.
validate_record() {
    local canon="$1" rel="$2"
    local cur part parent_abs parent_rel canon_parent _r
    local i last
    local -a parts=()
    [ -n "$rel" ] || return 1
    case "$rel" in
        /*) return 1 ;;
    esac
    # Split on "/" by parameter expansion, not read -ra: read stops at an
    # embedded newline and would hide later components (e.g. a dotfile
    # after a newline-bearing directory name). This preserves newlines in
    # components and yields a trailing empty field for a trailing "/",
    # which the empty-component check below then rejects.
    parts=()
    _r="$rel"
    while [[ $_r == */* ]]; do
        parts+=("${_r%%/*}")
        _r="${_r#*/}"
    done
    parts+=("$_r")
    [ "${#parts[@]}" -gt 0 ] || return 1
    last=$((${#parts[@]} - 1))
    cur="$canon"
    for ((i = 0; i < ${#parts[@]}; i++)); do
        part="${parts[i]}"
        if [ -z "$part" ] || [ "$part" = "." ] || [ "$part" = ".." ]; then
            return 1
        fi
        cur="$cur/$part"
        if [ "$i" -lt "$last" ]; then
            { [ -d "$cur" ] && [ ! -L "$cur" ]; } || return 1
        else
            { [ -f "$cur" ] && [ ! -L "$cur" ]; } || return 1
        fi
    done
    case "$rel" in
        */*) parent_rel="${rel%/*}" ;;
        *) parent_rel="" ;;
    esac
    if [ -n "$parent_rel" ]; then
        parent_abs="$canon/$parent_rel"
    else
        parent_abs="$canon"
    fi
    canon_parent="$(cd -- "$parent_abs" 2> /dev/null && pwd -P)" || return 1
    [ "$canon_parent" = "$parent_abs" ] || return 1
    return 0
}

# Read ALL records first, then validate every one before any mutation.
records=()
while IFS= read -r -d '' rec; do
    records+=("$rec")
done < "$LIST_TMP"
if [ "${#records[@]}" -eq 0 ]; then
    log_error "Redaction file list is empty; aborting without creating a diagnostic bundle."
    exit 1
fi
validated_rels=()
declare -A manifest_set=()
declare -A inode_set=()
for rec in "${records[@]}"; do
    case "$rec" in
        "$CANON"/*)
            rel="${rec#"$CANON"/}"
            ;;
        *)
            log_error "Redaction file list contains a path outside the staging dir: $rec"
            exit 1
            ;;
    esac
    if ! validate_record "$CANON" "$rel"; then
        log_error "Redaction file list contains an invalid path: $rec"
        exit 1
    fi
    f="$CANON/$rel"
    # validate_record already checked the leaf is not a symlink; re-check
    # immediately before the stat calls below.
    if [ -L "$f" ] || [ ! -f "$f" ]; then
        log_error "Redaction file list contains an invalid path: $rec"
        exit 1
    fi
    if [ -n "${manifest_set["$rel"]+x}" ]; then
        log_error "Redaction file list contains a duplicate entry: $rec"
        exit 1
    fi
    if ! stat_info="$(stat -c '%h %d:%i' -- "$f")"; then
        log_error "Redaction file list contains an invalid path: $rec"
        exit 1
    fi
    link_count="${stat_info%% *}"
    inode_key="${stat_info#* }"
    if [ "$link_count" != "1" ]; then
        log_error "Redaction file list entry has hard links: $rec"
        exit 1
    fi
    if [ -n "${inode_set["$inode_key"]+x}" ]; then
        log_error "Redaction file list contains a duplicate entry: $rec"
        exit 1
    fi
    manifest_set["$rel"]=1
    inode_set["$inode_key"]=1
    validated_rels+=("$rel")
done

# Independent full-tree scan with builtins only (ambient shopt state can
# leak in via the environment, so set every relevant flag explicitly).
# "**" (not "**/*") enumerates entries without descending into symlinked
# dirs. The scanned regular-file set must equal the validated manifest
# exactly (as sets), and dot-components are rejected outright: no
# collector creates dotfiles, so a hidden file must never ship.
shopt -s globstar dotglob nullglob
shopt -u failglob nocaseglob
staging_entries=("$CANON"/**)
shopt -u globstar dotglob nullglob
declare -A scanned_set=()
for entry in "${staging_entries[@]}"; do
    if [ "$entry" = "$CANON" ] || [ "$entry" = "$CANON/" ]; then
        continue
    fi
    case "$entry" in
        "$CANON"/*)
            rel="${entry#"$CANON"/}"
            ;;
        *)
            log_error "Staging contents do not match the validated file list: $entry"
            exit 1
            ;;
    esac
    if [ -z "$rel" ]; then
        continue
    fi
    # Same parameter-expansion split as validate_record (read -ra would
    # truncate at an embedded newline and miss a later dot-component).
    scan_parts=()
    scan_r="$rel"
    while [[ $scan_r == */* ]]; do
        scan_parts+=("${scan_r%%/*}")
        scan_r="${scan_r#*/}"
    done
    scan_parts+=("$scan_r")
    for part in "${scan_parts[@]}"; do
        case "$part" in
            .*)
                log_error "Staging contents do not match the validated file list: $entry"
                exit 1
                ;;
        esac
    done
    if [ -L "$entry" ]; then
        log_error "Staging contents do not match the validated file list: $entry"
        exit 1
    fi
    if [ -f "$entry" ]; then
        if [ -z "${manifest_set["$rel"]+x}" ]; then
            log_error "Staging contents do not match the validated file list: $entry"
            exit 1
        fi
        scanned_set["$rel"]=1
    elif [ -d "$entry" ]; then
        :
    else
        log_error "Staging contents do not match the validated file list: $entry"
        exit 1
    fi
done
for rel in "${validated_rels[@]}"; do
    if [ -z "${scanned_set["$rel"]+x}" ]; then
        log_error "Staging contents do not match the validated file list"
        exit 1
    fi
done

# Redact phase: only now mutate. Each file is redacted into an mktemp file
# in its own directory (mode 0600, tightening the shipped modes) and
# renamed over the original with mv -T so a symlink planted at the
# destination cannot redirect the write.
for rel in "${validated_rels[@]}"; do
    f="$CANON/$rel"
    tmp=""
    if ! tmp="$(mktemp -- "$(dirname -- "$f")/.redact.XXXXXX")"; then
        log_error "Redaction failed; aborting without creating a diagnostic bundle."
        exit 1
    fi
    if ! redact < "$f" > "$tmp"; then
        rm -f "$tmp"
        log_error "Redaction failed; aborting without creating a diagnostic bundle."
        exit 1
    fi
    if ! mv -fT -- "$tmp" "$f"; then
        rm -f "$tmp"
        log_error "Redaction failed; aborting without creating a diagnostic bundle."
        exit 1
    fi
done

# Rewrite the list as the validated relative manifest for tar. It stays in
# $LIST_TMP (trap-registered) until the archive is created; an empty tar
# would exit 0, so reject an empty manifest explicitly before tarring.
if [ "${#validated_rels[@]}" -eq 0 ]; then
    log_error "Redaction file list is empty; aborting without creating a diagnostic bundle."
    exit 1
fi
: > "$LIST_TMP"
for rel in "${validated_rels[@]}"; do
    printf '%s\0' "$rel" >> "$LIST_TMP"
done

# Compress exactly the validated manifest (nothing planted in the staging
# tree after validation can ship) into an mktemp-created archive via a
# temporary path, so a failed tar leaves no partial archive behind and a
# pre-existing destination is preserved. Owner/group are stored
# numerically as 0/0 so the tarball metadata does not leak the collecting
# username. A directory (or symlink-to-directory) destination is rejected
# before mktemp/tar; mv -T then replaces any other non-regular
# destination itself instead of writing through or into it. The temp
# archive is verified with tar -tzf before publishing, so a verification
# failure cannot destroy a previously good destination.
if ! mkdir -p "$SYSREPORT_OUTPUT_DIR"; then
    log_error "Failed to create the output dir; aborting without creating a diagnostic bundle."
    exit 1
fi
if [ -d "$ARCHIVE_PATH" ]; then
    log_error "Archive destination is a directory: $ARCHIVE_PATH; aborting without creating a diagnostic bundle."
    exit 1
fi
if ! ARCHIVE_TMP="$(mktemp "$SYSREPORT_OUTPUT_DIR/.chell-diagnostic.XXXXXX")"; then
    log_error "Failed to create archive; aborting without creating a diagnostic bundle."
    exit 1
fi
if ! tar --owner=0 --group=0 --numeric-owner --no-recursion -czf "$ARCHIVE_TMP" -C "$CANON" --null -T "$LIST_TMP"; then
    log_error "Failed to create archive; aborting without creating a diagnostic bundle."
    exit 1
fi
rm -f "$LIST_TMP"
LIST_TMP=""
if ! inode="$(stat -c '%d:%i' -- "$ARCHIVE_TMP")"; then
    log_error "Failed to publish archive; aborting without creating a diagnostic bundle."
    exit 1
fi
# Verify the temp archive BEFORE publishing so a verification failure
# cannot destroy a previously good destination (trap removes the temp).
if ! tar -tzf "$ARCHIVE_TMP" > /dev/null 2>&1; then
    log_error "Archive verification failed before publishing; aborting without creating a diagnostic bundle."
    exit 1
fi
if ! mv -fT -- "$ARCHIVE_TMP" "$ARCHIVE_PATH"; then
    log_error "Failed to publish archive; aborting without creating a diagnostic bundle."
    exit 1
fi
ARCHIVE_TMP=""
# On verification failure, remove the just-published file iff it is still
# the inode captured before publishing (never some other file).
if ! { [ -f "$ARCHIVE_PATH" ] && [ ! -L "$ARCHIVE_PATH" ] && [ -s "$ARCHIVE_PATH" ] && [ "$(stat -c '%d:%i' -- "$ARCHIVE_PATH")" = "$inode" ] && [ "$(stat -c '%a' -- "$ARCHIVE_PATH")" = "600" ] && tar -tzf "$ARCHIVE_PATH" > /dev/null 2>&1; }; then
    if [ "$(stat -c '%d:%i' -- "$ARCHIVE_PATH" 2> /dev/null)" = "$inode" ]; then
        rm -f -- "$ARCHIVE_PATH"
    fi
    log_error "Published archive verification failed; aborting without creating a diagnostic bundle."
    exit 1
fi
rm -rf "$REPORT_DIR"

log_success "Diagnostic report generated successfully: $ARCHIVE_PATH"
if [ "${EUID:-}" = "0" ]; then
    echo "NOTE: this bundle is root-owned (mode 0600); before attaching it from a non-root browser, run from your normal (non-root) login shell:"
    # Under sudo $USER is usually "root"; prefer $SUDO_USER (cf. get_real_user
    # in lib/distro.sh), then a non-root $USER, else a placeholder.
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        HINT_USER="$SUDO_USER"
    elif [ -n "${USER:-}" ] && [ "$USER" != "root" ]; then
        HINT_USER="$USER"
    else
        HINT_USER="<your-username>"
    fi
    echo "  sudo chown \"$HINT_USER\" \"$ARCHIVE_PATH\"  # or copy with: sudo install -o \"\$(id -un)\" -m 0600 -- \"$ARCHIVE_PATH\" \"\$HOME/Downloads/\""
fi
echo "You can attach this file when opening issues or seeking community assistance."
echo "NOTE: The bundle is redacted, but double-check it before sharing."
