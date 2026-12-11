#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/sysreport.sh - Unified System Diagnostic & Hardware Report Generator for HP Chromebook 13 G1
set -e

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
    "" | "." | ".." | */*)
        log_error "Invalid archive name (must be a plain filename): $ARCHIVE_NAME"
        exit 1
        ;;
esac
ARCHIVE_PATH="$SYSREPORT_OUTPUT_DIR/$ARCHIVE_NAME"

# sed rules applied to every collected text file before bundling. They reduce
# common personal identifiers (MAC/IP/email/hostname/home dirs/serial
# numbers/UUIDs), but that is not a guarantee that no personal information
# ships: review the bundle before sharing it. Retained ALSA node.name values
# may still contain device identifiers beyond the masked usb- segments.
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
REDACT_ARGS=(
    -E
    -e 's/\b(hostname=")((\\.|[^"\\])*)(")/\1<HOSTNAME>\4/gI'
    -e 's/\b(hostname='\'')((\\.|[^'\''\\])*)('\'')/\1<HOSTNAME>\4/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=")((\\.|[^"\\])*)(")/\1<DEVICE>\5/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)='\'')((\\.|[^'\''\\])*)('\'')/\1<DEVICE>\5/gI'
    -e 's/\b(hostname=)((\\.|[^[:space:]])+)/\1<HOSTNAME>/gI'
    -e 's/\b((root|resume|cryptdevice|rd\.luks\.name|rd\.lvm\.lv|rd\.md\.uuid)=)((\\.|[^[:space:]])+)/\1<DEVICE>/gI'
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
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]"'\'']*[:=][[:space:]]*")((\\.|[^"\\])*)(")/\1<SERIAL>\7/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]\"'\'']*[:=][[:space:]]*'\'')((\\.|[^'\''\\])*)('\'')/\1<SERIAL>\7/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*((number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?)?[[:space:]\"'\'']*[:=][[:space:]]*['\''"]?)([^[:space:],;\"'\'']+)/\1<SERIAL>/gI'
    -e 's/([A-Za-z0-9_]*serial[[:space:]_.-]*(number|num\.?|no\.?|id|short)([[:space:]_.-]*short)?[[:space:]]+)([A-Za-z0-9][A-Za-z0-9_-]{2,})/\1<SERIAL>/gI'
    -e 's/(iSerial(number)?[[:space:]]+([0-9]+[[:space:]]+)?)[^[:space:]]+/\1<SERIAL>/gI'
    -e 's/\b([A-Za-z]*[Ss][Ee][Rr][Ii][Aa][Ll])([[:space:]]+)([A-Za-z0-9_-]*[0-9][A-Za-z0-9_-]*)/\1\2<SERIAL>/gI'
    -e 's/\b([A-Za-z]*[Ss][Ee][Rr][Ii][Aa][Ll])([[:space:]]+)([A-Za-z]{8,})/\1\2<SERIAL>/gI'
    -e 's/[Ss]erial[[:space:]]+[Nn]umber[[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][Nn][Uu][Mm][Bb][Ee][Rr][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss]erial[[:space:]]+[Nn][Oo]\.?[[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's|([Ss])/[Nn][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}|<SERIAL>|g'
    -e 's/[Ss][Nn][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][[:space:]]*[:=][[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
)
REDACT_ARGS+=(
    -e "s/(^|[^A-Za-z0-9_])${REDACT_HOSTNAME}/\1<HOSTNAME>/gI"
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
    wpctl status > "$REPORT_DIR/audio/wpctl.txt" 2> /dev/null || true
fi
if command -v pw-dump > /dev/null 2>&1; then
    # Full pw-dump JSON carries device properties (serials/USB ids); keep
    # only ALSA node.name lines, as audio/diagnose-audio.sh does. The
    # redaction rules additionally mask usb-… segments inside node names;
    # other embedded device identifiers may remain (see claim above).
    pw-dump 2> /dev/null | grep -oE '"node.name"[[:space:]]*:[[:space:]]*"alsa[^"]*"' | sort -u > "$REPORT_DIR/audio/pw-dump.json" 2> /dev/null || true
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
# removes the unredacted staging dir.
log_info "Redacting personal information (MAC/IP/email/hostname/home/serial)..."
# Materialize the file list to a checked temp file outside $REPORT_DIR and
# validate it before trusting it: a find failure (even exit 0 with empty,
# partial, or newline-separated output) must abort, not silently skip files
# that then ship unredacted. The EXIT trap also removes $LIST_TMP.
LIST_TMP="$(mktemp -t chell-sysreport-files-XXXXXX)"
if ! find "$REPORT_DIR" -type f -print0 > "$LIST_TMP"; then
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
# Independent enumeration via bash globstar (not find) for the cross-check.
shopt -s globstar
staging_files=("$REPORT_DIR"/**/*)
shopt -u globstar
staging_count=0
declare -A seen_files=()
for g in "${staging_files[@]}"; do
    if [ -f "$g" ] && [ ! -L "$g" ]; then
        staging_count=$((staging_count + 1))
    fi
done
file_count=0
while IFS= read -r -d '' f; do
    case "$f" in
        *"/../"* | *"/..")
            log_error "Redaction file list contains a traversal path: $f"
            exit 1
            ;;
        "$REPORT_DIR"/*) ;;
        *)
            log_error "Redaction file list contains a path outside the staging dir: $f"
            exit 1
            ;;
    esac
    if [ -L "$f" ] || [ ! -f "$f" ]; then
        log_error "Redaction file list entry is not a regular file: $f"
        exit 1
    fi
    seen_files["$f"]=1
    file_count=$((file_count + 1))
    tmp="${f}.redact.$$"
    if ! redact < "$f" > "$tmp"; then
        rm -f "$tmp"
        log_error "Redaction failed; aborting without creating a diagnostic bundle."
        exit 1
    fi
    if ! mv -f "$tmp" "$f"; then
        rm -f "$tmp"
        log_error "Redaction failed; aborting without creating a diagnostic bundle."
        exit 1
    fi
done < "$LIST_TMP"
if [ "$file_count" -ne "$staging_count" ]; then
    log_error "Redacted file count mismatch (redacted $file_count, staging $staging_count); aborting without creating a diagnostic bundle."
    exit 1
fi
for g in "${staging_files[@]}"; do
    if [ -f "$g" ] && [ ! -L "$g" ] && [ -z "${seen_files["$g"]+x}" ]; then
        log_error "Staging file was not redacted: $g"
        exit 1
    fi
done
rm -f "$LIST_TMP"
LIST_TMP=""

# Compress into an mktemp-created archive (no predictable $$ name to
# pre-plant a symlink on) via a temporary path, so a failed tar leaves no
# partial archive behind. Owner/group are stored numerically as 0/0 so the
# tarball metadata does not leak the collecting username.
mkdir -p "$SYSREPORT_OUTPUT_DIR"
ARCHIVE_TMP="$(mktemp "$SYSREPORT_OUTPUT_DIR/.chell-diagnostic.XXXXXX")"
tar --owner=0 --group=0 --numeric-owner -czf "$ARCHIVE_TMP" -C "$REPORT_DIR" .
mv -f "$ARCHIVE_TMP" "$ARCHIVE_PATH"
ARCHIVE_TMP=""
rm -rf "$REPORT_DIR"

log_success "Diagnostic report generated successfully: $ARCHIVE_NAME"
echo "You can attach this file when opening issues or seeking community assistance."
echo "NOTE: The bundle is redacted, but double-check it before sharing."
