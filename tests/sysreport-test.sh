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
DIAGNOSTICS_DOC="$REPO_ROOT/audio/docs/diagnostics.md"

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
    local grc=0
    printf '%s' "$2" | grep -qF -- "$1" || grc=$?
    if [ "$grc" -eq 0 ]; then
        ok
    elif [ "$grc" -ge 2 ]; then
        fail "$3 (grep error rc=$grc: $1)"
    else
        fail "$3 (missing: $1)"
    fi
}
assert_not_contains() {
    local grc=0
    printf '%s' "$2" | grep -qF -- "$1" || grc=$?
    if [ "$grc" -eq 1 ]; then
        ok
    elif [ "$grc" -eq 0 ]; then
        fail "$3 (unexpected: $1)"
    else
        fail "$3 (grep error rc=$grc: $1)"
    fi
}
assert_file_contains() {
    local grc=0
    grep -qF -- "$2" "$1" 2> /dev/null || grc=$?
    if [ "$grc" -eq 0 ]; then
        ok
    elif [ "$grc" -ge 2 ]; then
        fail "$3 (grep error rc=$grc in $1: $2)"
    else
        fail "$3 (missing in $1: $2)"
    fi
}
assert_file_not_contains() {
    local grc=0
    if [ ! -f "$1" ]; then
        fail "$3 (file missing: $1)"
    else
        grep -qF -- "$2" "$1" 2> /dev/null || grc=$?
        if [ "$grc" -eq 1 ]; then
            ok
        elif [ "$grc" -eq 0 ]; then
            fail "$3 (unexpected in $1: $2)"
        else
            fail "$3 (grep error rc=$grc in $1: $2)"
        fi
    fi
}
assert_no_staging_left() {
    local leftover
    local frc=0
    leftover="$(find "$SANDBOX/tmpdir" -mindepth 1 -name 'chell-sysreport-*' -print 2> /dev/null)" || frc=$?
    if [ "$frc" -ne 0 ]; then
        fail "$1 (find error rc=$frc)"
    elif [ -n "$leftover" ]; then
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
SENT_WPCTL_RENAMED_HDMI="Alice HDMI Personal Headphones"
SENT_WPCTL_PAREN_TAIL="Headphones (NAU8825) Alice"
# Personal suffixes on otherwise-matching descriptions: canonical emission
# replaces the whole description, so these words must not ship.
SENT_WPCTL_PERSONAL_HP="SENTINELPERSONALHEADPHONE"
SENT_WPCTL_PERSONAL_HDMI="SENTINELPERSONALHDMI"
SENT_EMB_ROOT_HEAD="SENTINELEMBROOTHEAD111"
SENT_EMB_ROOT_TAIL="SENTINELEMBROOTTAIL222"
SENT_EMB_ROOTSQ_HEAD="SENTINELEMBROOTSQHEAD111"
SENT_EMB_ROOTSQ_TAIL="SENTINELEMBROOTSQTAIL222"
SENT_EMB_CRYPT_HEAD="SENTINELEMBCRYPHEAD111"
SENT_EMB_CRYPT_TAIL="SENTINELEMBCRYPTAIL222"
SENT_EMB_CRYPT_NAME="SENTINELEMBCRYPNAME333"
SENT_EMB_HOST_HEAD="SENTINELEMBHOSTHEAD111"
SENT_EMB_HOST_TAIL="SENTINELEMBHOSTTAIL222"
SENT_EMB_SER_HEAD="SENTINELEMSERHEAD111"
SENT_EMB_SER_TAIL="SENTINELEMSERTAIL222"
SENT_EMB_SERSQ_HEAD="SENTINELEMSERSQHEAD111"
SENT_EMB_SERSQ_TAIL="SENTINELEMSERSQTAIL222"
SENT_ARR_JSON_HEAD="SENTINELARRJSONHEAD111"
SENT_ARR_JSON_TAIL="SENTINELARRJSONTAIL222"
SENT_ARR_JSON_SECOND="SENTINELARRJSONSEC333"
SENT_BARE_SHORTALPHA="QZXVKP"
SENT_BARE_HYPHALPHA="QZ-XV-KP"
SENT_COLON_HEAD="SENTINELCOLONHEAD901"
SENT_COLON_TAIL="SENTINELCOLONTAIL902"
SENT_COLON2_HEAD="SENTINELCOLON2HEAD903"
SENT_COLON2_TAIL="SENTINELCOLON2TAIL904"
SENT_EQSPILL_HEAD="SENTINELEQSHEAD905"
SENT_EQSPILL_TAIL="SENTINELEQSTAIL906"
SENT_EQEOL_HEAD="SENTINELEQEOLHEAD907"
SENT_EQEOL_TAIL="SENTINELEQEOLTAIL908"
SENT_WHOLE_ROOT_HEAD="SENTINELWHOLEROOTHEAD909"
SENT_WHOLE_ROOT_TAIL="SENTINELWHOLEROOTTAIL910"
SENT_WHOLE_CRYPT_HEAD="SENTINELWHOLECRYPHEAD911"
SENT_WHOLE_CRYPT_TAIL="SENTINELWHOLECRYPTAIL912"
SENT_WHOLE_CRYPT_NAME="SENTINELWHOLECRYPNAME913"
SENT_WHOLE_SQ_HEAD="SENTINELWHOLESQHEAD914"
SENT_WHOLE_SQ_TAIL="SENTINELWHOLESQTAIL915"
SENT_WHOLE_UNTERM_HEAD="SENTINELWHOLEUNTHEAD916"
SENT_WHOLE_UNTERM_TAIL="SENTINELWHOLEUNTTAIL917"
SENT_WHOLE_COMP_HEAD="SENTINELWHOLECOMPHEAD918"
SENT_WHOLE_COMP_TAIL="SENTINELWHOLECOMPTAIL919"
SENT_WHOLE_COMP_HOSTHEAD="SENTINELWHOCOMHOSTHEAD920"
SENT_WHOLE_COMP_HOSTTAIL="SENTINELWHOCOMHOSTTAIL921"
SENT_WHOLE_UNTERM_SQ_HEAD="SENTINELWHOLEUNTSQHEAD922"
SENT_WHOLE_UNTERM_SQ_TAIL="SENTINELWHOLEUNTSQTAIL923"
SENT_BARE_LOWER="qwzxvia"
SENT_BARE_MIXED="AbCdEf"
SENT_BARE_UNDER="abc_def"
SENT_EQCOMMA_HEAD="SENTINELEQCOMMAHEAD924"
SENT_EQCOMMA_TAIL="SENTINELEQCOMTAIL925"
SENT_EQSEMI_HEAD="SENTINELEQSEMIHEAD926"
SENT_EQSEMI_TAIL="SENTINELEQSEMITAIL927"
# P2 quoted-argument-suffix regression sentinels: a contiguous non-whitespace
# suffix after a closing quote is part of the same argument and must vanish
# with the redacted device/hostname value, while benign whitespace-delimited
# args (quiet/ro) on the line survive.
SENT_SUF_CRYPT_UUID="A1B2C3D4-E5F6-4789-9ABC-DEF012345678"
SENT_SUF_CRYPT_NAME="SENTINELSUFCRYPNAME981"
SENT_SUF_ROOT_HEAD="SENTINELSUFROOTHEAD982"
SENT_SUF_ROOT_TAIL="SENTINELSUFROOTTAIL983"
SENT_SUF_ROOT_SUF="SENTINELSUFROOTSUF984"
SENT_SUF_WHOLE_HEAD="SENTINELSUFWHOLHEAD985"
SENT_SUF_WHOLE_TAIL="SENTINELSUFWHOLTAIL986"
SENT_SUF_WHOLE_SUF="SENTINELSUFWHOLSUF987"
SENT_SUF_HOST_WHOLE="SENTINELSUFHOSTWHOLE988"
SENT_SUF_HOST_WHOLESUF="SENTINELSUFHOSTWHOLESUF989"
SENT_SUF_HOST_HEAD="SENTINELSUFHOSTHEAD990"
SENT_SUF_HOST_TAIL="SENTINELSUFHOSTTAIL991"
SENT_SUF_HOST_SUF="SENTINELSUFHOSTSUF992"
SENT_SUF_DMESG_ROOT_HEAD="SENTINELSUFDMRHEAD993"
SENT_SUF_DMESG_ROOT_TAIL="SENTINELSUFDMRTAIL994"
SENT_SUF_DMESG_ROOT_SUF="SENTINELSUFDMRSUF995"
SENT_SUF_DMESG_LUKS_UUID="B2C3D4E5-F6A7-4890-8BCD-EF0123456789"
SENT_SUF_DMESG_LUKS_NAME="SENTINELSUFDMLUKSNAME996"
SENT_SUF_DMESG_HOST="SENTINELSUFDHOSTWHOLE997"
SENT_SUF_DMESG_HOSTSUF="SENTINELSUFDHOSTSUF998"
# P3 fidelity sentinels: apostrophe-in-value, tilde literal, iSerial
# whole-field, and comma-separated colon serial values.
SENT_APOST_HEAD="SENTINELAPOSTHEAD999"
SENT_APOST_TAIL="SENTINELAPOSTTAIL000"
SENT_HOST_APOST_HEAD="SENTINELHOSTAPOSTHEAD111"
SENT_HOST_APOST_TAIL="SENTINELHOSTAPOSTTAIL222"
SENT_TILDE_LITERAL="SENTINELTILDELITERAL333"
SENT_ISE_HEAD="SENTINELISEHEAD444"
SENT_ISE_TAIL="SENTINELISETAIL555"
SENT_COMMA_HEAD="SENTINELCOMMAHEAD666"
SENT_COMMA_TAIL="SENTINELCOMMATAIL777"
TEST_USER="$(id -un)"
BASH_BIN="$(command -v bash)"

mkdir -p "$SANDBOX/bin" "$SANDBOX/failbin" "$SANDBOX/failallbin" "$SANDBOX/dmi" \
    "$SANDBOX/bat0" "$SANDBOX/tmpdir" "$SANDBOX/wireplumber" \
    "$SANDBOX/hostfb1bin" "$SANDBOX/hostabortbin" "$SANDBOX/findfailbin" \
    "$SANDBOX/findpartialbin" "$SANDBOX/nofindbin" "$SANDBOX/findemptybin" \
    "$SANDBOX/findnlbin" "$SANDBOX/findonebin" "$SANDBOX/findnonulbin" \
    "$SANDBOX/findoutsidebin" "$SANDBOX/plainwpctlbin" \
    "$SANDBOX/plantbin" "$SANDBOX/findomithiddenbin" \
    "$SANDBOX/findancestorbin" "$SANDBOX/findreplacealiasbin" \
    "$SANDBOX/finddupextrabin" "$SANDBOX/finddupreplacebin" \
    "$SANDBOX/finddotaliasbin" "$SANDBOX/findtraversalbin" \
    "$SANDBOX/mvredactfailbin" "$SANDBOX/mvpublishfailbin" \
    "$SANDBOX/tarfailbin" "$SANDBOX/tarplantbin" "$SANDBOX/tarverifyfailbin" \
    "$SANDBOX/tarpostverifyfailbin" \
    "$SANDBOX/latesedbin" "$SANDBOX/hostishbin"

# --- Fixtures ----------------------------------------------------------------
for f in board_name product_name product_family sys_vendor board_vendor \
    bios_version bios_vendor bios_date modalias uevent; do
    printf 'fixture-%s\n' "$f" > "$SANDBOX/dmi/$f"
done
printf 'BOOT_IMAGE=/vmlinuz root=/dev/disk/by-id/usb-%s-part1 resume=UUID=%s cryptdevice=UUID=%s:%s hostname=%s ro /dev/disk/by-label/%s UUID=%s %s hwaddr=%s %s console=tty0 serial console quiet rd.luks.name=%s rd.lvm.lv=%s rd.md.uuid=%s:%s root=LABEL=%s\\ %s root=PARTLABEL="%s %s" cryptdevice=PARTLABEL="%s %s":%s hostname=prefix"%s %s" serial port ttyS0 "root=LABEL=%s %s" quiet "cryptdevice=UUID=%s:%s %s" ro\n' \
    "$SENT_CMD_BYID" "$SENT_HEX32" "$SENT_UUID" "$SENT_CMD_LUKS" "$SENT_CMD_HOST" \
    "$SENT_CMD_LABEL" "$SENT_VFAT_UUID" "$SENT_HEX32_BARE" "$SENT_MAC12" "$SENT_BARE12" \
    "$SENT_RD_LUKS" "$SENT_RD_LVM" "$SENT_RD_MD_HEAD" "$SENT_RD_MD_TAIL" \
    "$SENT_ESC_ROOT_HEAD" "$SENT_ESC_ROOT_TAIL" \
    "$SENT_EMB_ROOT_HEAD" "$SENT_EMB_ROOT_TAIL" \
    "$SENT_EMB_CRYPT_HEAD" "$SENT_EMB_CRYPT_TAIL" "$SENT_EMB_CRYPT_NAME" \
    "$SENT_EMB_HOST_HEAD" "$SENT_EMB_HOST_TAIL" \
    "$SENT_WHOLE_ROOT_HEAD" "$SENT_WHOLE_ROOT_TAIL" \
    "$SENT_WHOLE_CRYPT_HEAD" "$SENT_WHOLE_CRYPT_TAIL" "$SENT_WHOLE_CRYPT_NAME" \
    > "$SANDBOX/cmdline"
# P2 regression: quoted device/hostname arguments whose closing quote is
# followed immediately by a non-whitespace suffix (a single kernel argument).
printf 'cryptdevice="UUID=%s":%s quiet\nroot="PARTLABEL=%s %s%s" quiet\n"root=LABEL=%s %s%s" quiet\n"hostname=%s%s" ro quiet\nhostname="%s %s"%s quiet\n' \
    "$SENT_SUF_CRYPT_UUID" "$SENT_SUF_CRYPT_NAME" \
    "$SENT_SUF_ROOT_HEAD" "$SENT_SUF_ROOT_TAIL" "$SENT_SUF_ROOT_SUF" \
    "$SENT_SUF_WHOLE_HEAD" "$SENT_SUF_WHOLE_TAIL" "$SENT_SUF_WHOLE_SUF" \
    "$SENT_SUF_HOST_WHOLE" "$SENT_SUF_HOST_WHOLESUF" \
    "$SENT_SUF_HOST_HEAD" "$SENT_SUF_HOST_TAIL" "$SENT_SUF_HOST_SUF" \
    >> "$SANDBOX/cmdline"
# P3 apostrophe-in-value: a literal apostrophe inside one cmdline token is
# not shell quoting; the whole value must be masked while benign args survive.
printf 'root=LABEL=%s%s%s quiet loglevel=4\nhostname=%s%s%s quiet loglevel=4\n' \
    "$SENT_APOST_HEAD" "'" "$SENT_APOST_TAIL" \
    "$SENT_HOST_APOST_HEAD" "'" "$SENT_HOST_APOST_TAIL" \
    >> "$SANDBOX/cmdline"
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
# P3 iSerial whole-field: a multiword descriptor must be masked to EOL.
printf '%s\n' "    iSerial  3 $SENT_ISE_HEAD $SENT_ISE_TAIL"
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
printf '%s\n' "serial_number=prefix\"$SENT_EMB_SER_HEAD $SENT_EMB_SER_TAIL\" end"
printf '%s\n' "serial_number=prefix'$SENT_EMB_SERSQ_HEAD $SENT_EMB_SERSQ_TAIL' end"
printf '%s\n' "\"serial\": [\"$SENT_ARR_JSON_HEAD $SENT_ARR_JSON_TAIL\", \"$SENT_ARR_JSON_SECOND\"]"
printf '%s\n' "root='PARTLABEL=$SENT_EMB_ROOTSQ_HEAD $SENT_EMB_ROOTSQ_TAIL' ro"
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
printf '%s\n' "SERIAL $SENT_BARE_SHORTALPHA"
printf '%s\n' "Serial $SENT_BARE_HYPHALPHA end"
printf '%s\n' "serial connection established"
printf '%s\n' "SERIAL CONNECTION established"
printf '%s\n' "serial $SENT_BARE_LOWER"
printf '%s\n' "Serial $SENT_BARE_MIXED"
printf '%s\n' "serial $SENT_BARE_UNDER end"
printf '%s\n' "serial_number=$SENT_EQCOMMA_HEAD $SENT_EQCOMMA_TAIL, plainword984"
printf '%s\n' "serial_number=$SENT_EQSEMI_HEAD $SENT_EQSEMI_TAIL; plainword987"
printf '%s\n' "usb 1-1: SerialNumber: $SENT_COLON_HEAD $SENT_COLON_TAIL"
printf '%s\n' "SerialNumber: $SENT_COLON2_HEAD $SENT_COLON2_TAIL, other=keep"
printf '%s\n' "serial_number=$SENT_EQSPILL_HEAD $SENT_EQSPILL_TAIL other=keep"
printf '%s\n' "serial_number=$SENT_EQEOL_HEAD $SENT_EQEOL_TAIL"
printf '%s\n' "'root=LABEL=$SENT_WHOLE_SQ_HEAD $SENT_WHOLE_SQ_TAIL' quiet"
printf '%s\n' "\"root=LABEL=$SENT_WHOLE_UNTERM_HEAD $SENT_WHOLE_UNTERM_TAIL"
printf '%s\n' "'hostname=$SENT_WHOLE_UNTERM_SQ_HEAD $SENT_WHOLE_UNTERM_SQ_TAIL"
printf '%s\n' "\"root=LABEL=$SENT_WHOLE_COMP_HEAD $SENT_WHOLE_COMP_TAIL\" quiet hostname=\"$SENT_WHOLE_COMP_HOSTHEAD $SENT_WHOLE_COMP_HOSTTAIL\" end"
printf '%s\n' "root='PARTLABEL=$SENT_SUF_DMESG_ROOT_HEAD $SENT_SUF_DMESG_ROOT_TAIL'$SENT_SUF_DMESG_ROOT_SUF quiet"
printf '%s\n' "rd.luks.name=\"UUID=$SENT_SUF_DMESG_LUKS_UUID\":$SENT_SUF_DMESG_LUKS_NAME quiet"
printf '%s\n' "'hostname=$SENT_SUF_DMESG_HOST$SENT_SUF_DMESG_HOSTSUF' quiet"
# P3 tilde fidelity: literal ~port/~connection/~console in unrelated text
# must not be altered by the serial-phrase restore rule.
printf '%s\n' "$SENT_TILDE_LITERAL ~port ~connection ~console here"
# P3 comma-separated colon serial values: the bare ,TOKEN is part of the
# serial value (delimiter ambiguity), so both words must be masked.
printf '%s\n' "serial_number: $SENT_COMMA_HEAD,$SENT_COMMA_TAIL"
EOF
# wpctl stub: real tree-glyph layout. SENT_MAC is deliberately no longer
# routed through a wpctl Streams line: Streams are now dropped at
# collection instead of relying on generic MAC redaction, and MAC
# coverage remains via the uname/dmesg fixtures above.
cat > "$SANDBOX/bin/wpctl" << EOF
#!/bin/sh
printf '%s\n' "Audio" " ├─ Sinks:" " │  *   64. Built-in Speakers (SSM4567) [vol: 0.50]" " │      71. $SENT_WPCTL_BT [vol: 0.80]" " │      68. $SENT_WPCTL_COLON:" " │      69. UnknownVolDev [vol: $SENT_WPCTL_VOL]" " │      42. Dummy Output [vol: 1.00]" " │      67. Headphones (NAU8825) [vol: 0.65]" " │      66. HDMI Audio Output [vol: 0.30]" " │      77. $SENT_WPCTL_LIVING [vol: 0.40]" " │      78. $SENT_WPCTL_RENAMED_HDMI [vol: 0.45]" " │      79. $SENT_WPCTL_PAREN_TAIL [vol: 0.33]" " │      80. $SENT_WPCTL_PERSONAL_HP Headphones (NAU8825) [vol: 0.35]" " │      81. HDMI $SENT_WPCTL_PERSONAL_HDMI [vol: 0.36]" " │  " " ├─ Sources:" " │  *   61. Internal Mic (DMIC) [vol: 0.55]" " ├─ Sink endpoints:" " │      65. $SENT_WPCTL_ENDPOINT" " ├─ Source endpoints:" " │      66. $SENT_WPCTL_ENDPOINT" " ├─ Streams:" " │   90. $SENT_WPCTL_STREAM — Firefox / $SENT_WPCTL_CLIENT" " └─ Clients:" " │   12. $SENT_WPCTL_CLIENT" "Video" " ├─ Sources:" " │      70. $SENT_WPCTL_VIDEO"
EOF
# Plain-format wpctl stub (no tree glyphs) in an overlay bin dir, used by
# the section 9 mini-run so both wpctl layouts are exercised.
cat > "$SANDBOX/plainwpctlbin/wpctl" << EOF
#!/bin/sh
printf '%s\n' "Audio" " Sinks:" "  * 64. Built-in Speakers (SSM4567) [vol: 0.50]" "  71. $SENT_WPCTL_BT [vol: 0.80]" "  42. Dummy Output [vol: 1.00]" " Sources:" "  * 61. Internal Digital Mic (DMIC) [vol: 0.55]" " Sink endpoints:" "  65. $SENT_WPCTL_ENDPOINT" " Streams:" "  90. $SENT_WPCTL_STREAM — Firefox / $SENT_WPCTL_CLIENT" "Video" " Sources:" "  70. $SENT_WPCTL_VIDEO"
EOF
chmod +x "$SANDBOX/plainwpctlbin/wpctl"
# Hostname-prefix dmesg stub in an overlay bin dir (only dmesg overridden),
# used by the section 23 mini-run: a hostname that is only a prefix of a
# longer word must be preserved verbatim, while standalone/adjacent
# occurrences are masked. Deliberately NOT in the main dmesg stub above,
# whose whole-extract substring scan would false-fail on the preserved
# prefixed word.
cat > "$SANDBOX/hostishbin/dmesg" << EOF
#!/bin/sh
printf '%s\n' "prefix ${SENT_HOST}ish suffix"
printf '%s\n' "$SENT_HOST $SENT_HOST adjacent-pair"
printf '%s\n' "$SENT_HOST"
EOF
chmod +x "$SANDBOX/hostishbin/dmesg"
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
REAL_MV="$(command -v mv)"
REAL_TAR="$(command -v tar)"
REAL_FIND="$(command -v find)"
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

# Late-failing sed stub: delegate the first 3 redaction (-E) invocations to
# the real sed, then fail. The invocation count lives in $LATESED_COUNT_FILE
# (passed through run_sysreport); non-`-E` calls (the hostname-escape rule
# setup) always delegate, as with failbin above.
cat > "$SANDBOX/latesedbin/sed" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "-E" ]; then
    late_count=0
    if [ -n "${LATESED_COUNT_FILE:-}" ] && [ -f "$LATESED_COUNT_FILE" ]; then
        late_count="$(cat "$LATESED_COUNT_FILE")"
    fi
    late_count=$((late_count + 1))
    if [ -n "${LATESED_COUNT_FILE:-}" ]; then
        printf '%s\n' "$late_count" > "$LATESED_COUNT_FILE"
    fi
    if [ "$late_count" -gt 3 ]; then
        echo "stub sed: forced late redaction failure" >&2
        exit 1
    fi
fi
exec "${REAL_SED:-/usr/bin/sed}" "$@"
EOF
chmod +x "$SANDBOX/latesedbin/sed"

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

# Planting lspci stub: its stdout is redirected to the staging lspci.txt,
# so fd 9 (a dup of stdout taken before any other redirection) names that
# file and lets the stub plant entries inside the staging tree. The plant
# is selected by $PLANT_MODE/$PLANT_VICTIM, passed through run_sysreport.
cat > "$SANDBOX/plantbin/lspci" << 'EOF'
#!/bin/sh
exec 9>&1
plant_target="$(readlink /proc/self/fd/9)"
plant_dir="$(dirname -- "$plant_target")"
plant_stage="$(dirname -- "$plant_dir")"
case "${PLANT_MODE:-}" in
    symlink-leaf)
        ln -s "${PLANT_VICTIM:-}" "$plant_stage/hardware/evil-link"
        ;;
    fifo)
        mkfifo "$plant_stage/hardware/evil-fifo"
        ;;
    hidden)
        printf '%s\n' "SENTINELHIDDENPLANTSECRET" > "$plant_stage/hardware/.hidden-plant"
        ;;
    ancestor)
        ln -s "${PLANT_VICTIM:-}" "$plant_stage/hardware/linkdir"
        ;;
    hardlink)
        ln -- "${PLANT_VICTIM:-}" "$plant_stage/hardware/hl.txt"
        ;;
    newline-hidden)
        # Directory name contains a literal newline (quoted string below
        # spans two lines); the dotfile inside it must still be rejected.
        nl_dir="$plant_stage/hardware/ok
dir"
        mkdir -p "$nl_dir"
        printf '%s\n' "SENTINELNEWLINESHIDDEN" > "$nl_dir/.hidden-plant-nl"
        ;;
    newline-file)
        # Regular file whose basename contains a literal newline.
        printf '%s\n' "benign newline file content" > "$plant_stage/hardware/a
b.txt"
        ;;
esac
printf '%s\n' "00:02.0 VGA compatible controller: Intel Corporation"
EOF
chmod +x "$SANDBOX/plantbin/lspci"

# find stubs wrapping the real find: omit dot-paths, append or substitute
# symlink-ancestor/duplicate/./-alias/traversal records.
cat > "$SANDBOX/findomithiddenbin/find" << 'EOF'
#!/usr/bin/env bash
set -o pipefail
"${REAL_FIND:-/usr/bin/find}" "$@" | while IFS= read -r -d '' rec; do
    rel="${rec#"$1"/}"
    case "$rel" in
        .* | */.*) ;;
        *) printf '%s\0' "$rec" ;;
    esac
done
EOF
cat > "$SANDBOX/findancestorbin/find" << 'EOF'
#!/bin/sh
"${REAL_FIND:-/usr/bin/find}" "$@"
printf '%s\0' "$1/hardware/linkdir/secret.txt"
EOF
cat > "$SANDBOX/findreplacealiasbin/find" << 'EOF'
#!/usr/bin/env bash
set -o pipefail
"${REAL_FIND:-/usr/bin/find}" "$@" | while IFS= read -r -d '' rec; do
    case "$rec" in
        */hardware/lspci.txt)
            printf '%s\0' "$1/hardware/linkdir/secret.txt"
            ;;
        *)
            printf '%s\0' "$rec"
            ;;
    esac
done
EOF
cat > "$SANDBOX/finddupextrabin/find" << 'EOF'
#!/bin/sh
"${REAL_FIND:-/usr/bin/find}" "$@"
printf '%s\0' "$1/hardware/lspci.txt"
EOF
cat > "$SANDBOX/finddupreplacebin/find" << 'EOF'
#!/usr/bin/env bash
set -o pipefail
"${REAL_FIND:-/usr/bin/find}" "$@" | while IFS= read -r -d '' rec; do
    case "$rec" in
        */hardware/lsusb.txt)
            printf '%s\0' "$1/hardware/lspci.txt"
            ;;
        *)
            printf '%s\0' "$rec"
            ;;
    esac
done
EOF
cat > "$SANDBOX/finddotaliasbin/find" << 'EOF'
#!/bin/sh
"${REAL_FIND:-/usr/bin/find}" "$@"
printf '%s\0' "$1/hardware/./lspci.txt"
EOF
cat > "$SANDBOX/findtraversalbin/find" << 'EOF'
#!/bin/sh
"${REAL_FIND:-/usr/bin/find}" "$@"
printf '%s\0' "$1/../secret.txt"
EOF
chmod +x "$SANDBOX/findomithiddenbin/find" "$SANDBOX/findancestorbin/find" \
    "$SANDBOX/findreplacealiasbin/find" "$SANDBOX/finddupextrabin/find" \
    "$SANDBOX/finddupreplacebin/find" "$SANDBOX/finddotaliasbin/find" \
    "$SANDBOX/findtraversalbin/find"

# mv stubs: fail only redaction renames (src containing .redact.) or only
# the publish rename (src being the .chell-diagnostic. temp), else delegate
# to the real mv.
cat > "$SANDBOX/mvredactfailbin/mv" << 'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        *.redact.*)
            echo "stub mv: forced redaction rename failure" >&2
            exit 1
            ;;
    esac
done
exec "${REAL_MV:-/usr/bin/mv}" "$@"
EOF
cat > "$SANDBOX/mvpublishfailbin/mv" << 'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        *".chell-diagnostic."*)
            echo "stub mv: forced publish rename failure" >&2
            exit 1
            ;;
    esac
done
exec "${REAL_MV:-/usr/bin/mv}" "$@"
EOF
chmod +x "$SANDBOX/mvredactfailbin/mv" "$SANDBOX/mvpublishfailbin/mv"

# tar stubs: one writes a partial file to the -czf target then fails; one
# plants a file into the -C dir (after validation) then delegates; one
# delegates creation but fails the -tzf verification listing.
cat > "$SANDBOX/tarfailbin/tar" << 'EOF'
#!/usr/bin/env bash
prev=""
for arg in "$@"; do
    if [ "$prev" = "-czf" ]; then
        printf 'partial archive from failed tar\n' > "$arg"
        echo "stub tar: forced failure" >&2
        exit 1
    fi
    prev="$arg"
done
exec "${REAL_TAR:-/usr/bin/tar}" "$@"
EOF
cat > "$SANDBOX/tarplantbin/tar" << 'EOF'
#!/usr/bin/env bash
prev=""
for arg in "$@"; do
    if [ "$prev" = "-C" ]; then
        printf '%s\n' "SENTINELPLANTEDAFTERVALIDATION" > "$arg/planted-after-validation.txt"
        break
    fi
    prev="$arg"
done
exec "${REAL_TAR:-/usr/bin/tar}" "$@"
EOF
# tar stub whose verification listing (-tzf) fails, to exercise the
# post-publish verification cleanup; creation (-czf) delegates normally.
cat > "$SANDBOX/tarverifyfailbin/tar" << 'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        -tzf)
            echo "stub tar: forced verification listing failure" >&2
            exit 1
            ;;
    esac
done
exec "${REAL_TAR:-/usr/bin/tar}" "$@"
EOF
# Counting tar stub for section 19c: delegates creation (-czf) and the
# first verification listing (-tzf, the pre-publish check) to the real
# tar, counting -tzf invocations in a counter file baked with this
# sandbox's path, and fails the 2nd and later listings (the post-publish
# check). The harness's own tar calls use the ambient PATH, not this stub
# PATH, so the counter only sees sysreport's own listings.
cat > "$SANDBOX/tarpostverifyfailbin/tar" << EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in
        -tzf)
            post_count=0
            if [ -f "$SANDBOX/tarpostverify-count" ]; then
                post_count="\$(cat "$SANDBOX/tarpostverify-count")"
            fi
            post_count=\$((post_count + 1))
            printf '%s\n' "\$post_count" > "$SANDBOX/tarpostverify-count"
            if [ "\$post_count" -gt 1 ]; then
                echo "stub tar: forced post-publish verification listing failure" >&2
                exit 1
            fi
            ;;
    esac
done
exec "\${REAL_TAR:-/usr/bin/tar}" "\$@"
EOF
chmod +x "$SANDBOX/tarfailbin/tar" "$SANDBOX/tarplantbin/tar" "$SANDBOX/tarverifyfailbin/tar" "$SANDBOX/tarpostverifyfailbin/tar"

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
HOSTISH_PATH="$SANDBOX/hostishbin:$SANDBOX/bin:$PATH"
FAIL_PATH="$SANDBOX/failbin:$SANDBOX/bin:$PATH"
FAILALL_PATH="$SANDBOX/failallbin:$SANDBOX/bin:$PATH"
LATESED_PATH="$SANDBOX/latesedbin:$SANDBOX/bin:$PATH"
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
PLANT_PATH="$SANDBOX/plantbin:$SANDBOX/bin:$PATH"
PLANT_OMITHIDDEN_PATH="$SANDBOX/findomithiddenbin:$SANDBOX/plantbin:$SANDBOX/bin:$PATH"
ANCESTOR_EXTRA_PATH="$SANDBOX/findancestorbin:$SANDBOX/plantbin:$SANDBOX/bin:$PATH"
ANCESTOR_REPLACE_PATH="$SANDBOX/findreplacealiasbin:$SANDBOX/plantbin:$SANDBOX/bin:$PATH"
FIND_DUPEXTRA_PATH="$SANDBOX/finddupextrabin:$SANDBOX/bin:$PATH"
FIND_DUPREPLACE_PATH="$SANDBOX/finddupreplacebin:$SANDBOX/bin:$PATH"
FIND_DOTALIAS_PATH="$SANDBOX/finddotaliasbin:$SANDBOX/bin:$PATH"
FIND_TRAVERSAL_PATH="$SANDBOX/findtraversalbin:$SANDBOX/bin:$PATH"
MV_REDACTFAIL_PATH="$SANDBOX/mvredactfailbin:$SANDBOX/bin:$PATH"
MV_PUBLISHFAIL_PATH="$SANDBOX/mvpublishfailbin:$SANDBOX/bin:$PATH"
TAR_FAIL_PATH="$SANDBOX/tarfailbin:$SANDBOX/bin:$PATH"
TAR_PLANT_PATH="$SANDBOX/tarplantbin:$SANDBOX/bin:$PATH"
TAR_VERIFYFAIL_PATH="$SANDBOX/tarverifyfailbin:$SANDBOX/bin:$PATH"
TAR_POSTVERIFYFAIL_PATH="$SANDBOX/tarpostverifyfailbin:$SANDBOX/bin:$PATH"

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
        REAL_MV="$REAL_MV" \
        REAL_TAR="$REAL_TAR" \
        REAL_FIND="$REAL_FIND" \
        PLANT_MODE="${PLANT_MODE:-}" \
        PLANT_VICTIM="${PLANT_VICTIM:-}" \
        LATESED_COUNT_FILE="$SANDBOX/latesed-count" \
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
        hardware/dmi_product hardware/dmi_family hardware/dmi_vendor \
        hardware/dmi_board_vendor hardware/bios_version hardware/bios_vendor \
        hardware/bios_date hardware/dmi_modalias hardware/dmi_uevent \
        system/cmdline.txt system/uname.txt system/os-release.txt \
        system/mem_sleep.txt system/dmesg_warnings.txt \
        audio/aplay.txt audio/arecord.txt audio/wpctl.txt \
        audio/pw-dump.txt audio/cards.txt ec/battery.txt \
        audio/amixer-c0.txt audio/amixer-c2.txt audio/amixer-c3.txt \
        audio/amixer-c4.txt audio/alsaucm-hw0.txt audio/alsaucm-hw2.txt \
        audio/alsaucm-hw3.txt audio/alsaucm-hw4.txt \
        ec/dev_nodes.txt audio/wireplumber-confs.txt; do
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
        "$SENT_WPCTL_COLON" "$SENT_WPCTL_VOL" \
        "$SENT_WPCTL_RENAMED_HDMI" "$SENT_WPCTL_PAREN_TAIL" \
        "$SENT_WPCTL_PERSONAL_HP" "$SENT_WPCTL_PERSONAL_HDMI" \
        "$SENT_EMB_ROOT_HEAD" "$SENT_EMB_ROOT_TAIL" \
        "$SENT_EMB_ROOTSQ_HEAD" "$SENT_EMB_ROOTSQ_TAIL" \
        "$SENT_EMB_CRYPT_HEAD" "$SENT_EMB_CRYPT_TAIL" "$SENT_EMB_CRYPT_NAME" \
        "$SENT_EMB_HOST_HEAD" "$SENT_EMB_HOST_TAIL" \
        "$SENT_EMB_SER_HEAD" "$SENT_EMB_SER_TAIL" \
        "$SENT_EMB_SERSQ_HEAD" "$SENT_EMB_SERSQ_TAIL" \
        "$SENT_ARR_JSON_HEAD" "$SENT_ARR_JSON_TAIL" "$SENT_ARR_JSON_SECOND" \
        "$SENT_BARE_SHORTALPHA" "$SENT_BARE_HYPHALPHA" \
        "$SENT_COLON_HEAD" "$SENT_COLON_TAIL" \
        "$SENT_COLON2_HEAD" "$SENT_COLON2_TAIL" \
        "$SENT_EQSPILL_HEAD" "$SENT_EQSPILL_TAIL" \
        "$SENT_EQEOL_HEAD" "$SENT_EQEOL_TAIL" \
        "$SENT_WHOLE_ROOT_HEAD" "$SENT_WHOLE_ROOT_TAIL" \
        "$SENT_WHOLE_CRYPT_HEAD" "$SENT_WHOLE_CRYPT_TAIL" "$SENT_WHOLE_CRYPT_NAME" \
        "$SENT_WHOLE_SQ_HEAD" "$SENT_WHOLE_SQ_TAIL" \
        "$SENT_WHOLE_UNTERM_HEAD" "$SENT_WHOLE_UNTERM_TAIL" \
        "$SENT_WHOLE_COMP_HEAD" "$SENT_WHOLE_COMP_TAIL" \
        "$SENT_WHOLE_COMP_HOSTHEAD" "$SENT_WHOLE_COMP_HOSTTAIL" \
        "$SENT_WHOLE_UNTERM_SQ_HEAD" "$SENT_WHOLE_UNTERM_SQ_TAIL" \
        "$SENT_BARE_LOWER" "$SENT_BARE_MIXED" "$SENT_BARE_UNDER" \
        "$SENT_EQCOMMA_HEAD" "$SENT_EQCOMMA_TAIL" \
        "$SENT_EQSEMI_HEAD" "$SENT_EQSEMI_TAIL" \
        "$SENT_SUF_CRYPT_UUID" "$SENT_SUF_CRYPT_NAME" \
        "$SENT_SUF_ROOT_HEAD" "$SENT_SUF_ROOT_TAIL" "$SENT_SUF_ROOT_SUF" \
        "$SENT_SUF_WHOLE_HEAD" "$SENT_SUF_WHOLE_TAIL" "$SENT_SUF_WHOLE_SUF" \
        "$SENT_SUF_HOST_WHOLE" "$SENT_SUF_HOST_WHOLESUF" \
        "$SENT_SUF_HOST_HEAD" "$SENT_SUF_HOST_TAIL" "$SENT_SUF_HOST_SUF" \
        "$SENT_SUF_DMESG_ROOT_HEAD" "$SENT_SUF_DMESG_ROOT_TAIL" \
        "$SENT_SUF_DMESG_ROOT_SUF" "$SENT_SUF_DMESG_LUKS_UUID" \
        "$SENT_SUF_DMESG_LUKS_NAME" "$SENT_SUF_DMESG_HOST" \
        "$SENT_SUF_DMESG_HOSTSUF" \
        "$SENT_APOST_HEAD" "$SENT_APOST_TAIL" \
        "$SENT_HOST_APOST_HEAD" "$SENT_HOST_APOST_TAIL" \
        "$SENT_ISE_HEAD" "$SENT_ISE_TAIL" \
        "$SENT_COMMA_HEAD" "$SENT_COMMA_TAIL"; do
        sentinel_grc=0
        grep -R -a -qF -- "$secret" "$SANDBOX/extract" 2> /dev/null || sentinel_grc=$?
        if [ "$sentinel_grc" -eq 1 ]; then
            ok
        elif [ "$sentinel_grc" -eq 0 ]; then
            fail "sentinel secret leaked into tarball: $secret"
        else
            fail "grep error during sentinel scan (rc=$sentinel_grc): $secret"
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
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number=<SERIAL>" "embedded-quote serial value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" '"serial": <SERIAL>' "JSON-array serial value should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "Serial <SERIAL>" "bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "SeRiAl <SERIAL>" "mixed-case bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number=\"<SERIAL>\"" "double-quoted serial should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number='<SERIAL>'" "single-quoted serial should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" '"serial": "<SERIAL>"' "JSON serial should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "root=\"<DEVICE>\"" "quoted root= value in dmesg should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "hostname=\"<HOSTNAME>\"" "quoted hostname= value in dmesg should be redacted wholesale"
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
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" '"root=<DEVICE>" quiet' "whole-argument double-quoted root= in cmdline should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/cmdline.txt" '"cryptdevice=<DEVICE>" ro' "whole-argument double-quoted cryptdevice= in cmdline should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "'root=<DEVICE>' quiet" "whole-argument single-quoted root= in dmesg should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" 'hostname="<HOSTNAME>" end' "whole-argument composite hostname= in dmesg should be redacted wholesale"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "usb 1-1: SerialNumber: <SERIAL>" "unquoted multiword colon serial descriptor should be redacted to end of line"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "SerialNumber: <SERIAL>, other=keep" "colon serial descriptor should stop at comma and preserve the next field"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number=<SERIAL> other=keep" "equals serial value should spill to the next key= and preserve it"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "SERIAL <SERIAL>" "short all-caps bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "Serial <SERIAL> end" "hyphenated alphabetic bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial connection established" "benign 'serial connection' phrase should be preserved"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "SERIAL CONNECTION established" "uppercase benign 'SERIAL CONNECTION' phrase should be preserved"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial <SERIAL>" "lowercase alphabetic bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial <SERIAL> end" "underscore bare serial value should be redacted"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number=<SERIAL>, plainword984" "equals serial value should stop at comma and preserve the following plainword"
    assert_file_contains "$SANDBOX/extract/system/dmesg_warnings.txt" "serial_number=<SERIAL>; plainword987" "equals serial value should stop at semicolon and preserve the following plainword"
    if grep -qxF -- 'Serial <SERIAL>' "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "mixed-case alphabetic bare serial value should be redacted"; fi
    if grep -qxF -- '"root=<DEVICE>' "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "unterminated whole-argument double-quoted root= in dmesg should be redacted to end of line"; fi
    if grep -qxF -- "'hostname=<HOSTNAME>" "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "unterminated whole-argument single-quoted hostname= in dmesg should be redacted to end of line"; fi
    if grep -qxF -- 'serial_number=<SERIAL>' "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "equals serial value at end of line should be redacted to end of line"; fi

    # P3 fidelity: apostrophe inside a cmdline token is not shell quoting;
    # restore scope leaves literal ~phrases alone; iSerial masks the full
    # descriptor; comma-separated colon serial values are masked wholesale.
    if grep -qxF -- 'root=<DEVICE> quiet loglevel=4' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "apostrophe-in-value root= should mask value and preserve following args"; fi
    if grep -qxF -- 'hostname=<HOSTNAME> quiet loglevel=4' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "apostrophe-in-value hostname= should mask value and preserve following args"; fi
    if grep -qxF -- "$SENT_TILDE_LITERAL ~port ~connection ~console here" "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "literal ~phrases in unrelated text should be preserved"; fi
    if grep -qxF -- "    iSerial  3 <SERIAL>" "$SANDBOX/extract/hardware/lsusb.txt"; then ok; else fail "multiword iSerial descriptor should be masked to end of line"; fi
    if grep -qxF -- 'serial_number: <SERIAL>' "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "comma-separated colon serial value should be masked wholesale"; fi

    # P2 quoted-argument-suffix: the entire selected argument is masked,
    # including a contiguous suffix after the closing quote; benign
    # whitespace-delimited args (ro/quiet) on the same line survive.
    if grep -qxF -- 'cryptdevice="<DEVICE>" quiet' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "quoted cryptdevice UUID with :name suffix should be fully redacted in cmdline"; fi
    if grep -qxF -- 'root="<DEVICE>" quiet' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "at-start quoted root with contiguous suffix should be fully redacted in cmdline"; fi
    if grep -qxF -- '"root=<DEVICE>" quiet' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "whole-arg quoted root with contiguous suffix should be fully redacted in cmdline"; fi
    if grep -qxF -- '"hostname=<HOSTNAME>" ro quiet' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "whole-arg quoted hostname with suffix should be fully redacted, benign ro/quiet preserved"; fi
    if grep -qxF -- 'hostname="<HOSTNAME>" quiet' "$SANDBOX/extract/system/cmdline.txt"; then ok; else fail "at-start quoted hostname with suffix should be fully redacted in cmdline"; fi
    if grep -qxF -- "root='<DEVICE>' quiet" "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "single-quoted at-start root with suffix should be fully redacted in dmesg"; fi
    if grep -qxF -- 'rd.luks.name="<DEVICE>" quiet' "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "quoted rd.luks.name with :name suffix should be fully redacted in dmesg"; fi
    if grep -qxF -- "'hostname=<HOSTNAME>' quiet" "$SANDBOX/extract/system/dmesg_warnings.txt"; then ok; else fail "whole-arg single-quoted hostname with suffix should be fully redacted in dmesg"; fi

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
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "78. <DEVICE> [vol: 0.45]" "wpctl renamed HDMI-containing sink should become <DEVICE>"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "79. <DEVICE> [vol: 0.33]" "wpctl sink with paren chip token not at end should become <DEVICE>"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "80. Headphones (NAU8825) [vol: 0.35]" "wpctl personal-suffix headphones should emit canonical label"
    assert_file_contains "$SANDBOX/extract/audio/wpctl.txt" "81. HDMI Audio Output [vol: 0.36]" "wpctl personal-suffix HDMI sink should emit canonical label"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_BT" "wpctl Bluetooth name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_LIVING" "wpctl living-room speaker name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_RENAMED_HDMI" "wpctl renamed HDMI-containing sink name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_PAREN_TAIL" "wpctl paren-chip-token-tail sink name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_ENDPOINT" "wpctl endpoint name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_STREAM" "wpctl stream title should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_CLIENT" "wpctl client name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "$SENT_WPCTL_VIDEO" "wpctl video device name should not ship"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "Streams:" "wpctl Streams section should be dropped"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "Sink endpoints:" "wpctl Sink endpoints section should be dropped"
    assert_file_not_contains "$SANDBOX/extract/audio/wpctl.txt" "Video" "wpctl Video section should be dropped"

    # Tar metadata must not leak the collecting username (every entry
    # stored as 0/0), and no mktemp archive temp file may be left behind.
    tar -tvf "$ARCHIVE" > "$SANDBOX/tar-listing.txt"
    if awk 'NF<2 || $2!="0/0" {bad++} END {exit !(NR>0 && bad==0)}' "$SANDBOX/tar-listing.txt"; then
        ok
    else
        fail "tar entries should all be owned by numeric 0/0"
    fi
    tar_listing_lines="$(wc -l < "$SANDBOX/tar-listing.txt")"
    tar_listing_lines="${tar_listing_lines//[[:space:]]/}"
    tar_member_lines="$(tar -tzf "$ARCHIVE" | wc -l)"
    tar_member_lines="${tar_member_lines//[[:space:]]/}"
    if [ "$tar_listing_lines" = "$tar_member_lines" ]; then
        ok
    else
        fail "tar listing line count should equal member count ($tar_listing_lines vs $tar_member_lines)"
    fi
    assert_file_not_contains "$SANDBOX/tar-listing.txt" "$TEST_USER" "tar metadata should not contain the username"
    if [ -n "$(find "$SANDBOX/out-normal" -name '.chell-diagnostic.*' -print)" ]; then
        fail "archive temp file should not be left behind"
    else
        ok
    fi
    if [ "$(stat -c '%a' "$ARCHIVE")" = "600" ]; then
        ok
    else
        fail "normal run archive mode should be 600 (got $(stat -c '%a' "$ARCHIVE"))"
    fi

    # Generic redaction markers in uname output.
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<MAC>" "MAC should be redacted"
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<HOSTNAME>" "hostname should be redacted"
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<HOSTNAME> <HOSTNAME> <HOSTNAME>" "adjacent hostname repetitions in uname should all be redacted"
    assert_file_contains "$SANDBOX/extract/system/uname.txt" "<SERIAL>" "structured serial should be redacted"
fi
assert_no_staging_left "normal run should remove its staging dir"
assert_contains "generated successfully" "$(cat "$SANDBOX/normal.log")" "normal run should report success"
assert_file_contains "$SANDBOX/normal.log" "$SANDBOX/out-normal/chell-diagnostic-test.tar.gz" "success line should print exact archive path"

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
    hostfb_grc=0
    grep -R -a -qF -- "$SENT_HOST" "$SANDBOX/extract-hostfb" 2> /dev/null || hostfb_grc=$?
    if [ "$hostfb_grc" -eq 1 ]; then
        ok
    elif [ "$hostfb_grc" -eq 0 ]; then
        fail "fallback hostname leaked into tarball"
    else
        fail "grep error during sentinel scan (rc=$hostfb_grc): fallback hostname scan"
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
#    empty list, newline-separated names, a single valid record (set
#    cross-check against the full-tree scan), and a final record missing
#    its NUL terminator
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
check_failed_run "find-single-record run" "$SANDBOX/findone.log" "$SANDBOX/out-findone" "Staging contents do not match the validated file list"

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

# ---------------------------------------------------------------------------
# 10. Archive destination handling: a directory (or symlink to one) is
#     rejected before any temp file is made; any other pre-existing dest
#     (regular file, symlink-to-file, dangling symlink, fifo) is replaced
#     itself (mv -T) by a regular mode-0600 archive.
# ---------------------------------------------------------------------------
assert_archive_regular_600() {
    local label="$1"
    local dest="$2"
    if [ -f "$dest" ] && [ ! -L "$dest" ]; then ok; else fail "$label dest should be a regular file"; fi
    if [ -f "$dest" ] && [ "$(stat -c '%a' "$dest")" = "600" ]; then ok; else fail "$label dest mode should be 600"; fi
    if [ -f "$dest" ] && tar -tzf "$dest" > /dev/null 2>&1; then ok; else fail "$label dest should be a valid tarball"; fi
}

mkdir -p "$SANDBOX/out-destdir/chell-diagnostic-test.tar.gz"
set +e
run_sysreport "$SANDBOX/out-destdir" "$NORMAL_PATH" > "$SANDBOX/destdir.log" 2>&1
rc=$?
set -e
check_failed_run "dest-is-directory run" "$SANDBOX/destdir.log" "$SANDBOX/out-destdir" "is a directory"
assert_file_not_contains "$SANDBOX/destdir.log" "generated successfully" "dest-is-directory run must not claim success"
if [ -d "$SANDBOX/out-destdir/chell-diagnostic-test.tar.gz" ] && [ -z "$(find "$SANDBOX/out-destdir/chell-diagnostic-test.tar.gz" -mindepth 1 -print)" ]; then
    ok
else
    fail "dest-is-directory victim dir should remain an empty dir"
fi
if [ -z "$(find "$SANDBOX/out-destdir" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "dest-is-directory run left archive temp files"; fi

mkdir -p "$SANDBOX/out-destlinkdir" "$SANDBOX/destlinkdir-victim"
ln -s "$SANDBOX/destlinkdir-victim" "$SANDBOX/out-destlinkdir/chell-diagnostic-test.tar.gz"
set +e
run_sysreport "$SANDBOX/out-destlinkdir" "$NORMAL_PATH" > "$SANDBOX/destlinkdir.log" 2>&1
rc=$?
set -e
check_failed_run "dest-is-symlink-to-dir run" "$SANDBOX/destlinkdir.log" "$SANDBOX/out-destlinkdir" "is a directory"
assert_file_not_contains "$SANDBOX/destlinkdir.log" "generated successfully" "dest-symlink-to-dir run must not claim success"
if [ -L "$SANDBOX/out-destlinkdir/chell-diagnostic-test.tar.gz" ] && [ -d "$SANDBOX/out-destlinkdir/chell-diagnostic-test.tar.gz" ]; then
    ok
else
    fail "dest-symlink-to-dir dest should remain a symlink to the dir"
fi
if [ -z "$(find "$SANDBOX/destlinkdir-victim" -mindepth 1 -print)" ]; then ok; else fail "dest-symlink-to-dir victim dir should stay empty (no buried archive)"; fi
if [ -z "$(find "$SANDBOX/out-destlinkdir" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "dest-symlink-to-dir run left archive temp files"; fi

mkdir -p "$SANDBOX/out-destlinkfile"
printf 'link target must stay byte-identical\n' > "$SANDBOX/dest-link-target.txt"
cp "$SANDBOX/dest-link-target.txt" "$SANDBOX/dest-link-target.orig"
ln -s "$SANDBOX/dest-link-target.txt" "$SANDBOX/out-destlinkfile/chell-diagnostic-test.tar.gz"
set +e
run_sysreport "$SANDBOX/out-destlinkfile" "$NORMAL_PATH" > "$SANDBOX/destlinkfile.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "dest-symlink-to-file run should exit 0 (got $rc)"; fi
assert_archive_regular_600 "dest-symlink-to-file" "$SANDBOX/out-destlinkfile/chell-diagnostic-test.tar.gz"
if cmp -s "$SANDBOX/dest-link-target.txt" "$SANDBOX/dest-link-target.orig"; then ok; else fail "dest-symlink-to-file target must stay byte-identical"; fi
assert_no_staging_left "dest-symlink-to-file run should remove its staging dir"

mkdir -p "$SANDBOX/out-destdangling"
ln -s "$SANDBOX/no-such-dest-target" "$SANDBOX/out-destdangling/chell-diagnostic-test.tar.gz"
set +e
run_sysreport "$SANDBOX/out-destdangling" "$NORMAL_PATH" > "$SANDBOX/destdangling.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "dest-dangling-symlink run should exit 0 (got $rc)"; fi
assert_archive_regular_600 "dest-dangling-symlink" "$SANDBOX/out-destdangling/chell-diagnostic-test.tar.gz"
assert_no_staging_left "dest-dangling-symlink run should remove its staging dir"

mkdir -p "$SANDBOX/out-destfifo"
mkfifo "$SANDBOX/out-destfifo/chell-diagnostic-test.tar.gz"
set +e
run_sysreport "$SANDBOX/out-destfifo" "$NORMAL_PATH" > "$SANDBOX/destfifo.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "dest-fifo run should exit 0 (got $rc)"; fi
assert_archive_regular_600 "dest-fifo" "$SANDBOX/out-destfifo/chell-diagnostic-test.tar.gz"
assert_no_staging_left "dest-fifo run should remove its staging dir"

mkdir -p "$SANDBOX/out-destfile0644"
printf 'old archive content\n' > "$SANDBOX/out-destfile0644/chell-diagnostic-test.tar.gz"
chmod 644 "$SANDBOX/out-destfile0644/chell-diagnostic-test.tar.gz"
set +e
run_sysreport "$SANDBOX/out-destfile0644" "$NORMAL_PATH" > "$SANDBOX/destfile0644.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "dest-preexisting-0644 run should exit 0 (got $rc)"; fi
assert_archive_regular_600 "dest-preexisting-0644" "$SANDBOX/out-destfile0644/chell-diagnostic-test.tar.gz"
assert_no_staging_left "dest-preexisting-0644 run should remove its staging dir"

# ---------------------------------------------------------------------------
# 11. Planted staging entries with the real find (collector stub plants via
#     its redirected stdout fd): symlink leaf, fifo, hidden file, and a
#     hidden file a find stub omits must all fail closed with no archive.
# ---------------------------------------------------------------------------
printf 'leaf target secret 198.51.100.77\n' > "$SANDBOX/leaf-target.txt"
cp "$SANDBOX/leaf-target.txt" "$SANDBOX/leaf-target.orig"
mkdir -p "$SANDBOX/out-plantsymlink"
PLANT_MODE="symlink-leaf"
PLANT_VICTIM="$SANDBOX/leaf-target.txt"
set +e
run_sysreport "$SANDBOX/out-plantsymlink" "$PLANT_PATH" > "$SANDBOX/plantsymlink.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
PLANT_VICTIM=""
check_failed_run "symlink-leaf plant run" "$SANDBOX/plantsymlink.log" "$SANDBOX/out-plantsymlink" "Staging contents do not match the validated file list"
assert_file_not_contains "$SANDBOX/plantsymlink.log" "generated successfully" "symlink-leaf plant run must not claim success"
if cmp -s "$SANDBOX/leaf-target.txt" "$SANDBOX/leaf-target.orig"; then ok; else fail "symlink-leaf target must stay byte-identical"; fi

mkdir -p "$SANDBOX/out-plantfifo"
PLANT_MODE="fifo"
set +e
run_sysreport "$SANDBOX/out-plantfifo" "$PLANT_PATH" > "$SANDBOX/plantfifo.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
check_failed_run "fifo plant run" "$SANDBOX/plantfifo.log" "$SANDBOX/out-plantfifo" "Staging contents do not match the validated file list"
assert_file_not_contains "$SANDBOX/plantfifo.log" "generated successfully" "fifo plant run must not claim success"

mkdir -p "$SANDBOX/out-planthidden"
PLANT_MODE="hidden"
set +e
run_sysreport "$SANDBOX/out-planthidden" "$PLANT_PATH" > "$SANDBOX/planthidden.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
check_failed_run "hidden plant run (real find)" "$SANDBOX/planthidden.log" "$SANDBOX/out-planthidden" "Staging contents do not match the validated file list"
assert_file_not_contains "$SANDBOX/planthidden.log" "generated successfully" "hidden plant run must not claim success"

mkdir -p "$SANDBOX/out-planthiddenomit"
PLANT_MODE="hidden"
set +e
run_sysreport "$SANDBOX/out-planthiddenomit" "$PLANT_OMITHIDDEN_PATH" > "$SANDBOX/planthiddenomit.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
check_failed_run "hidden plant run (find omits dot-paths)" "$SANDBOX/planthiddenomit.log" "$SANDBOX/out-planthiddenomit" "Staging contents do not match the validated file list"
assert_file_not_contains "$SANDBOX/planthiddenomit.log" "generated successfully" "hidden-omit plant run must not claim success"
if [ ! -e "$SANDBOX/out-planthiddenomit/chell-diagnostic-test.tar.gz" ]; then ok; else fail "hidden-omit plant must not ship any archive (sentinel must never ship)"; fi

# ---------------------------------------------------------------------------
# 12. Symlinked ancestor inside staging: a find record through the link
#     must abort before ANY mutation - the outside victim stays
#     byte-identical with no .redact leftovers. Both an extra-record and a
#     replace-lspci-record find stub are exercised.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/outside-victim-dir" "$SANDBOX/out-ancestorextra"
printf 'ancestor victim secret 198.51.100.77\n' > "$SANDBOX/outside-victim-dir/secret.txt"
cp "$SANDBOX/outside-victim-dir/secret.txt" "$SANDBOX/ancestor-victim.orig"
PLANT_MODE="ancestor"
PLANT_VICTIM="$SANDBOX/outside-victim-dir"
set +e
run_sysreport "$SANDBOX/out-ancestorextra" "$ANCESTOR_EXTRA_PATH" > "$SANDBOX/ancestorextra.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
PLANT_VICTIM=""
check_failed_run "symlink-ancestor extra-record run" "$SANDBOX/ancestorextra.log" "$SANDBOX/out-ancestorextra" "invalid path"
assert_file_not_contains "$SANDBOX/ancestorextra.log" "generated successfully" "ancestor-extra run must not claim success"
if cmp -s "$SANDBOX/outside-victim-dir/secret.txt" "$SANDBOX/ancestor-victim.orig"; then ok; else fail "ancestor-extra victim must stay byte-identical"; fi
if [ -z "$(find "$SANDBOX/outside-victim-dir" -name '.redact.*' -print)" ]; then ok; else fail "ancestor-extra victim dir has .redact leftovers"; fi

mkdir -p "$SANDBOX/out-ancestreplace"
printf 'ancestor victim secret 198.51.100.77\n' > "$SANDBOX/outside-victim-dir/secret.txt"
cp "$SANDBOX/outside-victim-dir/secret.txt" "$SANDBOX/ancestor-victim.orig"
PLANT_MODE="ancestor"
PLANT_VICTIM="$SANDBOX/outside-victim-dir"
set +e
run_sysreport "$SANDBOX/out-ancestreplace" "$ANCESTOR_REPLACE_PATH" > "$SANDBOX/ancestreplace.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
PLANT_VICTIM=""
check_failed_run "symlink-ancestor replace-record run" "$SANDBOX/ancestreplace.log" "$SANDBOX/out-ancestreplace" "invalid path"
assert_file_not_contains "$SANDBOX/ancestreplace.log" "generated successfully" "ancestor-replace run must not claim success"
if cmp -s "$SANDBOX/outside-victim-dir/secret.txt" "$SANDBOX/ancestor-victim.orig"; then ok; else fail "ancestor-replace victim must stay byte-identical"; fi
if [ -z "$(find "$SANDBOX/outside-victim-dir" -name '.redact.*' -print)" ]; then ok; else fail "ancestor-replace victim dir has .redact leftovers"; fi

# ---------------------------------------------------------------------------
# 13. Malformed find records: duplicate (extra and replace variants),
#     ./ alias, and ../ traversal must all fail closed before mutation.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-finddupextra"
set +e
run_sysreport "$SANDBOX/out-finddupextra" "$FIND_DUPEXTRA_PATH" > "$SANDBOX/finddupextra.log" 2>&1
rc=$?
set -e
check_failed_run "find-duplicate-extra run" "$SANDBOX/finddupextra.log" "$SANDBOX/out-finddupextra" "duplicate entry"

mkdir -p "$SANDBOX/out-finddupreplace"
set +e
run_sysreport "$SANDBOX/out-finddupreplace" "$FIND_DUPREPLACE_PATH" > "$SANDBOX/finddupreplace.log" 2>&1
rc=$?
set -e
check_failed_run "find-duplicate-replace run" "$SANDBOX/finddupreplace.log" "$SANDBOX/out-finddupreplace" "duplicate entry"

mkdir -p "$SANDBOX/out-finddotalias"
set +e
run_sysreport "$SANDBOX/out-finddotalias" "$FIND_DOTALIAS_PATH" > "$SANDBOX/finddotalias.log" 2>&1
rc=$?
set -e
check_failed_run "find-dot-alias run" "$SANDBOX/finddotalias.log" "$SANDBOX/out-finddotalias" "invalid path"

mkdir -p "$SANDBOX/out-findtraversal"
set +e
run_sysreport "$SANDBOX/out-findtraversal" "$FIND_TRAVERSAL_PATH" > "$SANDBOX/findtraversal.log" 2>&1
rc=$?
set -e
check_failed_run "find-traversal run" "$SANDBOX/findtraversal.log" "$SANDBOX/out-findtraversal" "invalid path"

# ---------------------------------------------------------------------------
# 14. Hardlinked staging file (link count > 1 to an outside victim) must
#     fail closed; the victim stays untouched.
# ---------------------------------------------------------------------------
printf 'hardlink victim secret 198.51.100.77\n' > "$SANDBOX/hardlink-victim.txt"
cp "$SANDBOX/hardlink-victim.txt" "$SANDBOX/hardlink-victim.orig"
mkdir -p "$SANDBOX/out-planthardlink"
PLANT_MODE="hardlink"
PLANT_VICTIM="$SANDBOX/hardlink-victim.txt"
set +e
run_sysreport "$SANDBOX/out-planthardlink" "$PLANT_PATH" > "$SANDBOX/planthardlink.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
PLANT_VICTIM=""
check_failed_run "hardlink plant run" "$SANDBOX/planthardlink.log" "$SANDBOX/out-planthardlink" "has hard links"
assert_file_not_contains "$SANDBOX/planthardlink.log" "generated successfully" "hardlink plant run must not claim success"
if cmp -s "$SANDBOX/hardlink-victim.txt" "$SANDBOX/hardlink-victim.orig"; then ok; else fail "hardlink victim must stay byte-identical"; fi

# ---------------------------------------------------------------------------
# 15. tar failure (stub writes a partial file to the -czf target, then
#     exits 1): no publish, pre-existing dest preserved byte-identical,
#     temps cleaned. (Custom asserts: check_failed_run would reject the
#     legitimately preserved pre-existing dest file.)
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-tarfail"
printf 'known previous archive content\n' > "$SANDBOX/out-tarfail/chell-diagnostic-test.tar.gz"
cp "$SANDBOX/out-tarfail/chell-diagnostic-test.tar.gz" "$SANDBOX/tarfail-dest.orig"
set +e
run_sysreport "$SANDBOX/out-tarfail" "$TAR_FAIL_PATH" > "$SANDBOX/tarfail.log" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok; else fail "tar-failure run should exit nonzero"; fi
assert_file_contains "$SANDBOX/tarfail.log" "Failed to create archive" "tar-failure run should report failure"
assert_file_not_contains "$SANDBOX/tarfail.log" "generated successfully" "tar-failure run must not claim success"
if cmp -s "$SANDBOX/out-tarfail/chell-diagnostic-test.tar.gz" "$SANDBOX/tarfail-dest.orig"; then ok; else fail "tar-failure pre-existing dest must be preserved byte-identical"; fi
if [ -z "$(find "$SANDBOX/out-tarfail" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "tar-failure run left archive temp files"; fi
assert_no_staging_left "tar-failure run should remove its staging dir"

# ---------------------------------------------------------------------------
# 16. mv failures: redaction rename fails -> "Redaction failed"; publish
#     rename fails -> pre-existing dest preserved, temps cleaned.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-mvredactfail"
set +e
run_sysreport "$SANDBOX/out-mvredactfail" "$MV_REDACTFAIL_PATH" > "$SANDBOX/mvredactfail.log" 2>&1
rc=$?
set -e
check_failed_run "mv-redact-failure run" "$SANDBOX/mvredactfail.log" "$SANDBOX/out-mvredactfail" "Redaction failed"
if [ -z "$(find "$SANDBOX/tmpdir" -name '.redact.*' -print)" ]; then ok; else fail "mv-redact-failure run left .redact temp files"; fi

mkdir -p "$SANDBOX/out-mvpublishfail"
printf 'known previous archive content\n' > "$SANDBOX/out-mvpublishfail/chell-diagnostic-test.tar.gz"
cp "$SANDBOX/out-mvpublishfail/chell-diagnostic-test.tar.gz" "$SANDBOX/mvpublish-dest.orig"
set +e
run_sysreport "$SANDBOX/out-mvpublishfail" "$MV_PUBLISHFAIL_PATH" > "$SANDBOX/mvpublishfail.log" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok; else fail "mv-publish-failure run should exit nonzero"; fi
assert_file_contains "$SANDBOX/mvpublishfail.log" "Failed to publish archive" "mv-publish-failure run should report failure"
assert_file_not_contains "$SANDBOX/mvpublishfail.log" "generated successfully" "mv-publish-failure run must not claim success"
if cmp -s "$SANDBOX/out-mvpublishfail/chell-diagnostic-test.tar.gz" "$SANDBOX/mvpublish-dest.orig"; then ok; else fail "mv-publish-failure pre-existing dest must be preserved byte-identical"; fi
if [ -z "$(find "$SANDBOX/out-mvpublishfail" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "mv-publish-failure run left archive temp files"; fi
assert_no_staging_left "mv-publish-failure run should remove its staging dir"

# ---------------------------------------------------------------------------
# 17. Manifest exclusion: a tar wrapper plants a file into the staging
#     tree (-C dir) after validation, then delegates to the real tar. The
#     archive is built from the validated manifest only, so the planted
#     file must not ship.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-tarplant"
set +e
run_sysreport "$SANDBOX/out-tarplant" "$TAR_PLANT_PATH" > "$SANDBOX/tarplant.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "tar-plant manifest run should exit 0 (got $rc)"; fi
if [ -f "$SANDBOX/out-tarplant/chell-diagnostic-test.tar.gz" ]; then
    ok
    tar -tzf "$SANDBOX/out-tarplant/chell-diagnostic-test.tar.gz" > "$SANDBOX/tarplant-listing.txt"
    assert_file_contains "$SANDBOX/tarplant-listing.txt" "hardware/lspci.txt" "tar-plant manifest archive should contain validated files"
    assert_file_not_contains "$SANDBOX/tarplant-listing.txt" "planted-after-validation.txt" "file planted after validation must not ship"
else
    fail "tar-plant manifest run should create the tarball"
fi
assert_no_staging_left "tar-plant manifest run should remove its staging dir"

# ---------------------------------------------------------------------------
# 18. Newline-bearing names: splits must not truncate at an embedded
#     newline. (a) A dotfile inside a newline-named directory must still
#     be rejected by the scan (regression: read -ra truncation shipped it
#     unredacted). (b) A legitimate regular file with a newline in its
#     basename round-trips into the archive.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-plantnlhidden"
PLANT_MODE="newline-hidden"
set +e
run_sysreport "$SANDBOX/out-plantnlhidden" "$PLANT_PATH" > "$SANDBOX/plantnlhidden.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
check_failed_run "newline-dir hidden plant run" "$SANDBOX/plantnlhidden.log" "$SANDBOX/out-plantnlhidden" "Staging contents do not match the validated file list"
assert_file_not_contains "$SANDBOX/plantnlhidden.log" "generated successfully" "newline-dir hidden plant run must not claim success"

mkdir -p "$SANDBOX/out-plantnlfile" "$SANDBOX/extract-plantnlfile"
PLANT_MODE="newline-file"
set +e
run_sysreport "$SANDBOX/out-plantnlfile" "$PLANT_PATH" > "$SANDBOX/plantnlfile.log" 2>&1
rc=$?
set -e
PLANT_MODE=""
if [ "$rc" -eq 0 ]; then ok; else fail "newline-basename file run should exit 0 (got $rc)"; fi
if [ -f "$SANDBOX/out-plantnlfile/chell-diagnostic-test.tar.gz" ]; then
    ok
    tar -xzf "$SANDBOX/out-plantnlfile/chell-diagnostic-test.tar.gz" -C "$SANDBOX/extract-plantnlfile"
    # Match the extracted file by name-prefix glob: a needle containing
    # the literal newline is awkward to assert against tar listing text
    # (the name itself splits listing lines), while the a* glob in the
    # fresh extract dir matches only the planted file.
    nl_files=("$SANDBOX/extract-plantnlfile/hardware/a"*)
    if [ "${#nl_files[@]}" -eq 1 ] && [ -f "${nl_files[0]}" ]; then ok; else fail "newline-basename file should be extracted under hardware/"; fi
    assert_file_contains "${nl_files[0]}" "benign newline file content" "newline-basename file content should round-trip"
else
    fail "newline-basename file run should create the tarball"
fi
assert_file_contains "$SANDBOX/plantnlfile.log" "generated successfully" "newline-basename file run should report success"
assert_no_staging_left "newline-basename file run should remove its staging dir"

# ---------------------------------------------------------------------------
# 19. Pre-publish verification failure: the tar stub delegates creation
#     but fails the -tzf verification listing. Verification runs on the
#     temp archive before publishing, so the run fails with "Archive
#     verification failed before publishing": rc!=0, no success claim,
#     and no archive at the destination in a fresh output dir (the EXIT
#     trap removes the temp).
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-tarverifyfail"
set +e
run_sysreport "$SANDBOX/out-tarverifyfail" "$TAR_VERIFYFAIL_PATH" > "$SANDBOX/tarverifyfail.log" 2>&1
rc=$?
set -e
check_failed_run "tar-verify-listing-failure run" "$SANDBOX/tarverifyfail.log" "$SANDBOX/out-tarverifyfail" "Archive verification failed before publishing"
assert_file_not_contains "$SANDBOX/tarverifyfail.log" "generated successfully" "tar-verify-failure run must not claim success"
if [ ! -e "$SANDBOX/out-tarverifyfail/chell-diagnostic-test.tar.gz" ] && [ ! -L "$SANDBOX/out-tarverifyfail/chell-diagnostic-test.tar.gz" ]; then
    ok
else
    fail "tar-verify-failure archive should not be created at the destination"
fi
if [ -z "$(find "$SANDBOX/out-tarverifyfail" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "tar-verify-failure run left archive temp files"; fi

# ---------------------------------------------------------------------------
# 19b. Pre-publish verification failure with a pre-existing destination:
#     the tar stub, which fails every -tzf listing, fails verification
#     of the temp archive before publishing, so the previous destination
#     must be preserved byte-identical. (Custom asserts: check_failed_run
#     would reject the legitimately preserved pre-existing dest file.)
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-tarverifypreserve"
printf 'known previous archive content\n' > "$SANDBOX/out-tarverifypreserve/chell-diagnostic-test.tar.gz"
cp "$SANDBOX/out-tarverifypreserve/chell-diagnostic-test.tar.gz" "$SANDBOX/tarverifypreserve-dest.orig"
set +e
run_sysreport "$SANDBOX/out-tarverifypreserve" "$TAR_VERIFYFAIL_PATH" > "$SANDBOX/tarverifypreserve.log" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok; else fail "tar-prepublish-verify-failure run should exit nonzero"; fi
assert_file_contains "$SANDBOX/tarverifypreserve.log" "Archive verification failed before publishing" "tar-prepublish-verify-failure run should report failure"
assert_file_not_contains "$SANDBOX/tarverifypreserve.log" "generated successfully" "tar-prepublish-verify-failure run must not claim success"
if cmp -s "$SANDBOX/out-tarverifypreserve/chell-diagnostic-test.tar.gz" "$SANDBOX/tarverifypreserve-dest.orig"; then ok; else fail "tar-prepublish-verify-failure pre-existing dest must be preserved byte-identical"; fi
if [ -z "$(find "$SANDBOX/out-tarverifypreserve" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "tar-prepublish-verify-failure run left archive temp files"; fi
assert_no_staging_left "tar-prepublish-verify-failure run should remove its staging dir"

# ---------------------------------------------------------------------------
# 19c. Post-publish verification failure: the counting tar stub delegates
#     creation and the first (pre-publish) -tzf listing, then fails the
#     2nd -tzf listing (the post-publish check). The just-published
#     archive (same inode) must be removed again: rc!=0, "Published
#     archive verification failed", no success claim, no archive at the
#     destination in a fresh output dir, temps cleaned. (Harness tar
#     calls use the ambient PATH, not this stub PATH, so its counter only
#     sees sysreport's own listings; creation -czf delegates normally.)
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-tarpostverifyfail"
rm -f "$SANDBOX/tarpostverify-count"
set +e
run_sysreport "$SANDBOX/out-tarpostverifyfail" "$TAR_POSTVERIFYFAIL_PATH" > "$SANDBOX/tarpostverifyfail.log" 2>&1
rc=$?
set -e
check_failed_run "tar-postpublish-verify-failure run" "$SANDBOX/tarpostverifyfail.log" "$SANDBOX/out-tarpostverifyfail" "Published archive verification failed"
assert_file_not_contains "$SANDBOX/tarpostverifyfail.log" "generated successfully" "tar-postpublish-verify-failure run must not claim success"
if [ ! -e "$SANDBOX/out-tarpostverifyfail/chell-diagnostic-test.tar.gz" ] && [ ! -L "$SANDBOX/out-tarpostverifyfail/chell-diagnostic-test.tar.gz" ]; then
    ok
else
    fail "tar-postpublish-verify-failure published archive should be removed from the destination"
fi
if [ -z "$(find "$SANDBOX/out-tarpostverifyfail" -name '.chell-diagnostic.*' -print)" ]; then ok; else fail "tar-postpublish-verify-failure run left archive temp files"; fi

# ---------------------------------------------------------------------------
# 20. Proc-hostname fallback success: hostname + uname -n both fail (the
#     hostabortbin stubs from section 5), but the default proc-hostname
#     fixture (4th run_sysreport arg omitted, so $SANDBOX/kernel-hostname
#     holding SENT_HOST is used) supplies the hostname, so redaction still
#     works and the bundle is produced without leaking SENT_HOST.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-hostproc" "$SANDBOX/extract-hostproc"
set +e
run_sysreport "$SANDBOX/out-hostproc" "$HOSTABORT_PATH" "chell-diagnostic-test.tar.gz" > "$SANDBOX/hostproc.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "proc-hostname fallback run should exit 0 (got $rc)"; fi
if [ -f "$SANDBOX/out-hostproc/chell-diagnostic-test.tar.gz" ]; then
    ok
    tar -xzf "$SANDBOX/out-hostproc/chell-diagnostic-test.tar.gz" -C "$SANDBOX/extract-hostproc"
    hostproc_grc=0
    grep -R -a -qF -- "$SENT_HOST" "$SANDBOX/extract-hostproc" 2> /dev/null || hostproc_grc=$?
    if [ "$hostproc_grc" -eq 1 ]; then
        ok
    elif [ "$hostproc_grc" -eq 0 ]; then
        fail "proc-hostname fallback hostname leaked into tarball"
    else
        fail "grep error during sentinel scan (rc=$hostproc_grc): proc-hostname fallback SENT_HOST scan"
    fi
    assert_file_contains "$SANDBOX/extract-hostproc/system/uname.txt" "<HOSTNAME>" "proc-hostname fallback hostname should still be redacted"
else
    fail "proc-hostname fallback run should create the tarball"
fi
assert_no_staging_left "proc-hostname fallback run should remove its staging dir"

# ---------------------------------------------------------------------------
# 21. Archive-name variants rejected: ".", "..", a trailing slash and an
#     absolute path must each fail closed with "Invalid archive name"
#     (section 7 covers a separator in the middle). The empty name is not
#     fixtured: SYSREPORT_ARCHIVE_NAME's `:-` default in run_sysreport /
#     sysreport.sh substitutes it before the case, so it is unreachable.
# ---------------------------------------------------------------------------
bad_name_i=0
for bad_name in "." ".." "trailing/" "/abs/path.tar.gz"; do
    bad_name_i=$((bad_name_i + 1))
    mkdir -p "$SANDBOX/out-badname$bad_name_i"
    set +e
    run_sysreport "$SANDBOX/out-badname$bad_name_i" "$NORMAL_PATH" "$bad_name" > "$SANDBOX/badname$bad_name_i.log" 2>&1
    rc=$?
    set -e
    check_failed_run "invalid-archive-name[$bad_name] run" "$SANDBOX/badname$bad_name_i.log" "$SANDBOX/out-badname$bad_name_i" "Invalid archive name"
done

# ---------------------------------------------------------------------------
# 22. Late redaction failure: the latesedbin sed stub delegates the first
#     3 redaction (-E) invocations and fails the 4th, mid-redaction, after
#     some staging files were already rewritten. The run must still fail
#     closed: nonzero, "Redaction failed", no success claim, no archive
#     files and no staging left behind.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-latesed"
rm -f "$SANDBOX/latesed-count"
set +e
run_sysreport "$SANDBOX/out-latesed" "$LATESED_PATH" > "$SANDBOX/latesed.log" 2>&1
rc=$?
set -e
check_failed_run "late-redaction-failure run" "$SANDBOX/latesed.log" "$SANDBOX/out-latesed" "Redaction failed"
assert_file_not_contains "$SANDBOX/latesed.log" "generated successfully" "late-redaction-failure run must not claim success"

# ---------------------------------------------------------------------------
# 23. Hostname word-prefix fidelity: a hostname that is only a prefix of a
#     longer word is preserved verbatim, while standalone or adjacent
#     occurrences are masked. The hostishbin overlay overrides only dmesg,
#     so the preserved prefixed word never reaches the main extract's
#     whole-tree substring scan (which would false-fail on it).
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/out-hostish" "$SANDBOX/extract-hostish"
set +e
run_sysreport "$SANDBOX/out-hostish" "$HOSTISH_PATH" > "$SANDBOX/hostish.log" 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then ok; else fail "hostname-prefix run should exit 0 (got $rc)"; fi
if [ -f "$SANDBOX/out-hostish/chell-diagnostic-test.tar.gz" ]; then
    ok
    tar -xzf "$SANDBOX/out-hostish/chell-diagnostic-test.tar.gz" -C "$SANDBOX/extract-hostish"
    assert_file_contains "$SANDBOX/extract-hostish/system/dmesg_warnings.txt" "prefix ${SENT_HOST}ish suffix" "hostname-prefix word should be preserved verbatim"
    assert_file_contains "$SANDBOX/extract-hostish/system/dmesg_warnings.txt" "<HOSTNAME> <HOSTNAME> adjacent-pair" "adjacent hostname pair should both be redacted"
    if grep -qxF -- '<HOSTNAME>' "$SANDBOX/extract-hostish/system/dmesg_warnings.txt"; then ok; else fail "standalone hostname at end of line should be redacted"; fi
    hostish_grc=0
    grep -w -qF -- "$SENT_HOST" "$SANDBOX/extract-hostish/system/dmesg_warnings.txt" 2> /dev/null || hostish_grc=$?
    if [ "$hostish_grc" -eq 1 ]; then ok; elif [ "$hostish_grc" -eq 0 ]; then fail "standalone hostname word leaked into hostish dmesg"; else fail "grep error during hostish word scan (rc=$hostish_grc)"; fi
else
    fail "hostname-prefix run should create the tarball"
fi
assert_no_staging_left "hostname-prefix run should remove its staging dir"

# ---------------------------------------------------------------------------
# 24. Sudo guidance retains 0600 + ownership (replace world-readable
#     install): the root hint and the diagnostics doc must recommend
#     chown / install -o ... -m 0600 with an explicit path, never a
#     world-readable 0644 copy or a wildcard bundle glob.
# ---------------------------------------------------------------------------
assert_file_contains "$TARGET" '-m 0600 --' "sysreport root hint should install with mode 0600"
assert_file_contains "$TARGET" 'install -o' "sysreport root hint should set the copy owner explicitly"
assert_file_not_contains "$TARGET" 'install -m 0644' "sysreport root hint must not suggest a world-readable install"
assert_file_contains "$DIAGNOSTICS_DOC" '-o "$(id -un)" -m 0600 --' "diagnostics sudo guidance should install with mode 0600"
assert_file_not_contains "$DIAGNOSTICS_DOC" 'install -m 0644' "diagnostics sudo guidance must not suggest a world-readable install"
assert_file_not_contains "$DIAGNOSTICS_DOC" 'chell-diagnostic-*' "diagnostics sudo guidance must use an exact bundle path, not a wildcard"

echo ""
echo "sysreport tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
