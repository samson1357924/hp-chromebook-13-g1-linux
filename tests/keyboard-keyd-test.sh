#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/keyboard-keyd-test.sh - Hermetic static regression test for the keyd
# config in keyboard/keyd/cros.conf and the top-row overrides in
# keyboard/90-chromebook-keyboard.hwdb.
#
# Only checked-in config files are read: no keyd daemon, no /etc and no installs
# are involved. The keyd checks are section-aware, so a mapping moved into the
# wrong section cannot accidentally satisfy an assertion. The hwdb checks
# follow systemd hwdb semantics (consecutive match lines share the following
# property block, later properties win) and validate the effective map per DMI.
#
#   bash tests/keyboard-keyd-test.sh

set -euo pipefail

# Associative arrays (declare -A / local -A) need bash 4.
if ((BASH_VERSINFO[0] < 4)); then
    echo "FAIL: bash >= 4 required" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG="$REPO_ROOT/keyboard/keyd/cros.conf"
HWDB="$REPO_ROOT/keyboard/90-chromebook-keyboard.hwdb"
TOP_ROW_TSV="$REPO_ROOT/keyboard/tests/hwdb-top-row-scancodes-chell.tsv"

if ! SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/keyboard-keyd-test.XXXXXX")"; then
    echo "FAIL: could not create a temporary sandbox with mktemp" >&2
    exit 1
fi
trap 'rm -rf -- "$SANDBOX"' EXIT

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

line_count() {
    # Portable line count for a file: awk counts records, so it handles both
    # missing final newlines and platforms whose `wc -l` output is padded.
    awk 'END { print NR }' "$1"
}

inputs_ok=1
for path in "$CONFIG" "$HWDB" "$TOP_ROW_TSV"; do
    if [ ! -f "$path" ]; then
        echo "FAIL: missing required file: $path" >&2
        inputs_ok=0
    fi
done
if [ "$inputs_ok" -eq 0 ]; then
    echo "" >&2
    echo "keyboard keyd tests: $PASS passed, $FAIL failed" >&2
    exit 1
fi

section_lines() {
    # $1=section name (e.g. [main]) $2=file; print non-comment, non-blank
    # lines belonging to that section only.
    awk -v want="$1" '
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line ~ /^\[/) {
                in_section = (line == want)
                next
            }
            if (in_section && line != "" && line !~ /^#/) print line
        }
    ' "$2"
}

section_lines '[ids]' "$CONFIG" > "$SANDBOX/ids.conf"
section_lines '[main]' "$CONFIG" > "$SANDBOX/main.conf"
section_lines '[meta:M]' "$CONFIG" > "$SANDBOX/meta.conf"
section_lines '[global]' "$CONFIG" > "$SANDBOX/global.conf"

# ---------------------------------------------------------------------------
# 1. [ids] must be scoped to the internal Chell AT keyboard only
# ---------------------------------------------------------------------------
assert_eq "1" "$(line_count "$SANDBOX/ids.conf")" "[ids] must contain exactly one device id"
assert_eq "k:0001:0001" "$(cat "$SANDBOX/ids.conf")" "[ids] must be scoped to k:0001:0001"
if grep -qF -- '*' "$SANDBOX/ids.conf"; then
    fail "[ids] must not contain a wildcard"
else
    ok
fi
if grep -qvFx -- 'k:0001:0001' "$SANDBOX/ids.conf"; then
    fail "[ids] must not contain any other device id"
else
    ok
fi

# ---------------------------------------------------------------------------
# 2. [main]: Search uses overload and top-row media keys keep identity
# ---------------------------------------------------------------------------
assert_eq "1" "$(grep -c '^leftmeta[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] must define leftmeta exactly once"
assert_eq "leftmeta = overload(meta, capslock)" "$(grep '^leftmeta[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] leftmeta must use exactly overload(meta, capslock)"
if grep -qE 'overloadt2\(' "$SANDBOX/main.conf"; then
    fail "[main] must not use overloadt2(...) for Search"
else
    ok
fi
if grep -qE 'overloadt\(' "$SANDBOX/main.conf"; then
    fail "[main] must not use overloadt(...) for Search"
else
    ok
fi

for key in back forward refresh f11 scale brightnessdown brightnessup mute volumedown volumeup; do
    assert_eq "1" "$(grep -cFx -- "$key = $key" "$SANDBOX/main.conf" || true)" "[main] must preserve identity mapping: $key = $key"
done
assert_eq "11" "$(grep -c '=' "$SANDBOX/main.conf" || true)" "[main] must contain exactly 11 mappings"
assert_eq "0" "$(grep -vcE '^[A-Za-z0-9_]+[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] must contain only key = value bindings"
assert_eq "0" "$(grep -cE '^backspace[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] must not contain a backspace binding (plain Backspace must stay Backspace)"

# ---------------------------------------------------------------------------
# 3. [meta:M]: eleven mappings - the ten Search+top-row F1-F10 mappings
#    plus Search+Backspace -> Delete
# ---------------------------------------------------------------------------
top_row_keys=(back forward refresh f11 scale brightnessdown brightnessup mute volumedown volumeup)
function_keys=(f1 f2 f3 f4 f5 f6 f7 f8 f9 f10)

assert_eq "11" "$(grep -c '=' "$SANDBOX/meta.conf" || true)" "[meta:M] must contain exactly eleven mappings"
for i in "${!top_row_keys[@]}"; do
    assert_eq "1" "$(grep -cFx -- "${top_row_keys[$i]} = ${function_keys[$i]}" "$SANDBOX/meta.conf" || true)" "[meta:M] must map ${top_row_keys[$i]} = ${function_keys[$i]}"
done
assert_eq "1" "$(grep -cFx -- 'backspace = delete' "$SANDBOX/meta.conf" || true)" "[meta:M] must map backspace = delete exactly once"

# ---------------------------------------------------------------------------
# 4. Optional Alt+Backspace -> Delete block: present but commented out, so
#    Alt+Backspace keeps its normal behavior by default. The commented lines
#    are checked on the whole config; the absence of an active [alt...]
#    header checks that the block cannot take effect unless uncommented.
# ---------------------------------------------------------------------------
assert_eq "1" "$(grep -cE '^[[:space:]]*#[[:space:]]*\[alt:A\][[:space:]]*$' "$CONFIG" || true)" "config must contain the commented optional '# [alt:A]' header exactly once"
assert_eq "1" "$(grep -cE '^[[:space:]]*#[[:space:]]*backspace[[:space:]]*=[[:space:]]*delete[[:space:]]*$' "$CONFIG" || true)" "config must contain the commented optional '# backspace = delete' line exactly once"
assert_eq "0" "$(grep -cE '^[[:space:]]*\[alt[^]]*\][[:space:]]*$' "$CONFIG" || true)" "config must not contain an active [alt...] section (optional Alt+Backspace must stay inactive by default)"
assert_eq "0" "$(grep -cE '^[[:space:]]*\[alt' "$CONFIG" || true)" "config must not contain a non-comment line starting with '[alt' (optional Alt+Backspace must stay inactive by default)"
alt_header_line="$(grep -nE '^[[:space:]]*#[[:space:]]*\[alt:A\][[:space:]]*$' "$CONFIG" | head -n 1 | cut -d: -f1 || true)"
alt_binding_line="$(grep -nE '^[[:space:]]*#[[:space:]]*backspace[[:space:]]*=[[:space:]]*delete[[:space:]]*$' "$CONFIG" | head -n 1 | cut -d: -f1 || true)"
meta_backspace_line="$(grep -nFx -- 'backspace = delete' "$CONFIG" | head -n 1 | cut -d: -f1 || true)"
global_line="$(grep -nE '^[[:space:]]*\[global\][[:space:]]*$' "$CONFIG" | head -n 1 | cut -d: -f1 || true)"
if [ -n "$alt_header_line" ] && [ -n "$alt_binding_line" ] && [ "$alt_binding_line" -eq $((alt_header_line + 1)) ]; then
    ok
else
    fail "commented optional '# backspace = delete' must immediately follow the commented '# [alt:A]' header"
fi
if [ -n "$meta_backspace_line" ] && [ -n "$alt_header_line" ] && [ "$meta_backspace_line" -lt "$alt_header_line" ]; then
    ok
else
    fail "commented optional Alt block must be located after 'backspace = delete' in [meta:M]"
fi
if [ -n "$alt_header_line" ] && [ -n "$alt_binding_line" ] && [ -n "$global_line" ] && [ "$alt_header_line" -lt "$global_line" ] && [ "$alt_binding_line" -lt "$global_line" ]; then
    ok
else
    fail "commented optional Alt block must be located before [global]"
fi

# ---------------------------------------------------------------------------
# 5. [global]: Search tap timeout used by overload()
# ---------------------------------------------------------------------------
assert_eq "1" "$(grep -cE '^[[:space:]]*\[global\][[:space:]]*$' "$CONFIG" || true)" "config must contain exactly one [global] section"
assert_eq "1" "$(line_count "$SANDBOX/global.conf")" "[global] must contain exactly one line"
assert_eq "overload_tap_timeout = 200" "$(cat "$SANDBOX/global.conf")" "[global] must set overload_tap_timeout = 200"

# ---------------------------------------------------------------------------
# 6. Exactly the expected sections: a mapping moved into an unread section
#    (or a duplicated section) must not pass unnoticed.
# ---------------------------------------------------------------------------
sections="$(grep -E '^[[:space:]]*\[[^]]+\][[:space:]]*$' "$CONFIG" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | tr '\n' ' ' || true)"
sections="${sections% }"
assert_eq "[ids] [main] [meta:M] [global]" "$sections" "config must contain exactly the sections [ids] [main] [meta:M] [global]"

# ---------------------------------------------------------------------------
# 7. No legacy device references (one combined check; the hwdb still covers
#    Dratini/C640 hardware, the Chell-scoped keyd config must not).
# ---------------------------------------------------------------------------
legacy_refs="$(grep -oiE -- 'dratini|c640' "$CONFIG" || true)"
assert_eq "" "$legacy_refs" "config must not reference legacy devices (Dratini/C640)"

# ---------------------------------------------------------------------------
# 8. hwdb structure: parse records with systemd semantics
# ---------------------------------------------------------------------------
# Emit "match<TAB>property" pairs. Consecutive match lines accumulate and
# share the property block that follows them. A blank line ends a record. A
# match line after a property block (no blank line) is ignored by systemd with
# a warning: the previous record is complete and the new match line is
# dropped, so model the same behavior here.
parse_pairs() {
    awk '
        function flush(   i, j) {
            for (i = 1; i <= nm; i++)
                for (j = 1; j <= np; j++)
                    printf "%s\t%s\n", m[i], p[j]
            delete m
            delete p
            nm = 0
            np = 0
        }
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/ { flush(); next }
        /^[[:space:]]/ {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            p[++np] = line
            next
        }
        {
            line = $0
            sub(/[[:space:]]+$/, "", line)
            if (np > 0) {
                flush()
                next
            }
            m[++nm] = line
        }
        END { flush() }
    ' "$HWDB"
}

# Bash pattern matching covers the documented hwdb(7) wildcards: *, ?, and
# [...] including [first-last] and [^...]. Bash also accepts [!...], which
# hwdb(7) does not document, so use [^...] in hwdb match lines.
glob_match() {
    # $1=string $2=glob pattern
    # shellcheck disable=SC2053 # $2 is a glob pattern by design
    [[ "$1" == $2 ]]
}

# Matcher self-check: the lookup below relies on ?, bracket classes and
# negation, so fail loudly if these ever stop behaving as expected.
if glob_match "pnChell" "pn?hell" \
    && glob_match "pnChell" "pn[CD]hell" \
    && glob_match "pnChell" "pn[^D]hell" \
    && ! glob_match "pnChell" "pn[A-B]hell"; then
    ok
else
    fail "glob matcher self-check failed (? and [] support)"
fi

# Effective property map for a DMI modalias: match every record, apply in file
# order (later properties win).
lookup() {
    local dmi="$1" match prop key
    local -A effective=()
    while IFS=$'\t' read -r match prop; do
        if glob_match "$dmi" "$match"; then
            key="${prop%%=*}"
            effective["$key"]="${prop#*=}"
        fi
    done < <(parse_pairs)
    for key in "${!effective[@]}"; do
        printf '%s=%s\n' "$key" "${effective[$key]}"
    done
}

# No property may appear before any match line.
orphans="$(awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { nm = 0; next }
    /^[[:space:]]/ {
        if (nm == 0) print NR ": " $0
        next
    }
    { nm++ }
' "$HWDB")"
assert_eq "" "$orphans" "every hwdb property line must follow at least one DMI match line"

# No property key may repeat inside one record: a duplicate silently overrides
# the earlier value and hides typos.
duplicates="$(awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { delete seen; next }
    /^[[:space:]]/ {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        sub(/[[:space:]]+$/, "", line)
        key = line
        sub(/=.*/, "", key)
        if (key in seen) print NR ": " key
        seen[key] = 1
        next
    }
    { delete seen }
' "$HWDB")"
assert_eq "" "$duplicates" "hwdb must not repeat a property key within one record"

# Search (0xdb) comes from the kernel atkbd default; remapping it breaks keyd.
assert_eq "0" "$(parse_pairs | awk -F'\t' '$2 ~ /^KEYBOARD_KEY_db=/ { n++ } END { print n + 0 }')" "hwdb must not remap Search scancode 0xdb (kernel atkbd default)"

# ---------------------------------------------------------------------------
# 9. hwdb effective map per DMI: exactly the ten expected top-row mappings
# ---------------------------------------------------------------------------
scans=(ea e9 e7 91 92 a0 ae b0 ee ef)
keys=(back forward refresh f11 scale mute volumedown volumeup brightnessdown brightnessup)

# One DMI per match line in the hwdb, including case variants that the
# case-sensitive globs distinguish (Chell/chell, Glados/glados, ...).
declare -A DMI=(
    [chell_google]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnChell:pvr1.0"
    [chell_google_lower]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnchell:pvr1.0"
    [glados_google]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnGlados:pvr1.0"
    [glados_google_lower]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnglados:pvr1.0"
    [lars_google]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnLars:pvr1.0"
    [hp_oem]="evdev:atkbd:dmi:bvnHP:bvr13579:bd01/01/2021:svnHP:pnHP Chromebook 13 G1:pvr1.0"
    [hp_chell]="evdev:atkbd:dmi:bvnHP:bvr13579:bd01/01/2021:svnHP:pnChell:pvr1.0"
    [hp_hewlett_packard]="evdev:atkbd:dmi:bvnHewlett-Packard:bvr13579:bd01/01/2021:svnHewlett-Packard:pnHP Chromebook 13 G1:pvr1.0"
    [chell_hewlett_packard]="evdev:atkbd:dmi:bvnHewlett-Packard:bvr13579:bd01/01/2021:svnHewlett-Packard:pnChell:pvr1.0"
    [dratini]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnDratini:pvr1.0"
    [dratini_lower]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pndratini:pvr1.0"
    [hatch_google]="evdev:atkbd:dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnHatch:pvr1.0"
    [c640]="evdev:atkbd:dmi:bvnHP:bvr13579:bd01/01/2021:svnHP:pnHP Pro c640 Chromebook:pvr1.0"
    [c640_alt]="evdev:atkbd:dmi:bvnHP:bvr13579:bd01/01/2021:svnHP:pnElite c640:pvr1.0"
    [c640_hewlett_packard]="evdev:atkbd:dmi:bvnHewlett-Packard:bvr13579:bd01/01/2021:svnHewlett-Packard:pnHP Pro c640 Chromebook:pvr1.0"
    [c640_hewlett_packard_alt]="evdev:atkbd:dmi:bvnHewlett-Packard:bvr13579:bd01/01/2021:svnHewlett-Packard:pnElite c640:pvr1.0"
)

for name in chell_google chell_google_lower glados_google glados_google_lower lars_google hp_oem hp_chell hp_hewlett_packard chell_hewlett_packard dratini dratini_lower hatch_google c640 c640_alt c640_hewlett_packard c640_hewlett_packard_alt; do
    out="$(lookup "${DMI[$name]}")"
    for i in "${!scans[@]}"; do
        want="KEYBOARD_KEY_${scans[$i]}=${keys[$i]}"
        assert_eq "$want" "$(printf '%s\n' "$out" | grep -xF -- "$want" || true)" "hwdb[$name] must map $want"
    done
    assert_eq "10" "$(printf '%s\n' "$out" | grep -c '^KEYBOARD_KEY_' || true)" "hwdb[$name] must expose exactly ten KEYBOARD_KEY_* mappings"
done

# The committed scancode fixture must match the Chell effective hwdb map, so
# the TSV cannot drift from the hwdb silently.
tsv_pairs="$(awk -F'\t' '/^[[:space:]]*#/ || /^[[:space:]]*$/ { next } NF >= 2 { print "KEYBOARD_KEY_" $1 "=" $2 }' "$TOP_ROW_TSV" | sort)"
chell_pairs="$(lookup "${DMI[chell_google]}" | grep '^KEYBOARD_KEY_' | sort || true)"
assert_eq "$tsv_pairs" "$chell_pairs" "keyboard/tests TSV fixture must match the Chell effective hwdb map"

# Every hwdb match line must be exercised by at least one DMI above, so a new
# match line cannot silently go untested.
uncovered=""
while IFS= read -r pattern; do
    covered=0
    for dmi in "${DMI[@]}"; do
        if glob_match "$dmi" "$pattern"; then
            covered=1
            break
        fi
    done
    if [ "$covered" -eq 0 ]; then
        uncovered+="$pattern "
    fi
done < <(awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    !/^[[:space:]]/ {
        line = $0
        sub(/[[:space:]]+$/, "", line)
        print line
    }
' "$HWDB" | sort -u)
assert_eq "" "$uncovered" "every hwdb match line must be covered by a DMI in the test matrix"

# ---------------------------------------------------------------------------
# 10. F11 chain: hwdb 0x91=f11 must feed keyd [main] f11=f11 and [meta:M] f11=f4
# ---------------------------------------------------------------------------
assert_eq "KEYBOARD_KEY_91=f11" "$(lookup "${DMI[chell_google]}" | grep -x 'KEYBOARD_KEY_91=f11' || true)" "hwdb must expose 0x91 as f11 for the keyd f11=f4 layer"
assert_eq "1" "$(grep -cFx -- 'f11 = f11' "$SANDBOX/main.conf" || true)" "[main] must keep f11 = f11 so the hwdb 0x91=f11 reaches [meta:M]"
assert_eq "1" "$(grep -cFx -- 'f11 = f4' "$SANDBOX/meta.conf" || true)" "[meta:M] must map f11 = f4"

echo ""
echo "keyboard keyd tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
