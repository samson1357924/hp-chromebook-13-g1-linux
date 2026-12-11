#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/sysreport-test.sh - Hermetic tests for scripts/sysreport.sh privacy
# redaction: sentinel secrets must not ship in the tarball, and a forced
# redaction failure must fail closed (nonzero exit, no tarball, staging dir
# removed).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET="$REPO_ROOT/scripts/sysreport.sh"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/sysreport-test.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

PASS=0
FAIL=0
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}
ok() { PASS=$((PASS + 1)); }
assert_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then ok; else fail "$3 (missing: $1)"; fi
}
assert_not_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then fail "$3 (unexpected: $1)"; else ok; fi
}
assert_file_contains() {
    if grep -qF -- "$2" "$1" 2> /dev/null; then ok; else fail "$3 (missing in $1: $2)"; fi
}
assert_file_not_contains() {
    if grep -qF -- "$2" "$1" 2> /dev/null; then fail "$3 (unexpected in $1: $2)"; else ok; fi
}
assert_no_staging_left() {
    local leftover
    leftover="$(find "$SANDBOX/tmpdir" -mindepth 1 -name 'chell-sysreport-*' -print 2> /dev/null)"
    if [ -n "$leftover" ]; then
        fail "$1 (staging left: $leftover)"
    else
        ok
    fi
}

# Sentinel secrets that must never appear in the produced tarball.
SENT_MAC="02:ca:fe:ba:be:01"
SENT_IP="198.51.100.77"
SENT_EMAIL="sentinel.user@example.com"
SENT_HOST="chelltesthost"
SENT_HOME_USER="sentineluser"
SENT_UUID="11111111-2222-3333-4444-555555555555"
SENT_BAT_SERIAL="SENTINELBATSERIAL999"
SENT_MANUFACTURER="SENTINELMANUFACTURER999"
SENT_BAT_MODEL="SENTINELBATMODEL999"
SENT_ISERIAL="SENTINELISERIAL999"
SENT_PW_SERIAL="SENTINELPWSERIAL999"
SENT_PW_OBJECT="SENTINELPWOBJECT999"
SENT_PW_MEDIA="SENTINELPWMEDIA999"
SENT_SERIAL_1="SENTINELSERIALNUM1"
SENT_SERIAL_2="SENTINELSERIALNUM2"
SENT_SERIAL_3="SENTINELSERIALNUM3"
SENT_SERIAL_4="SENTINELSERIALNUM4"
SENT_SERIAL_5="SENTINELSERIALNUM5"
SENT_DMESG_SERIAL="SENTINELDMESGSERIAL999"
SENT_SER_UPCOLON="SENTINELSERUPCOLON1"
SENT_SER_UPSPACE="SENTINELSERUPSPACE2"
SENT_SER_MIXCOLON="SENTINELSERMIXCOLON3"
SENT_SER_MIXCOLON2="SENTINELSERMIXCOLON4"
SENT_SER_NUM="SENTINELSERNUM5"
SENT_SER_ID="SENTINELSERID6"
SENT_SER_ID2="SENTINELSERID7"
SENT_SER_SHORT="SENTINELSERSHORT8"
SENT_SER_ISN="SENTINELSERISN9"
SENT_SER_ISN2="SENTINELSERISN10"
SENT_SER_SQ="SENTINELSERSQ11"
SENT_SER_NO="SENTINELSERNO12"
SENT_SER_ISN3="SENTINELISERNUM13"
SENT_SER_ISERBARE="SENTINELISERBARE14"
SENT_MAC_NOSEP="aabbccddeeff03"
SENT_CMD_BYID="SENTINELCMDBYID999"
SENT_CMD_LUKS="SENTINELCMDLUKS999"
SENT_CMD_HOST="SENTINELCMDHOST999"
SENT_CMD_LABEL="SENTINELCMDLABEL999"
SENT_VFAT_UUID="AB12-CD34"
SENT_HEX32="deadbeef00112233deadbeef00112233"
SENT_HEX32_BARE="0123456789abcdef0123456789abcdef"
SENT_MAC12="02cafe99aabb"
SENT_BARE12="deadbeefcafe"
SENT_PW_NODE="SENTINELPWNODE999"
SENT_BARE_SERIAL="SENTINELBARESERIAL999"
SENT_BARE_MIXED="SENTINELBAREMIXED888"
SENT_BARE_ALPHA="SENTINELBAREALPHAONLY"
SENT_QSER_HEAD="SENTINELQSERHEAD111"
SENT_QSER_TAIL="SENTINELQSERTAIL222"
SENT_QSER_SQ_HEAD="SENTINELQSERSQHEAD333"
SENT_QSER_SQ_TAIL="SENTINELQSERSQTAIL444"
SENT_JSONSER_HEAD="SENTINELJSONHEAD555"
SENT_JSONSER_TAIL="SENTINELJSONTAIL666"
SENT_QROOT_HEAD="SENTINELQROOTHEAD777"
SENT_QROOT_TAIL="SENTINELQROOTTAIL888"
SENT_QHOST_HEAD="SENTINELQHOSTHEAD999"
SENT_QHOST_TAIL="SENTINELQHOSTTAIL000"
SENT_MAPPER="SENTINELMAPPER999"
SENT_SERIAL_BYID="SENTINELSERIALBYID999"
SENT_EUI64="02:ca:fe:ba:be:01:de:ad"
SENT_EUI64_TAIL=":de:ad"
SENT_EUI64_HYPH="02-ca-fe-ba-be-01-de-ad"
SENT_EUI64_HYPH_TAIL="-de-ad"
SENT_RD_LUKS="SENTINELRDLUKS999"
SENT_RD_LVM="SENTINELRDLVM999"
SENT_RD_MD_HEAD="SENTINELRDMDHEAD111"
SENT_RD_MD_TAIL="SENTINELRDMDTAIL222"
SENT_ESC_ROOT_HEAD="SENTINELSCROOTHEAD333"
SENT_ESC_ROOT_TAIL="SENTINELSCROOTTAIL444"
SENT_ALSA_COLON="SENTINELALSACOLON999"
SENT_MAPPED_IP="203.0.113.99"
SENT_HOME_PCT_HEAD="SENTINELHOMEHEAD999"
SENT_HOME_PCT_TAIL="SENTINELHOMETAIL888"
SENT_WLAN_MAC="a1b2c3d4e5f6"
SENT_WPCTL_BT="Alice Personal Bluetooth Headphones"
SENT_WPCTL_LIVING="Living Room Speakers"
SENT_WPCTL_STREAM="SENTINELSTREAMTITLE"
SENT_WPCTL_CLIENT="SENTINELCLIENT"
SENT_WPCTL_ENDPOINT="SENTINELENDPOINT999"
SENT_WPCTL_VIDEO="SENTINELVIDEOCAMERA999"
SENT_WPCTL_COLON="SENTINELCOLON999"
SENT_WPCTL_VOL="SENTINELVOL999"
TEST_USER="$(id -un)"
BASH_BIN="$(command -v bash)"

mkdir -p "$SANDBOX/bin" "$SANDBOX/failbin" "$SANDBOX/failallbin" "$SANDBOX/dmi" \
    "$SANDBOX/bat0" "$SANDBOX/tmpdir" "$SANDBOX/wireplumber" \
    "$SANDBOX/hostfb1bin" "$SANDBOX/hostabortbin" "$SANDBOX/findfailbin" \
    "$SANDBOX/findpartialbin" "$SANDBOX/nofindbin" "$SANDBOX/findemptybin" \
    "$SANDBOX/findnlbin" "$SANDBOX/findonebin" "$SANDBOX/findnonulbin" \
    "$SANDBOX/findoutsidebin" "$SANDBOX/plainwpctlbin"

# --- Fixtures ----------------------------------------------------------------
for f in board_name product_name product_family sys_vendor board_vendor \
    bios_version bios_vendor bios_date modalias uevent; do
    printf 'fixture-%s\n' "$f" > "$SANDBOX/dmi/$f"
done
printf 'BOOT_IMAGE=/vmlinuz root=/dev/disk/by-id/usb-%s-part1 resume=UUID=%s cryptdevice=UUID=%s:%s hostname=%s ro /dev/disk/by-label/%s UUID=%s %s hwaddr=%s %s console=tty0 serial console quiet rd.luks.name=%s rd.lvm.lv=%s rd.md.uuid=%s:%s root=LABEL=%s\\ %s serial port ttyS0\n' \
    "$SENT_CMD_BYID" "$SENT_HEX32" "$SENT_UUID" "$SENT_CMD_LUKS" "$SENT_CMD_HOST" \
    "$SENT_CMD_LABEL" "$SENT_VFAT_UUID" "$SENT_HEX32_BARE" "$SENT_MAC12" "$SENT_BARE12" \
    "$SENT_RD_LUKS" "$SENT_RD_LVM" "$SENT_RD_MD_HEAD" "$SENT_RD_MD_TAIL" \
    "$SENT_ESC_ROOT_HEAD" "$SENT_ESC_ROOT_TAIL" \
    > "$SANDBOX/cmdline"
printf '%s\n' "$SENT_HOST" > "$SANDBOX/kernel-hostname"
printf 'NAME="FixtureOS"\nID=fixture\n' > "$SANDBOX/os-release"
printf '[s2idle] deep\n' > "$SANDBOX/mem_sleep"
printf '0 [SSM4567 ]: AVS I2S SSM4567\n' > "$SANDBOX/asound-cards"
cat > "$SANDBOX/bat0/uevent" << EOF
POWER_SUPPLY_NAME=BAT0
POWER_SUPPLY_TYPE=Battery
POWER_SUPPLY_STATUS=Charging
POWER_SUPPLY_PRESENT=1
POWER_SUPPLY_TECHNOLOGY=Li-ion
POWER_SUPPLY_CAPACITY=87
POWER_SUPPLY_CHARGE_TYPE=Fast
POWER_SUPPLY_CHARGE_BEHAVIOUR=standard
POWER_SUPPLY_TEMP=250
POWER_SUPPLY_VOLTAGE_MAX_DESIGN=13200000
POWER_SUPPLY_VOLTAGE_NOW=12000000
POWER_SUPPLY_SERIAL_NUMBER=$SENT_BAT_SERIAL
POWER_SUPPLY_MANUFACTURER=$SENT_MANUFACTURER
POWER_SUPPLY_MODEL_NAME=$SENT_BAT_MODEL
EOF
cat > "$SANDBOX/pw-dump-input" << EOF
[
  {"id": 40, "props": {"node.name": "alsa_output.platform-avs_ssm4567", "serial": "$SENT_PW_SERIAL"}},
  {"id": 41, "props": {"node.name": "alsa_card.platform-avs_ssm4567", "object.serial": "$SENT_PW_OBJECT"}},
  {"id": 42, "props": {"media.name": "$SENT_PW_MEDIA", "node.name": "some_stream"}},
  {"id": 43, "props": {"node.name": "alsa_output.usb-VENDOR_$SENT_PW_NODE"}},
  {"id": 44, "props": {"node.name": "alsa_output.usb-VENDOR:$SENT_ALSA_COLON"}}
]
EOF

# --- Command stubs (stub PATH) ------------------------------------------------
cat > "$SANDBOX/bin/hostname" << EOF
#!/bin/sh
printf '%s\n' "$SENT_HOST"
EOF
cat > "$SANDBOX/bin/uname" << EOF
#!/bin/sh
if [ "\${1:-}" = "-n" ]; then
    printf '%s\n' "$SENT_HOST"
else
    printf '%s\n' "Linux $SENT_HOST $SENT_HOST $SENT_HOST 6.12.0-fixture x86_64 GNU/Linux $SENT_MAC $SENT_IP $SENT_EMAIL SerialNumber=$SENT_SERIAL_1 Serial Number: $SENT_SERIAL_2 serial_number=$SENT_SERIAL_3 POWER_SUPPLY_SERIAL_NUMBER=$SENT_SERIAL_4 SERIAL_NUMBER=$SENT_SERIAL_5 /home/$SENT_HOME_USER"
fi
EOF
cat > "$SANDBOX/bin/lspci" << 'EOF'
#!/bin/sh
printf '%s\n' "00:02.0 VGA compatible controller: Intel Corporation"
EOF
cat > "$SANDBOX/bin/lsusb" << EOF
#!/bin/sh
printf '%s\n' "Bus 001 Device 002: ID 8087:0024 Intel Corp."
printf '%s\n' "    iSerial  3 $SENT_ISERIAL"
EOF
cat > "$SANDBOX/bin/dmesg" << EOF
#!/bin/sh
printf '%s\n' "[  123.456789] wlan0: associated with $SENT_MAC (SerialNumber=$SENT_DMESG_SERIAL)"
printf '%s\n' "SERIAL NUMBER: $SENT_SER_UPCOLON"
printf '%s\n' "SERIAL NUMBER $SENT_SER_UPSPACE"
printf '%s\n' "Serial NUMBER: $SENT_SER_MIXCOLON"
printf '%s\n' "SERIAL Number: $SENT_SER_MIXCOLON2"
printf '%s\n' "Serial Num: $SENT_SER_NUM"
printf '%s\n' "serial_id=$SENT_SER_ID"
printf '%s\n' "serialid=$SENT_SER_ID2"
printf '%s\n' "ID_SERIAL_SHORT=$SENT_SER_SHORT"
printf '%s\n' "iSerialNumber=$SENT_SER_ISN"
printf '%s\n' "iSerialNumber $SENT_SER_ISN2"
printf '%s\n' "'serial': '$SENT_SER_SQ'"
printf '%s\n' "SERIAL NO.: $SENT_SER_NO"
printf '%s\n' "iSerialNumber 1 $SENT_SER_ISN3"
printf '%s\n' "iSerial $SENT_SER_ISERBARE"
printf '%s\n' "mac-nosep=$SENT_MAC_NOSEP"
printf '%s\n' "serial console enabled"
printf '%s\n' "Serial $SENT_BARE_SERIAL end"
printf '%s\n' "SeRiAl $SENT_BARE_MIXED end"
printf '%s\n' "SERIAL $SENT_BARE_ALPHA end"
printf '%s\n' "serial port ttyS0"
printf '%s\n' "serial_number=\"$SENT_QSER_HEAD $SENT_QSER_TAIL\" end"
printf '%s\n' "serial_number='$SENT_QSER_SQ_HEAD $SENT_QSER_SQ_TAIL' end"
printf '%s\n' "\"serial\": \"$SENT_JSONSER_HEAD $SENT_JSONSER_TAIL\""
printf '%s\n' "root=\"LABEL=$SENT_QROOT_HEAD $SENT_QROOT_TAIL\" ro"
printf '%s\n' "hostname=\"$SENT_QHOST_HEAD $SENT_QHOST_TAIL\" ro"
printf '%s\n' "$SENT_HOST,$SENT_HOST comma-pair"
printf '%s\n' "$SENT_HOST;$SENT_HOST semicolon-pair"
printf '%s\n' "/dev/mapper/$SENT_MAPPER"
printf '%s\n' "/dev/serial/by-id/usb-$SENT_SERIAL_BYID-part1"
printf '%s\n' "eui64 $SENT_EUI64 end"
printf '%s\n' "eui64hyph $SENT_EUI64_HYPH end"
printf '%s\n' "mapped ::ffff:$SENT_MAPPED_IP end"
printf '%s\n' "/home/$SENT_HOME_PCT_HEAD%$SENT_HOME_PCT_TAIL"
printf '%s\n' "wlan_mac=$SENT_WLAN_MAC"
printf '%s\n' "organicdeadbeef0011 benign"
EOF
# wpctl stub: real tree-glyph layout. SENT_MAC is deliberately no longer
# routed through a wpctl Streams line: Streams are now dropped at
# collection instead of relying on generic MAC redaction, and MAC
# coverage remains via the uname/dmesg fixtures above.
cat > "$SANDBOX/bin/wpctl" << EOF
#!/bin/sh
printf '%s\n' "Audio" " ├─ Sinks:" " │  *   64. Built-in Speakers (SSM4567) [vol: 0.50]" " │      71. $SENT_WPCTL_BT [vol: 0.80]" " │      68. $SENT_WPCTL_COLON:" " │      69. UnknownVolDev [vol: $SENT_WPCTL_VOL]" " │      42. Dummy Output [vol: 1.00]" " │      67. Headphones (NAU8825) [vol: 0.65]" " │      66. HDMI Audio Output [vol: 0.30]" " │      77. $SENT_WPCTL_LIVING [vol: 0.40]" " │  " " ├─ Sources:" " │  *   61. Internal Mic (DMIC) [vol: 0.55]" " ├─ Sink endpoints:" " │      65. $SENT_WPCTL_ENDPOINT" " ├─ Source endpoints:" " │      66. $SENT_WPCTL_ENDPOINT" " ├─ Streams:" " │   90. $SENT_WPCTL_STREAM — Firefox / $SENT_WPCTL_CLIENT" " └─ Clients:" " │   12. $SENT_WPCTL_CLIENT" "Video" " ├─ Sources:" " │      70. $SENT_WPCTL_VIDEO"
EOF
# Plain-format wpctl stub (no tree glyphs) in an overlay bin dir, used by
# the section 9 mini-run so both wpctl layouts are exercised.
cat > "$SANDBOX/plainwpctlbin/wpctl" << EOF
#!/bin/sh
printf '%s\n' "Audio" " Sinks:" "  * 64. Built-in Speakers (SSM4567) [vol: 0.50]" "  71. $SENT_WPCTL_BT [vol: 0.80]" "  42. Dummy Output [vol: 1.00]" " Sources:" "  * 61. Internal Digital Mic (DMIC) [vol: 0.55]" " Sink endpoints:" "  65. $SENT_WPCTL_ENDPOINT" " Streams:" "  90. $SENT_WPCTL_STREAM — Firefox / $SENT_WPCTL_CLIENT" "Video" " Sources:" "  70. $SENT_WPCTL_VIDEO"
EOF
chmod +x "$SANDBOX/plainwpctlbin/wpctl"
cat > "$SANDBOX/bin/pw-dump" << 'EOF'
#!/bin/sh
cat "${PW_DUMP_FILE:-/dev/null}"
EOF
cat > "$SANDBOX/bin/aplay" << 'EOF'
#!/bin/sh
printf '%s\n' "card 0: SSM4567 [AVS I2S SSM4567]"
EOF
cat > "$SANDBOX/bin/arecord" << 'EOF'
#!/bin/sh
printf '%s\n' "card 0: DMIC [AVS DMIC]"
EOF
cat > "$SANDBOX/bin/amixer" << 'EOF'
#!/bin/sh
printf '%s\n' "values=1500000000"
EOF
cat > "$SANDBOX/bin/alsaucm" << 'EOF'
#!/bin/sh
printf '%s\n' "Verb.HiFi"
EOF
chmod +x "$SANDBOX/bin"/*

# Failing-sed stub: fail only redaction invocations (sed -E ...), delegate
# everything else (e.g. hostname escaping) to the real sed.
REAL_SED="$(command -v sed)"
cat > "$SANDBOX/failbin/sed" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "-E" ]; then
    echo "stub sed: forced redaction failure" >&2
    exit 1
fi
exec "${REAL_SED:-/usr/bin/sed}" "$@"
EOF
chmod +x "$SANDBOX/failbin/sed"
cat > "$SANDBOX/failallbin/sed" << 'EOF'
#!/bin/sh
echo "stub sed: forced failure" >&2
exit 1
EOF
chmod +x "$SANDBOX/failallbin/sed"

# hostname command failing (uname -n in bin/ still supplies the fallback).
cat > "$SANDBOX/hostfb1bin/hostname" << 'EOF'
#!/bin/sh
exit 1
EOF
cat > "$SANDBOX/hostabortbin/hostname" << 'EOF'
#!/bin/sh
exit 1
EOF
cat > "$SANDBOX/hostabortbin/uname" << EOF
#!/bin/sh
if [ "\${1:-}" = "-n" ]; then
    exit 1
fi
exec "$SANDBOX/bin/uname" "\$@"
EOF
chmod +x "$SANDBOX/hostfb1bin/hostname" "$SANDBOX/hostabortbin"/*

# find failing: no output, and partial output before exiting.
cat > "$SANDBOX/findfailbin/find" << 'EOF'
#!/bin/sh
echo "stub find: forced failure" >&2
exit 1
EOF
cat > "$SANDBOX/findpartialbin/find" << 'EOF'
#!/bin/sh
printf 'partial-record\0'
exit 1
EOF
# find exiting 0 with malformed output: empty list, newline-separated
# names, a single valid record, and a final record missing its NUL.
cat > "$SANDBOX/findemptybin/find" << 'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SANDBOX/findnlbin/find" << 'EOF'
#!/bin/sh
printf '%s\n' "$1/hardware/lspci.txt" "$1/hardware/lsusb.txt"
exit 0
EOF
cat > "$SANDBOX/findonebin/find" << 'EOF'
#!/bin/sh
printf '%s\0' "$1/hardware/lspci.txt"
exit 0
EOF
cat > "$SANDBOX/findnonulbin/find" << 'EOF'
#!/bin/sh
printf '%s\0%s' "$1/hardware/lspci.txt" "$1/hardware/lsusb.txt"
exit 0
EOF
cat > "$SANDBOX/findoutsidebin/find" << 'EOF'
#!/bin/sh
printf '%s\0' "${SYSREPORT_OUTPUT_DIR:-/nonexistent}/secret.txt"
exit 0
EOF
chmod +x "$SANDBOX/findfailbin/find" "$SANDBOX/findpartialbin/find" \
    "$SANDBOX/findemptybin/find" "$SANDBOX/findnlbin/find" \
    "$SANDBOX/findonebin/find" "$SANDBOX/findnonulbin/find" \
    "$SANDBOX/findoutsidebin/find"

# PATH with every real tool sysreport needs except find itself.
for c in cat grep sed sort mktemp date tar mv rm mkdir ls dirname tail od tr; do
    for base in /usr/bin /bin; do
        if [ -x "$base/$c" ] && [ ! -e "$SANDBOX/nofindbin/$c" ]; then
            ln -s "$base/$c" "$SANDBOX/nofindbin/$c"
        fi
    done
done

NORMAL_PATH="$SANDBOX/bin:$PATH"
PLAIN_PATH="$SANDBOX/plainwpctlbin:$SANDBOX/bin:$PATH"
FAIL_PATH="$SANDBOX/failbin:$SANDBOX/bin:$PATH"
FAILALL_PATH="$SANDBOX/failallbin:$SANDBOX/bin:$PATH"
HOSTFB_PATH="$SANDBOX/hostfb1bin:$SANDBOX/bin:$PATH"
HOSTABORT_PATH="$SANDBOX/hostabortbin:$SANDBOX/bin:$PATH"
FINDFAIL_PATH="$SANDBOX/findfailbin:$SANDBOX/bin:$PATH"
FINDPARTIAL_PATH="$SANDBOX/findpartialbin:$SANDBOX/bin:$PATH"
FINDEMPTY_PATH="$SANDBOX/findemptybin:$SANDBOX/bin:$PATH"
FINDNL_PATH="$SANDBOX/findnlbin:$SANDBOX/bin:$PATH"
FINDONE_PATH="$SANDBOX/findonebin:$SANDBOX/bin:$PATH"
FINDNONUL_PATH="$SANDBOX/findnonulbin:$SANDBOX/bin:$PATH"
FINDOUTSIDE_PATH="$SANDBOX/findoutsidebin:$SANDBOX/bin:$PATH"
NOFIND_PATH="$SANDBOX/bin:$SANDBOX/nofindbin"

run_sysreport() {
    local out_dir="$1"
    local path_val="$2"
    local archive_name="${3:-chell-diagnostic-test.tar.gz}"
    local proc_hostname="${4:-$SANDBOX/kernel-hostname}"
    env \
        PATH="$path_val" \
        TMPDIR="$SANDBOX/tmpdir" \
        LOG_FILE="$SANDBOX/sysreport.log" \
        REAL_SED="$REAL_SED" \
        PW_DUMP_FILE="$SANDBOX/pw-dump-input" \
        SYSREPORT_DMI_DIR="$SANDBOX/dmi" \
        SYSREPORT_PROC_CMDLINE="$SANDBOX/cmdline" \
        SYSREPORT_OS_RELEASE="$SANDBOX/os-release" \
        SYSREPORT_MEM_SLEEP="$SANDBOX/mem_sleep" \
        SYSREPORT_ASOUND_CARDS="$SANDBOX/asound-cards" \
        SYSREPORT_BAT0_DIR="$SANDBOX/bat0" \
        SYSREPORT_WIREPLUMBER_CONF_DIR="$SANDBOX/wireplumber" \
        SYSREPORT_PROC_HOSTNAME="$proc_hostname" \
        SYSREPORT_OUTPUT_DIR="$out_dir" \
        SYSREPORT_ARCHIVE_NAME="$archive_name" \
        "$BASH_BIN" "$TARGET"
}

# Assert the last run (rc set by caller) failed closed: nonzero exit, no
# files in the output dir, the expected message, no staging left behind.
check_failed_run() {
    local label="$1"
    local logfile="$2"
    local outdir="$3"
    local needle="$4"
    if [ "$rc" -ne 0 ]; then ok; else fail "$label should exit nonzero"; fi
    if [ -n "$(find "$outdir" -type f -print)" ]; then
        fail "$label left files in output dir"
    else
        ok
    fi
    assert_file_contains "$logfile" "$needle" "$label should report failure"
    assert_no_staging_left "$label should remove its staging dir"
}

# ---------------------------------------------------------------------------
# 1. Normal run: valid tarball with expected files, no sentinel secrets
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-normal" "$SANDBOX/extract"
set +e
run_sysreport "$SANDBOX/out-normal" "$NORMAL_PATH" > "$SANDBOX/normal.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "normal run should exit 0 (got $rc)"; fi

ARCHIVE="$SANDBOX/out-normal/chell-diagnostic-test.tar.gz"
if [ -f "$ARCHIVE" ]; then ok; else fail "normal run should create the tarball"; fi

if [ -f "$ARCHIVE" ]; then
    tar -tzf "$ARCHIVE" > "$SANDBOX/listing.txt"
    for expected in hardware/lspci.txt hardware/lsusb.txt hardware/dmi_board \
        system/cmdline.txt system/uname.txt system/os-release.txt \
        system/mem_sleep.txt system/dmesg_warnings.txt \
        audio/aplay.txt audio/arecord.txt audio/wpctl.txt \
        audio/pw-dump.txt audio/cards.txt ec/battery.txt; do
        assert_file_contains "$SANDBOX/listing.txt" "$expected" "tarball should contain $expected"
    done
    tar -xzf "$ARCHIVE" -C "$SANDBOX/extract"

    for secret in "$SENT_MAC" "$SENT_IP" "$SENT_EMAIL" "$SENT_HOST" \
        "$SENT_HOME_USER" "$SENT_UUID" "$SENT_BAT_SERIAL" \
        "$SENT_MANUFACTURER" "$SENT_BAT_MODEL" "$SENT_ISERIAL" \
        "$SENT_PW_SERIAL" "$SENT_PW_OBJECT" "$SENT_PW_MEDIA" "$SENT_PW_NODE" \
        "$SENT_SERIAL_1" "$SENT_SERIAL_2" "$SENT_SERIAL_3" "$SENT_SERIAL_4" \
        "$SENT_SERIAL_5" "$SENT_DMESG_SERIAL" \
        "$SENT_SER_UPCOLON" "$SENT_SER_UPSPACE" "$SENT_SER_MIXCOLON" \
        "$SENT_SER_MIXCOLON2" "$SENT_SER_NUM" "$SENT_SER_ID" "$SENT_SER_ID2" \
        "$SENT_SER_SHORT" "$SENT_SER_ISN" "$SENT_SER_ISN2" "$SENT_SER_SQ" \
        "$SENT_SER_NO" "$SENT_SER_ISN3" "$SENT_SER_ISERBARE" \
        "$SENT_CMD_BYID" "$SENT_CMD_LUKS" "$SENT_CMD_HOST" "$SENT_CMD_LABEL" \
        "$SENT_VFAT_UUID" "$SENT_HEX32" "$SENT_HEX32_BARE" "$SENT_MAC12" \
        "$SENT_MAC_NOSEP" \
        "$SENT_BARE_SERIAL" "$SENT_BARE_MIXED" "$SENT_BARE_ALPHA" \
        "$SENT_QSER_HEAD" "$SENT_QSER_TAIL" "$SENT_QSER_SQ_HEAD" \
        "$SENT_QSER_SQ_TAIL" "$SENT_JSONSER_HEAD" "$SENT_JSONSER_TAIL" \
        "$SENT_QROOT_HEAD" "$SENT_QROOT_TAIL" "$SENT_QHOST_HEAD" \
        "$SENT_QHOST_TAIL" "$SENT_MAPPER" "$SENT_SERIAL_BYID" \
        "$SENT_EUI64" "$SENT_EUI64_TAIL" "$SENT_EUI64_HYPH" \
        "$SENT_EUI64_HYPH_TAIL" "$SENT_RD_LUKS" "$SENT_RD_LVM" \
        "$SENT_RD_MD_HEAD" "$SENT_RD_MD_TAIL" "$SENT_ESC_ROOT_HEAD" \
        "$SENT_ESC_ROOT_TAIL" "$SENT_ALSA_COLON" "$SENT_MAPPED_IP" \
        "$SENT_HOME_PCT_HEAD" "$SENT_HOME_PCT_TAIL" "$SENT_WLAN_MAC" \
        "$SENT_WPCTL_BT" "$SENT_WPCTL_LIVING" "$SENT_WPCTL_STREAM" \
        "$SENT_WPCTL_CLIENT" "$SENT_WPCTL_ENDPOINT" "$SENT_WPCTL_VIDEO" \
        "$SENT_WPCTL_COLON" "$SENT_WPCTL_VOL"; do
        if grep -R -qF -- "$secret" "$SANDBOX/extract" 2> /dev/null; then
            fail "sentinel secret leaked into tarball: $secret"
        else
            ok
        fi
    done

    # Battery: allowlisted safe fields kept, serial-like keys dropped.
    assert_file_contains "$SANDBOX/extract/ec/battery.txt" "POWER_SUPPLY_STATUS=Charging" "battery status should be kept"
    assert_file_contains "$SANDBOX/extract/ec/battery.txt" "POWER_SUPPLY_CAPACITY=87" "battery capacity should be kept"
    assert_file_contains "$SANDBOX/extract/ec/battery.txt" "POWER_SUPPLY_CHARGE_TYPE=Fast" "battery charge type should be kept"
    assert_file_contains "$SANDBOX/extract/ec/battery.txt" "POWER_SUPPLY_CHARGE_BEHAVIOUR=standard" "battery charge behaviour should be kept"
    assert_file_contains "$SANDBOX/extract/ec/battery.txt" "POWER_SUPPLY_TEMP=250" "battery temperature should be kept"
    assert_file_contains "$SANDBOX/extract/ec/battery.txt" "POWER_SUPPLY_VOLTAGE_MAX_DESIGN=13200000" "battery max voltage design should be kept"
    assert_file_not_contains "$SANDBOX/extract/ec/battery.txt" "SERIAL_NUMBER" "battery serial key should be dropped"
    assert_file_not_contains "$SANDBOX/extract/ec/battery.txt" "MANUFACTURER" "battery manufacturer key should be dropped"
    assert_file_not_contains "$SANDBOX/extract/ec/battery.txt" "MODEL_NAME" "battery model key should be dropped"

    # Cmdline: sensitive keys wholesale, non-canonical UUID/MAC forms, and
    # lsusb iSerial are redacted; benign tokens are preserved.
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "root=<DEVICE>" "cmdline root= value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "resume=<DEVICE>" "cmdline resume= value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "cryptdevice=<DEVICE>" "cmdline cryptdevice= value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "hostname=<HOSTNAME>" "cmdline hostname= value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "UUID=<UUID>" "vfat UUID should be redacted"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "hwaddr=<MAC>" "labelled 12-hex MAC should be redacted"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "$SENT_BARE12" "unlabelled 12-hex token should be preserved"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "serial console" "benign 'serial console' should be preserved"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "quiet" "benign cmdline keys should be preserved"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial console" "dmesg 'serial console' should be preserved"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "mac-nosep=<MAC>" "labelled mac-nosep 12+ hex MAC should be redacted"
    assert_file_contains "$SANDBOX/extract/hardware/lsusb.txt" "iSerial" "lsusb iSerial label should be kept"
    assert_file_contains "$SANDBOX/extract/hardware/lsusb.txt" "<SERIAL>" "lsusb iSerial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "rd.luks.name=<DEVICE>" "cmdline rd.luks.name= value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "rd.lvm.lv=<DEVICE>" "cmdline rd.lvm.lv= value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "rd.md.uuid=<DEVICE>" "cmdline rd.md.uuid= value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" "serial port ttyS0" "benign 'serial port ttyS0' in cmdline should be preserved"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial port ttyS0" "benign 'serial port ttyS0' in dmesg should be preserved"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "Serial <SERIAL>" "bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "SeRiAl <SERIAL>" "mixed-case bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number=\"<SERIAL>\"" "double-quoted serial should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number='<SERIAL>'" "single-quoted serial should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" '"serial": "<SERIAL>"' "JSON serial should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "root=<DEVICE>" "quoted root= value in dmesg should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "hostname=<HOSTNAME>" "quoted hostname= value in dmesg should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "<HOSTNAME>,<HOSTNAME>" "comma-separated hostname pair should both be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "<HOSTNAME>;<HOSTNAME>" "semicolon-separated hostname pair should both be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "<DEVICE>" "/dev/mapper and /dev/serial/by-id values should be redacted to <DEVICE>"
    assert_file_not_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "/dev/mapper/$SENT_MAPPER" "/dev/mapper sentinel should not remain in dmesg"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "eui64 <MAC> end" "EUI-64 colon form should be redacted as one <MAC>"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "eui64hyph <MAC> end" "EUI-64 hyphen form should be redacted as one <MAC>"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "mapped <IP6> end" "IPv4-mapped IPv6 should be redacted as one <IP6>"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "/home/<USER>" "/home user with % suffix should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "wlan_mac=<MAC>" "labelled wlan_mac MAC should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "organicdeadbeef0011" "unlabelled hex-like suffix inside a word should be preserved"

    # pw-dump: only ALSA node.name lines survive, in pw-dump.txt
    # (line-delimited fragments, not JSON).
    assert_file_contains "$SANDBOX/extract/audio/pw-dump.txt" '"node.name": "alsa_output.platform-avs_ssm4567"' "pw-dump ALSA node.name should be kept"
    assert_file_not_contains "$SANDBOX/extract/audio/pw-dump.txt" "some_stream" "pw-dump non-ALSA nodes should be dropped"
    assert_file_contains "$SANDBOX/extract/audio/pw-dump.txt" "alsa_output.usb-<SERIAL>" "pw-dump usb- node.name segment should be masked"

    # wpctl: only Audio Sinks/Sources survive; unknown descriptions
    # become <DEVICE>; stream/client/endpoint/video names never ship.
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "Sinks:" "wpctl Sinks header should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "Sources:" "wpctl Sources header should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "Built-in Speakers (SSM4567)" "wpctl allowlisted sink description should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "* 64." "wpctl default marker should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "[vol: 0.50]" "wpctl volume suffix should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "Internal Mic (DMIC)" "wpctl allowlisted source description should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "Dummy Output" "wpctl Dummy Output sink should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "Headphones (NAU8825)" "wpctl NAU8825 headphones sink should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "HDMI Audio Output" "wpctl HDMI sink should be kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "71. <DEVICE> [vol: 0.80]" "wpctl unknown Bluetooth sink should become <DEVICE> with vol kept"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "77. <DEVICE> [vol: 0.40]" "wpctl renamed living-room speakers should become <DEVICE>"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "68. <DEVICE>" "wpctl colon-ending entry should become <DEVICE> without switching section off"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "69. <DEVICE>" "wpctl non-numeric vol content should not pass through as vol"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_BT" "wpctl Bluetooth name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_LIVING" "wpctl living-room speaker name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_ENDPOINT" "wpctl endpoint name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_STREAM" "wpctl stream title should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_CLIENT" "wpctl client name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_VIDEO" "wpctl video device name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "Streams:" "wpctl Streams section should be dropped"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "Sink endpoints:" "wpctl Sink endpoints section should be dropped"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "Video" "wpctl Video section should be dropped"

    # Tar metadata must not leak the collecting username (stored as 0/0),
    # and no mktemp archive temp file may be left behind.
    tar -tvf "$ARCHIVE" > "$SANDBOX/tar-listing.txt"
    assert_file_contains "$SANDBOX/tar-listing.txt" " 0/0 " "tar entries should be owned by numeric 0/0"
    assert_file_not_contains "$SANDBOX/tar-listing.txt" "$TEST_USER" "tar metadata should not contain the username"
    if [ -n "$(find "$SANDBOX/out-normal" -name '.chell-diagnostic.*' -print)" ]; then
        fail "archive temp file should not be left behind"
    else
        ok
    fi

    # Generic redaction markers in uname output.
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<MAC>" "MAC should be redacted"
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<HOSTNAME>" "hostname should be redacted"
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<HOSTNAME> <HOSTNAME> <HOSTNAME>" "adjacent hostname repetitions in uname should all be redacted"
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<SERIAL>" "structured serial should be redacted"
fi
assert_no_staging_left "normal run should remove its staging dir"
assert_contains "generated successfully" "$(cat "$SANDBOX/normal.log")" "normal run should report success"

# ---------------------------------------------------------------------------
# 2. Forced redaction failure: fail closed (nonzero, no tarball, no staging)
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-fail"
set +e
run_sysreport "$SANDBOX/out-fail" "$FAIL_PATH" > "$SANDBOX/fail.log" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok; else fail "forced sed failure should exit nonzero"; fi
if [ -e "$SANDBOX/out-fail/chell-diagnostic-test.tar.gz" ]; then
    fail "tarball must not be created when redaction fails"
else
    ok
fi
if [ -n "$(find "$SANDBOX/out-fail" -type f -print)" ]; then
    fail "no archive files should be left when redaction fails"
else
    ok
fi
assert_file_contains "$SANDBOX/fail.log" "Redaction failed" "redaction failure should be reported"
assert_file_not_contains "$SANDBOX/fail.log" "generated successfully" "failed run must not claim success"
assert_no_staging_left "failed run should remove its staging dir"

# ---------------------------------------------------------------------------
# 3. Sed failing from the very first call (hostname rule setup): also closed
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-failall"
set +e
run_sysreport "$SANDBOX/out-failall" "$FAILALL_PATH" > "$SANDBOX/failall.log" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok; else fail "always-failing sed should exit nonzero"; fi
if [ -n "$(find "$SANDBOX/out-failall" -type f -print)" ]; then
    fail "no archive files should be created when sed always fails"
else
    ok
fi
assert_file_contains "$SANDBOX/failall.log" "without creating a diagnostic bundle" "early sed failure should be reported as fail-closed"
assert_no_staging_left "early-failure run should remove its staging dir"

# ---------------------------------------------------------------------------
# 4. hostname command failing: uname -n fallback keeps redaction working
#    (proc hostname file deliberately pointed at a nonexistent path so only
#    the uname -n fallback can supply the hostname)
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-hostfb" "$SANDBOX/extract-hostfb"
set +e
run_sysreport "$SANDBOX/out-hostfb" "$HOSTFB_PATH" "chell-diagnostic-test.tar.gz" "$SANDBOX/no-hostname-file" > "$SANDBOX/hostfb.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "hostname-fallback run should exit 0 (got $rc)"; fi
if [ -f "$SANDBOX/out-hostfb/chell-diagnostic-test.tar.gz" ]; then
    ok
    tar -xzf "$SANDBOX/out-hostfb/chell-diagnostic-test.tar.gz" -C "$SANDBOX/extract-hostfb"
    if grep -R -qF -- "$SENT_HOST" "$SANDBOX/extract-hostfb" 2> /dev/null; then
        fail "fallback hostname leaked into tarball"
    else
        ok
    fi
    assert_file_contains "$SANDBOX/extract-hostfb/system/uname.txt" "<HOSTNAME>" "fallback hostname should still be redacted"
else
    fail "hostname-fallback run should create the tarball"
fi
assert_no_staging_left "hostname-fallback run should remove its staging dir"

# ---------------------------------------------------------------------------
# 5. hostname + uname -n + proc hostname all unavailable: abort, no bundle
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-hostabort"
set +e
run_sysreport "$SANDBOX/out-hostabort" "$HOSTABORT_PATH" "chell-diagnostic-test.tar.gz" "$SANDBOX/no-hostname-file" > "$SANDBOX/hostabort.log" 2>&1
rc=$?
set -e
check_failed_run "hostname-unavailable run" "$SANDBOX/hostabort.log" "$SANDBOX/out-hostabort" "Cannot determine hostname"

# ---------------------------------------------------------------------------
# 6. find failures: no output, partial output, and find missing from PATH
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-findfail"
set +e
run_sysreport "$SANDBOX/out-findfail" "$FINDFAIL_PATH" > "$SANDBOX/findfail.log" 2>&1
rc=$?
set -e
check_failed_run "find-failure run" "$SANDBOX/findfail.log" "$SANDBOX/out-findfail" "Failed to enumerate"

mkdir -p "$SANDBOX/out-findpartial"
set +e
run_sysreport "$SANDBOX/out-findpartial" "$FINDPARTIAL_PATH" > "$SANDBOX/findpartial.log" 2>&1
rc=$?
set -e
check_failed_run "find-partial run" "$SANDBOX/findpartial.log" "$SANDBOX/out-findpartial" "Failed to enumerate"

mkdir -p "$SANDBOX/out-nofind"
set +e
run_sysreport "$SANDBOX/out-nofind" "$NOFIND_PATH" > "$SANDBOX/nofind.log" 2>&1
rc=$?
set -e
check_failed_run "find-missing run" "$SANDBOX/nofind.log" "$SANDBOX/out-nofind" "Failed to enumerate"

# ---------------------------------------------------------------------------
# 7. Archive name with a path separator is rejected (no traversal)
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-badname"
set +e
run_sysreport "$SANDBOX/out-badname" "$NORMAL_PATH" "evil/name.tar.gz" > "$SANDBOX/badname.log" 2>&1
rc=$?
set -e
check_failed_run "bad-archive-name run" "$SANDBOX/badname.log" "$SANDBOX/out-badname" "Invalid archive name"

# ---------------------------------------------------------------------------
# 8. find exiting 0 with malformed output must still fail closed:
#    empty list, newline-separated names, a single valid record (count
#    cross-check), and a final record missing its NUL terminator
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-findempty"
set +e
run_sysreport "$SANDBOX/out-findempty" "$FINDEMPTY_PATH" > "$SANDBOX/findempty.log" 2>&1
rc=$?
set -e
check_failed_run "find-empty-output run" "$SANDBOX/findempty.log" "$SANDBOX/out-findempty" "file list is empty"

mkdir -p "$SANDBOX/out-findnl"
set +e
run_sysreport "$SANDBOX/out-findnl" "$FINDNL_PATH" > "$SANDBOX/findnl.log" 2>&1
rc=$?
set -e
check_failed_run "find-newline-output run" "$SANDBOX/findnl.log" "$SANDBOX/out-findnl" "not NUL-terminated"

mkdir -p "$SANDBOX/out-findone"
set +e
run_sysreport "$SANDBOX/out-findone" "$FINDONE_PATH" > "$SANDBOX/findone.log" 2>&1
rc=$?
set -e
check_failed_run "find-single-record run" "$SANDBOX/findone.log" "$SANDBOX/out-findone" "count mismatch"

mkdir -p "$SANDBOX/out-findnonul"
set +e
run_sysreport "$SANDBOX/out-findnonul" "$FINDNONUL_PATH" > "$SANDBOX/findnonul.log" 2>&1
rc=$?
set -e
check_failed_run "find-missing-final-NUL run" "$SANDBOX/findnonul.log" "$SANDBOX/out-findnonul" "not NUL-terminated"

# Record pointing outside the staging dir: abort and leave the outside
# file byte-identical (it must not be redacted in place).
mkdir -p "$SANDBOX/out-findoutside"
printf 'SENTINEL OUTSIDE SECRET\n' > "$SANDBOX/out-findoutside/secret.txt"
cp "$SANDBOX/out-findoutside/secret.txt" "$SANDBOX/outside-secret.orig"
set +e
run_sysreport "$SANDBOX/out-findoutside" "$FINDOUTSIDE_PATH" > "$SANDBOX/findoutside.log" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok; else fail "find-outside-record run should exit nonzero"; fi
if [ -e "$SANDBOX/out-findoutside/chell-diagnostic-test.tar.gz" ]; then
    fail "find-outside-record run must not create a tarball"
else
    ok
fi
if cmp -s "$SANDBOX/out-findoutside/secret.txt" "$SANDBOX/outside-secret.orig"; then
    ok
else
    fail "outside file must remain byte-identical"
fi
assert_file_contains "$SANDBOX/findoutside.log" "outside the staging dir" "outside record should be reported"
assert_no_staging_left "find-outside-record run should remove its staging dir"

# ---------------------------------------------------------------------------
# 9. Plain-format wpctl (no tree glyphs): same minimization applies
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-plain" "$SANDBOX/extract-plain"
set +e
run_sysreport "$SANDBOX/out-plain" "$PLAIN_PATH" > "$SANDBOX/plain.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "plain-wpctl run should exit 0 (got $rc)"; fi
if [ -f "$SANDBOX/out-plain/chell-diagnostic-test.tar.gz" ]; then
    ok
    tar -xzf "$SANDBOX/out-plain/chell-diagnostic-test.tar.gz" -C "$SANDBOX/extract-plain"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Sinks:" "plain wpctl Sinks header should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Sources:" "plain wpctl Sources header should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Built-in Speakers (SSM4567)" "plain wpctl allowlisted sink should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "* 64." "plain wpctl default marker should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "[vol: 0.50]" "plain wpctl volume suffix should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Internal Digital Mic (DMIC)" "plain wpctl allowlisted source should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Dummy Output" "plain wpctl Dummy Output sink should be kept"
    assert_file_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "71. <DEVICE> [vol: 0.80]" "plain wpctl unknown Bluetooth sink should become <DEVICE>"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "$SENT_WPCTL_BT" "plain wpctl Bluetooth name should not ship"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "$SENT_WPCTL_ENDPOINT" "plain wpctl endpoint name should not ship"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "$SENT_WPCTL_STREAM" "plain wpctl stream title should not ship"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "$SENT_WPCTL_CLIENT" "plain wpctl client name should not ship"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "$SENT_WPCTL_VIDEO" "plain wpctl video device name should not ship"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Streams:" "plain wpctl Streams section should be dropped"
    assert_file_not_contains "$SANDBOX/extract-plain/audio/wpctl.txt" "Video" "plain wpctl Video section should be dropped"
else
    fail "plain-wpctl run should create the tarball"
fi
assert_no_staging_left "plain-wpctl run should remove its staging dir"

echo ""
echo "sysreport tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
