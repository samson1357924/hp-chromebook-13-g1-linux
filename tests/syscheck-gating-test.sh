#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/syscheck-gating-test.sh - Tier matrix and mutation-gate tests for
# lib/syscheck.sh (#42). DMI fixtures are supplied via CROS_DMI_DIR.
#
# Safety: installer coverage is --help, --check, --uninstall --dry-run,
# install --dry-run (gate warns and bypasses by design), the exempt
# graphics --cycle-dpms* --dry-run paths, and the section 6 blocked-install
# probes. Those probes run graphics/audio/ec WITHOUT --dry-run, but only
# with a stubbed sudo first in PATH (logs every invocation, exits 99), so
# no real mutation can occur even if the gate regresses: blocked-install
# probes must refuse before any privileged command runs, and the section
# 6d post-gate probes (gate passed via ALLOW=1) must abort on the stubbed
# sudo failure without printing the success banner. Successful real
# installs are covered by the container steps in
# .github/workflows/install-smoke.yml.
#
#   bash tests/syscheck-gating-test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/syscheck-gating-test.XXXXXX")"
if [ -z "$SANDBOX" ] || [ ! -d "$SANDBOX" ]; then
    echo "FAIL: could not create sandbox directory (TMPDIR=${TMPDIR:-/tmp})" >&2
    exit 1
fi
trap 'rm -rf "$SANDBOX"' EXIT

# Keep installer dry-runs hermetic: logs, backups and manifests stay in the
# sandbox even if a dry-run guard regresses.
export LOG_FILE="$SANDBOX/syscheck.log"
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
mkdir -p "$CROS_ENABLEMENT_BACKUP_DIR" "$CROS_ENABLEMENT_MANIFEST_DIR"

# Hermetic start: gate inputs must not leak in from the caller's env.
unset DRY_RUN CROS_ENABLEMENT_ALLOW_UNVERIFIED CROS_DMI_DIR

PASS=0
FAIL=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

# shellcheck source=../lib/syscheck.sh
source "$REPO_ROOT/lib/syscheck.sh"

# ---------------------------------------------------------------------------
# Fixture helpers
# ---------------------------------------------------------------------------

DMI_FIXTURE=""

make_dmi() {
    # $1=name $2=board_name $3=product_name $4=sys_vendor $5=product_family
    # Empty values are left as missing files. Sets DMI_FIXTURE.
    local name="$1" board="$2" product="$3" vendor="$4" family="$5"
    DMI_FIXTURE="$SANDBOX/dmi-$name"
    rm -rf "$DMI_FIXTURE"
    mkdir -p "$DMI_FIXTURE"
    if [ -n "$board" ]; then
        printf '%s\n' "$board" > "$DMI_FIXTURE/board_name"
    fi
    if [ -n "$product" ]; then
        printf '%s\n' "$product" > "$DMI_FIXTURE/product_name"
    fi
    if [ -n "$vendor" ]; then
        printf '%s\n' "$vendor" > "$DMI_FIXTURE/sys_vendor"
    fi
    if [ -n "$family" ]; then
        printf '%s\n' "$family" > "$DMI_FIXTURE/product_family"
    fi
}

assert_tier() {
    # $1=expected tier $2=fixture dir $3=label
    local expected="$1" fixture="$2" label="$3" got
    got="$(CROS_DMI_DIR="$fixture" syscheck_dmi_tier)"
    if [ "$got" = "$expected" ]; then
        ok
    else
        fail "$label: expected tier '$expected', got '$got'"
    fi
}

assert_check_rc() {
    # $1=expected rc $2=fixture dir $3=label (check_dmi_board compat wrapper)
    local expected="$1" fixture="$2" label="$3" rc=0
    (
        export CROS_DMI_DIR="$fixture"
        check_dmi_board
    ) > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$expected" ]; then
        ok
    else
        fail "$label: check_dmi_board expected rc $expected, got $rc"
    fi
}

require_rc() {
    # $1=fixture dir $2=component $3=policy ("" = none) $4=DRY_RUN $5=allow-unverified
    # Prints the rc of syscheck_require_mutation_allowed in a clean subshell.
    local fixture="$1" component="$2" policy="$3" dry="$4" allow="$5" rc=0
    (
        export CROS_DMI_DIR="$fixture"
        export DRY_RUN="$dry"
        export CROS_ENABLEMENT_ALLOW_UNVERIFIED="$allow"
        if [ -n "$policy" ]; then
            syscheck_require_mutation_allowed "$component" "$policy"
        else
            syscheck_require_mutation_allowed "$component"
        fi
    ) > /dev/null 2>&1 || rc=$?
    printf '%s\n' "$rc"
}

assert_require() {
    # $1=expected rc $2=fixture $3=component $4=policy $5=dry $6=allow $7=label
    local expected="$1" got
    got="$(require_rc "$2" "$3" "$4" "$5" "$6")"
    if [ "$got" = "$expected" ]; then
        ok
    else
        fail "$7: expected require rc $expected, got $got"
    fi
}

assert_require_real_source() {
    # $1=expected rc $2=fixture $3=component $4=policy $5=label
    # Stubbed real source: _syscheck_dmi_simulated is overridden to
    # return 1 (not simulated) in a subshell, the same technique as
    # the missing-helper stub below, so the fixture DMI is treated as
    # the real /sys source with DRY_RUN=0 / ALLOW=0.
    local expected="$1" fixture="$2" component="$3" policy="$4" label="$5" rc=0
    (
        export CROS_DMI_DIR="$fixture"
        export DRY_RUN=0
        export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
        _syscheck_dmi_simulated() { return 1; }
        if [ -n "$policy" ]; then
            syscheck_require_mutation_allowed "$component" "$policy"
        else
            syscheck_require_mutation_allowed "$component"
        fi
    ) > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$expected" ]; then
        ok
    else
        fail "$label: expected require (stubbed real source) rc $expected, got $rc"
    fi
}

assert_simulated() {
    # $1=expected rc (0 = simulated, 1 = real) $2=CROS_DMI_DIR value
    # ("__UNSET__" sentinel for unset) $3=label
    local expected="$1" value="$2" label="$3" rc=0
    (
        if [ "$value" = "__UNSET__" ]; then
            unset CROS_DMI_DIR
        else
            export CROS_DMI_DIR="$value"
        fi
        _syscheck_dmi_simulated
    ) > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$expected" ]; then
        ok
    else
        fail "$label: expected _syscheck_dmi_simulated rc $expected, got $rc"
    fi
}

assert_keyboard_hwdb() {
    # $1=expected rc (0 = applies, 1 = not) $2=fixture dir $3=label
    local expected="$1" fixture="$2" label="$3" rc=0
    (
        export CROS_DMI_DIR="$fixture"
        syscheck_keyboard_hwdb_applies
    ) > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$expected" ]; then
        ok
    else
        fail "$label: expected syscheck_keyboard_hwdb_applies rc $expected, got $rc"
    fi
}

RUN_OUT=""
RUN_RC=0

assert_run_rc() {
    # $1=expected rc $2=label (uses RUN_RC from the last installer run)
    if [ "$RUN_RC" -eq "$1" ]; then
        ok
    else
        fail "$2: expected rc $1, got $RUN_RC (output: $RUN_OUT)"
    fi
}

assert_run_contains() {
    # $1=needle $2=label (uses RUN_OUT from the last installer run)
    if printf '%s' "$RUN_OUT" | grep -qF -- "$1"; then
        ok
    else
        fail "$2: output missing '$1'"
    fi
}

assert_run_not_contains() {
    # $1=needle $2=label (uses RUN_OUT from the last installer run)
    if printf '%s' "$RUN_OUT" | grep -qF -- "$1"; then
        fail "$2: output unexpectedly contains '$1'"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 1. Tier matrix (product decides first; board only when product is none;
#    vendor only feeds the HP product fallback; family never classifies)
# ---------------------------------------------------------------------------

make_dmi unrelated-chell-board "Chell" "Unrelated Product" "QEMU" "Unrelated Family"
FIX_UNRELATED_CHELL_BOARD="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_CHELL_BOARD" "Chell board + unrelated product is unrelated (product decides)"

make_dmi exact-canonical "Chell" "Chell" "Google" "Google_Glados"
FIX_EXACT_CANONICAL="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_CANONICAL" "canonical Google/Chell is exact"

make_dmi exact-hp-product "Base Board" "HP Chromebook 13 G1" "HP" "Unrelated Family"
FIX_EXACT_HP="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_HP" "exact HP Chromebook 13 G1 product"

make_dmi exact-hewlett "Base Board" "HP Chromebook 13 G1" "Hewlett-Packard" "Unrelated Family"
FIX_EXACT_HEWLETT="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_HEWLETT" "exact Hewlett-Packard vendor + HP product + Base Board"

make_dmi unrelated-chell-family "Base Board" "Unrelated Product" "QEMU" "Chell"
FIX_UNRELATED_FAMILY_CHELL="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_FAMILY_CHELL" "Chell family-only with unrelated product is unrelated"

make_dmi related-lars "Lars" "Lars" "Google" "Google_Glados"
FIX_RELATED_LARS="$DMI_FIXTURE"
assert_tier "related" "$FIX_RELATED_LARS" "related Lars product"

make_dmi unrelated-glados-family "Base Board" "Unrelated Product" "QEMU" "Glados"
FIX_UNRELATED_GLADOS_FAMILY="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_GLADOS_FAMILY" "Glados family-only with unrelated product is unrelated"

make_dmi related-glados-product "Base Board" "Glados" "Google" "Unrelated Family"
FIX_RELATED_GLADOS_PRODUCT="$DMI_FIXTURE"
assert_tier "related" "$FIX_RELATED_GLADOS_PRODUCT" "related Glados product"

make_dmi unrelated-qemu "QEMU" "Standard PC (i440FX + PIIX, 1996)" "QEMU" "Standard PC"
FIX_UNRELATED_QEMU="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_QEMU" "unrelated QEMU"

make_dmi unrelated-vmware "VMware" "VMware Virtual Platform" "VMware, Inc." "VMware"
FIX_UNRELATED_VMWARE="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_VMWARE" "unrelated VMware"

make_dmi unknown-empty "" "" "" ""
FIX_UNKNOWN="$DMI_FIXTURE"
assert_tier "unknown" "$FIX_UNKNOWN" "unknown empty DMI dir"

make_dmi unrelated-lars-board-chell-family "Lars" "Unrelated Product" "QEMU" "Chell"
FIX_UNRELATED_MIXED="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_MIXED" "Lars board + unrelated product + Chell family is unrelated"

make_dmi unrelated-uppercase-board "CHELL" "Unrelated Product" "QEMU" "Unrelated Family"
FIX_UNRELATED_UPPER="$DMI_FIXTURE"
assert_tier "unrelated" "$FIX_UNRELATED_UPPER" "uppercase CHELL board + unrelated product is unrelated"

make_dmi unknown-whitespace "   " " " "  " "   "
FIX_UNKNOWN_WS="$DMI_FIXTURE"
assert_tier "unknown" "$FIX_UNKNOWN_WS" "unknown whitespace-only DMI files"

assert_tier "unknown" "$SANDBOX/dmi-does-not-exist" "unknown nonexistent CROS_DMI_DIR"

make_dmi unknown-empty-files "" "" "" ""
printf '' > "$DMI_FIXTURE/board_name"
printf '' > "$DMI_FIXTURE/product_name"
printf '' > "$DMI_FIXTURE/sys_vendor"
printf '' > "$DMI_FIXTURE/product_family"
FIX_UNKNOWN_FILES="$DMI_FIXTURE"
assert_tier "unknown" "$FIX_UNKNOWN_FILES" "unknown all-empty DMI files"

# Whole-token matching: substrings in other fields/products must not match.
make_dmi unrelated-mitchell-vendor "Standard Board" "Standard PC" "Mitchell Systems" "Standard PC"
FIX_UNRELATED_MITCHELL_VENDOR="$DMI_FIXTURE"
assert_tier "unrelated" "$DMI_FIXTURE" "Mitchell Systems vendor (substring chell) is unrelated"

make_dmi unrelated-g10 "Base Board" "HP Chromebook 13 G10" "HP" "Unrelated Family"
FIX_UNRELATED_G10="$DMI_FIXTURE"
assert_tier "unrelated" "$DMI_FIXTURE" "HP Chromebook 13 G10 is unrelated"

make_dmi unrelated-g1x "Base Board" "HP Chromebook 13 G1x" "HP" "Unrelated Family"
FIX_UNRELATED_G1X="$DMI_FIXTURE"
assert_tier "unrelated" "$DMI_FIXTURE" "HP Chromebook 13 G1x is unrelated"

make_dmi unrelated-chell-vendor "Base Board" "Standard PC" "Chell" "Standard PC"
assert_tier "unrelated" "$DMI_FIXTURE" "vendor-only Chell is unrelated"

make_dmi exact-lars-board-chell-product "Lars" "Chell" "Google" "Glados"
assert_tier "exact" "$DMI_FIXTURE" "Lars board + Chell product + Google + Glados family is exact"

make_dmi exact-chromebook13-hp "Base Board" "Chromebook 13 G1" "HP" "Unrelated Family"
assert_tier "exact" "$DMI_FIXTURE" "Chromebook 13 G1 product + HP vendor is exact"

make_dmi unrelated-chromebook13-google "Base Board" "Chromebook 13 G1" "Google" "Unrelated Family"
assert_tier "unrelated" "$DMI_FIXTURE" "Chromebook 13 G1 product + Google vendor is unrelated"

# HP-family vendor anchoring for the product fallback: the leading
# token(s) decide ("Not HP" is unrelated; "HP Inc" / "Hewlett-Packard
# Inc" are exact, as is bare "HP" above).
make_dmi unrelated-chromebook13-not-hp "Base Board" "Chromebook 13 G1" "Not HP" "Unrelated Family"
assert_tier "unrelated" "$DMI_FIXTURE" "Chromebook 13 G1 product + Not HP vendor is unrelated (hp is not the leading token)"

make_dmi exact-chromebook13-hp-inc "Base Board" "Chromebook 13 G1" "HP Inc" "Unrelated Family"
assert_tier "exact" "$DMI_FIXTURE" "Chromebook 13 G1 product + HP Inc vendor is exact (leading hp token)"

make_dmi exact-chromebook13-hewlett-inc "Base Board" "Chromebook 13 G1" "Hewlett-Packard Inc" "Unrelated Family"
assert_tier "exact" "$DMI_FIXTURE" "Chromebook 13 G1 product + Hewlett-Packard Inc vendor is exact (leading hewlett packard tokens)"

make_dmi exact-chell-board-empty-product "Chell" "" "Google" "Google_Glados"
assert_tier "exact" "$DMI_FIXTURE" "Chell board + empty product is exact"

make_dmi related-chell-board-lars-product "Chell" "Lars" "Google" "Glados"
assert_tier "related" "$DMI_FIXTURE" "Chell board + Lars product is related (product decides)"

make_dmi related-lars-product-chell-family "Base Board" "Lars" "Google" "Chell"
FIX_RELATED_LARS_CHELL_FAMILY="$DMI_FIXTURE"
assert_tier "related" "$DMI_FIXTURE" "Lars product + Chell family is related (family ignored)"

make_dmi unknown-chell-family-only "" "" "" "Chell"
assert_tier "unknown" "$DMI_FIXTURE" "Chell family with empty identity is unknown"

make_dmi unknown-google-vendor-only "" "" "Google" ""
assert_tier "unknown" "$DMI_FIXTURE" "Google vendor-only is unknown"

make_dmi unknown-base-board-only "Base Board" "" "" ""
assert_tier "unknown" "$DMI_FIXTURE" "Base Board only is unknown"

make_dmi exact-padded-upper "Base Board" "  CHELL  " "Google" ""
assert_tier "exact" "$DMI_FIXTURE" "padded uppercase CHELL product is exact (normalised)"

make_dmi exact-hyphenated-g1 "Base Board" "hp-chromebook-13-g1" "HP" ""
assert_tier "exact" "$DMI_FIXTURE" "hyphenated hp-chromebook-13-g1 product is exact (normalised)"

make_dmi unrelated-chella "Base Board" "Chella" "Google" ""
assert_tier "unrelated" "$DMI_FIXTURE" "Chella product is unrelated (whole token)"

make_dmi unrelated-mitchell-product "Base Board" "Mitchell" "Mitchell Systems" ""
FIX_UNRELATED_MITCHELL_PRODUCT="$DMI_FIXTURE"
assert_tier "unrelated" "$DMI_FIXTURE" "Mitchell product is unrelated (whole token)"

make_dmi unrelated-multiline-product "Base Board" "Standard PC" "Google" ""
printf 'Standard PC\nChell\n' > "$DMI_FIXTURE/product_name"
assert_tier "unrelated" "$DMI_FIXTURE" "multi-line product (first line Standard PC, then Chell) is unrelated"

make_dmi unrelated-chell-lars-product "Base Board" "Chell Lars" "Google" ""
assert_tier "unrelated" "$DMI_FIXTURE" "Chell Lars product is unrelated (intra-field conflict)"

# The full HP sequence is vendor-gated like the bare sequence: it is
# exact only as a product with an HP-family vendor (see the exact HP /
# Hewlett asserts above), never on vendor, board, or casing alone.
make_dmi unrelated-hp-g1-google "Base Board" "HP Chromebook 13 G1" "Google" ""
assert_tier "unrelated" "$DMI_FIXTURE" "full HP G1 product + Google vendor is unrelated (vendor-gated sequence)"

make_dmi unrelated-hp-g1-empty-vendor "Base Board" "HP Chromebook 13 G1" "" ""
assert_tier "unrelated" "$DMI_FIXTURE" "full HP G1 product + empty vendor is unrelated (vendor-gated sequence)"

make_dmi unrelated-hp-g1-board "HP Chromebook 13 G1" "" "HP" ""
assert_tier "unrelated" "$DMI_FIXTURE" "HP G1 board + empty product + HP vendor is unrelated (board gets no vendor fallback)"

make_dmi unrelated-hp-g1-lars-conflict "Base Board" "HP Chromebook 13 G1 Lars" "HP" ""
assert_tier "unrelated" "$DMI_FIXTURE" "HP G1 Lars product + HP vendor is unrelated (intra-field conflict)"

# Generic placeholder products are none-class, so the board decides.
make_dmi exact-chell-board-not-specified "Chell" "Not Specified" "Google" ""
assert_tier "exact" "$DMI_FIXTURE" "Chell board + Not Specified product is exact (none-class fallback)"

make_dmi exact-chell-board-base-board-product "Chell" "Base Board" "Google" ""
assert_tier "exact" "$DMI_FIXTURE" "Chell board + Base Board product is exact (none-class fallback)"

# Locking fixtures: a Chell product token is exact regardless of vendor.
make_dmi exact-chell-qemu-vendor "Base Board" "Chell" "QEMU" ""
assert_tier "exact" "$DMI_FIXTURE" "Chell product + QEMU vendor is exact (vendor-agnostic)"

make_dmi unrelated-qemu-chell-family "QEMU" "Standard PC (i440FX + PIIX, 1996)" "QEMU" "Chell"
FIX_UNRELATED_QEMU_CHELL_FAMILY="$DMI_FIXTURE"
assert_tier "unrelated" "$DMI_FIXTURE" "QEMU product + Chell family is unrelated (family ignored)"

# Dratini is not a Chell tier match, but pairs with Google for keyboards.
make_dmi unrelated-dratini-google "Dratini" "Dratini" "Google" "Hatch"
FIX_UNRELATED_DRATINI_GOOGLE="$DMI_FIXTURE"
assert_tier "unrelated" "$DMI_FIXTURE" "Dratini product + Google vendor is unrelated tier"
assert_keyboard_hwdb 0 "$FIX_UNRELATED_DRATINI_GOOGLE" "Dratini product + Google vendor pair applies"

# check_dmi_board compat wrapper: rc 0 for exact+related, rc 1 otherwise.
assert_check_rc 0 "$FIX_EXACT_CANONICAL" "compat exact rc0"
assert_check_rc 0 "$FIX_RELATED_LARS" "compat related rc0"
assert_check_rc 1 "$FIX_UNRELATED_QEMU" "compat unrelated rc1"
assert_check_rc 1 "$FIX_UNKNOWN" "compat unknown rc1"
assert_check_rc 1 "$FIX_UNRELATED_CHELL_BOARD" "compat Chell-board-only rc1"

# ---------------------------------------------------------------------------
# 2. Mutation gate (syscheck_require_mutation_allowed)
# ---------------------------------------------------------------------------

# Fixture DMI is a simulated source, so even an exact-tier fixture is not
# verified hardware: real mutations need the explicit opt-in (rc 1 below),
# while DRY_RUN preview and --allow-unverified still pass.
assert_require 1 "$FIX_EXACT_CANONICAL" power "" 0 0 "exact fixture (simulated) power blocked without opt-in"
assert_require 0 "$FIX_EXACT_CANONICAL" power "" 0 1 "exact fixture (simulated) power allowed with opt-in env"
assert_require 0 "$FIX_EXACT_CANONICAL" power "" 1 0 "exact fixture (simulated) power allowed in DRY_RUN"
assert_require 1 "$FIX_EXACT_HP" audio "" 0 0 "exact HP fixture (simulated) audio blocked without opt-in"
assert_require 0 "$FIX_EXACT_HP" audio "" 0 1 "exact HP fixture (simulated) audio allowed with opt-in env"
assert_require 1 "$FIX_RELATED_LARS" power "" 0 0 "related power blocked without opt-in"
assert_require 0 "$FIX_RELATED_LARS" power "" 0 1 "related power allowed with opt-in env"
assert_require 0 "$FIX_RELATED_LARS" power "" 1 0 "related power allowed in DRY_RUN"
assert_require 1 "$FIX_RELATED_LARS" keyboard allow-keyboard-hwdb 0 0 "simulated keyboard pair blocked despite hwdb policy"
assert_require 1 "$FIX_RELATED_GLADOS_PRODUCT" keyboard "" 0 0 "related keyboard without policy blocked"
assert_require 1 "$FIX_UNRELATED_QEMU" keyboard allow-keyboard-hwdb 0 0 "unrelated keyboard blocked despite hwdb policy"
assert_require 1 "$FIX_RELATED_LARS" keyboard allow-related 0 0 "legacy allow-related policy fails closed"
assert_require 1 "$FIX_UNRELATED_QEMU" power "" 0 0 "unrelated power blocked"
assert_require 0 "$FIX_UNRELATED_QEMU" power "" 0 1 "unrelated power allowed with opt-in env"
assert_require 0 "$FIX_UNRELATED_VMWARE" ec "" 1 0 "unrelated ec allowed in DRY_RUN"
assert_require 1 "$FIX_UNKNOWN" power "" 0 0 "unknown power blocked"
assert_require 0 "$FIX_UNKNOWN" graphics "" 0 1 "unknown graphics allowed with opt-in env"
assert_require 0 "$FIX_UNKNOWN_FILES" audio "" 1 0 "unknown (empty files) audio allowed in DRY_RUN"
assert_require 1 "$FIX_RELATED_LARS" power bogus-policy 0 0 "unknown policy fails closed (exact-only)"

# Gate rc for the whole-token / family-only traps (all simulated, no opt-in).
assert_require 1 "$FIX_UNRELATED_MITCHELL_VENDOR" power "" 0 0 "Mitchell vendor power blocked without opt-in"
assert_require 1 "$FIX_UNRELATED_MITCHELL_PRODUCT" power "" 0 0 "Mitchell product power blocked without opt-in"
assert_require 1 "$FIX_UNRELATED_G10" power "" 0 0 "G10 power blocked without opt-in"
assert_require 1 "$FIX_UNRELATED_G1X" power "" 0 0 "G1x power blocked without opt-in"
assert_require 1 "$FIX_RELATED_LARS_CHELL_FAMILY" power "" 0 0 "Lars product + Chell family power blocked without opt-in"
assert_require 1 "$FIX_RELATED_LARS_CHELL_FAMILY" keyboard allow-keyboard-hwdb 0 0 "Lars product + Chell family keyboard pair blocked on simulated source"
assert_require 1 "$FIX_UNRELATED_QEMU_CHELL_FAMILY" power "" 0 0 "QEMU + Chell family power blocked without opt-in"
assert_require 1 "$FIX_UNRELATED_CHELL_BOARD" power "" 0 0 "flipped Chell board + unrelated product power blocked without opt-in"
assert_require 1 "$FIX_UNRELATED_GLADOS_FAMILY" power "" 0 0 "Glados family-only power blocked without opt-in"

# Stubbed real source: the exact tier and the keyboard pair pass without
# opt-in, while unknown/legacy policies still fail closed (exact precedes
# the policy check, so a bogus policy does not block exact hardware).
assert_require_real_source 0 "$FIX_RELATED_LARS" keyboard allow-keyboard-hwdb "Google+Lars keyboard pair allowed on stubbed real source"
assert_require_real_source 1 "$FIX_RELATED_LARS" keyboard allow-related "Google+Lars keyboard legacy allow-related fails closed on stubbed real source"
assert_require_real_source 1 "$FIX_RELATED_LARS" power bogus-policy "related power bogus policy fails closed on stubbed real source"
assert_require_real_source 0 "$FIX_EXACT_CANONICAL" power bogus-policy "exact power bogus policy allowed on stubbed real source (exact precedes policy)"

# Simulated-source helper: only the real /sys/class/dmi/id path is real.
assert_simulated 1 "__UNSET__" "unset CROS_DMI_DIR is real"
assert_simulated 1 "" "empty CROS_DMI_DIR is real"
assert_simulated 1 "/sys/class/dmi/id" "real DMI path is real"
assert_simulated 1 "/sys/class/dmi/id/" "real DMI path with trailing slash is real"
assert_simulated 1 "/sys/class/dmi/id//" "real DMI path with trailing slashes is real"
assert_simulated 0 "$FIX_EXACT_CANONICAL" "fixture dir is simulated"
assert_simulated 0 "$FIX_EXACT_CANONICAL/" "fixture dir with trailing slash is simulated"
assert_simulated 0 "relative/fixture" "relative CROS_DMI_DIR is simulated"

# Simulated gate output: warns SIMULATED, refuses, and never claims the
# fixture DMI was verified; the remedy points at --allow-unverified.
RUN_RC=0
RUN_OUT="$(
    export CROS_DMI_DIR="$FIX_EXACT_CANONICAL"
    export DRY_RUN=0
    export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
    syscheck_require_mutation_allowed power 2>&1
)" || RUN_RC=$?
assert_run_rc 1 "simulated exact fixture blocked without opt-in"
assert_run_contains "SIMULATED" "simulated exact fixture blocked without opt-in"
assert_run_contains "tier: exact" "simulated exact fixture blocked without opt-in"
assert_run_contains "refusing to mutate unverified hardware" "simulated exact fixture blocked without opt-in"
assert_run_contains "fixture/simulated" "simulated exact fixture remedy mentions fixture source"
assert_run_contains "--allow-unverified" "simulated exact fixture remedy mentions opt-in"
assert_run_not_contains "DMI verified" "simulated exact fixture makes no verified claim"

# The keyboard hwdb pair branch is blocked for simulated sources too.
RUN_RC=0
RUN_OUT="$(
    export CROS_DMI_DIR="$FIX_RELATED_LARS"
    export DRY_RUN=0
    export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
    syscheck_require_mutation_allowed keyboard allow-keyboard-hwdb 2>&1
)" || RUN_RC=$?
assert_run_rc 1 "simulated keyboard pair blocked despite hwdb policy"
assert_run_contains "SIMULATED" "simulated keyboard pair blocked despite hwdb policy"
assert_run_not_contains "allowed by component policy" "simulated keyboard pair blocked despite hwdb policy"

# Keyboard hwdb pair helper (direct): vendor+product must match a rule.
make_dmi kb-google-lars "Lars" "Lars" "Google" "Google_Glados"
FIX_KB_GOOGLE_LARS="$DMI_FIXTURE"
assert_keyboard_hwdb 0 "$FIX_KB_GOOGLE_LARS" "Google+Lars pair applies"

make_dmi kb-google-dratini "Dratini" "Dratini" "Google" "Hatch"
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+Dratini pair applies"

make_dmi kb-hp-c640 "Base Board" "HP Pro c640 Chromebook" "HP" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "HP+c640 product pair applies"

make_dmi kb-qemu-glados "Base Board" "Glados" "QEMU" "Glados"
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "QEMU vendor + Glados product pair does not apply"

make_dmi kb-hp-lars "Lars" "Lars" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+Lars pair does not apply"

make_dmi kb-google-unrelated "Base Board" "Unrelated Product" "Google" "Unrelated Family"
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+Unrelated pair does not apply"

# Remaining shipped hwdb rows (keyboard/90-chromebook-keyboard.hwdb L7-15).
make_dmi kb-google-glados "Base Board" "Glados" "Google" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+Glados pair applies"

make_dmi kb-google-hatch "Base Board" "Hatch" "Google" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+Hatch pair applies"

make_dmi kb-google-chell "Base Board" "Chell" "Google" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+Chell pair applies"

make_dmi kb-hp-chell "Base Board" "Chell" "HP" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "HP+Chell pair applies"

make_dmi kb-hp-g1 "Base Board" "HP Chromebook 13 G1" "HP" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "HP+HP Chromebook 13 G1 pair applies"

make_dmi kb-hewlett-chell "Base Board" "Chell" "Hewlett-Packard" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Hewlett-Packard+Chell pair applies"

make_dmi kb-hewlett-g1 "Base Board" "HP Chromebook 13 G1" "Hewlett-Packard" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Hewlett-Packard+HP Chromebook 13 G1 pair applies"

# Vendor anchoring: svn prefix means the leading vendor token(s) decide.
make_dmi kb-not-google-lars "Lars" "Lars" "Not Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Not Google+Lars pair does not apply (google is not the leading token)"

make_dmi kb-hp-google-lars "Lars" "Lars" "HP Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP Google+Lars pair does not apply (first token hp, lars not an HP product)"

make_dmi kb-hewlett-enterprise-c640 "Base Board" "HP Pro c640 Chromebook" "Hewlett Packard Enterprise" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Hewlett Packard Enterprise+c640 pair applies (leading hewlett packard prefix)"

make_dmi kb-hp-bare-g1 "Base Board" "Chromebook 13 G1" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+bare Chromebook 13 G1 pair does not apply (full sequence required)"

# Invalid opt-in spellings are not recognised as "1" (treated as 0).
assert_require 1 "$FIX_EXACT_CANONICAL" power "" 0 true "allow-unverified=true is not recognised"
assert_require 1 "$FIX_EXACT_CANONICAL" power "" 0 01 "allow-unverified=01 is not recognised"
assert_require 1 "$FIX_UNRELATED_QEMU" power "" 0 yes "allow-unverified=yes is not recognised"

RUN_RC=0
RUN_OUT="$(
    export CROS_DMI_DIR="$FIX_UNRELATED_QEMU"
    unset DRY_RUN
    export CROS_ENABLEMENT_ALLOW_UNVERIFIED=true
    syscheck_require_mutation_allowed power 2>&1
)" || RUN_RC=$?
assert_run_rc 1 "invalid ALLOW=true blocked on unrelated"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='true'" "invalid ALLOW=true warns with quoted value"
assert_run_contains "not recognised" "invalid ALLOW=true warns not recognised"

RUN_RC=0
RUN_OUT="$(
    export CROS_DMI_DIR="$FIX_EXACT_CANONICAL"
    export DRY_RUN=true
    unset CROS_ENABLEMENT_ALLOW_UNVERIFIED
    syscheck_require_mutation_allowed power 2>&1
)" || RUN_RC=$?
assert_run_rc 1 "invalid DRY_RUN=true is a real run on simulated exact fixture"
assert_run_contains "DRY_RUN='true'" "invalid DRY_RUN=true warns with quoted value"
assert_run_contains "not recognised" "invalid DRY_RUN=true warns not recognised"

RUN_RC=0
RUN_OUT="$(
    export CROS_DMI_DIR="$FIX_EXACT_CANONICAL"
    export DRY_RUN=0
    export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
    syscheck_require_mutation_allowed power 2>&1
)" || RUN_RC=$?
assert_run_rc 1 "canonical DRY_RUN=0/ALLOW=0 blocked on simulated exact fixture"
assert_run_not_contains "not recognised" "canonical DRY_RUN=0/ALLOW=0 produce no invalid-value warning"

# Gate-before-mutation pattern: a blocked gate must not reach the marker,
# mirroring `syscheck_require_mutation_allowed X || return 1` in installers.
rm -f "$SANDBOX/gate-marker"
(
    export CROS_DMI_DIR="$FIX_UNRELATED_QEMU"
    export DRY_RUN=0
    export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
    if syscheck_require_mutation_allowed power; then
        : > "$SANDBOX/gate-marker"
    fi
) > /dev/null 2>&1
if [ ! -e "$SANDBOX/gate-marker" ]; then
    ok
else
    fail "blocked gate still reached the post-gate marker"
fi

# Fail-closed when the helper itself is missing: source the audio installer
# (its CLI is guarded), remove the helper, and prove install_audio aborts
# before any post-gate step runs.
rm -f "$SANDBOX/missing-helper-marker"
missing_rc=0
(
    # shellcheck source=../audio/install-audio.sh
    source "$REPO_ROOT/audio/install-audio.sh"
    unset -f syscheck_require_mutation_allowed
    check_dmi_board() { :; }
    check_avs_modules_local() { :; }
    check_avs_firmware_local() { :; }
    fix_ucm_fallbacks() { : > "$SANDBOX/missing-helper-marker"; }
    export CROS_DMI_DIR="$FIX_UNRELATED_QEMU"
    export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
    DRY_RUN=0 install_audio
) > /dev/null 2>&1 || missing_rc=$?
if [ "$missing_rc" -ne 0 ]; then
    ok
else
    fail "install_audio with missing syscheck helper should fail closed"
fi
if [ ! -e "$SANDBOX/missing-helper-marker" ]; then
    ok
else
    fail "install_audio with missing syscheck helper reached post-gate steps"
fi

# ---------------------------------------------------------------------------
# 3. Installer integration: --help advertises --allow-unverified everywhere
# ---------------------------------------------------------------------------

for installer in \
    setup.sh \
    power/install-power.sh \
    audio/install-audio.sh \
    ec/install-ec.sh \
    keyboard/install-keyboard.sh \
    scripts/fix-graphics.sh; do
    RUN_OUT="$(bash "$REPO_ROOT/$installer" --help 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "$installer --help"
    assert_run_contains "--allow-unverified" "$installer --help"
done

# ---------------------------------------------------------------------------
# 4. Installer integration: --install --dry-run bypasses the gate (warn only)
#    and --allow-unverified parses. No real mutations are performed.
# ---------------------------------------------------------------------------

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/power/install-power.sh" --install --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "power --install --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "power --install --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/power/install-power.sh" --install --dry-run --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_rc 0 "power --install --dry-run --allow-unverified on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/ec/install-ec.sh" --install --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "ec --install --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "ec --install --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/ec/install-ec.sh" --enable-battery-limit --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "ec --enable-battery-limit --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_KB_GOOGLE_LARS" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --install --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "keyboard --install --dry-run on Google+Lars pair (simulated)"
assert_run_contains "SIMULATED" "keyboard --install --dry-run on Google+Lars pair (simulated)"
assert_run_contains "mutation gate bypassed" "keyboard --install --dry-run on Google+Lars pair (simulated)"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --install --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "keyboard --install --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "keyboard --install --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/audio/install-audio.sh" --install --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "audio --install --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "audio --install --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/scripts/fix-graphics.sh" --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "graphics default --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "graphics default --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "graphics --install-service --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "graphics --install-service --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_EXACT_CANONICAL" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "graphics --install-service --dry-run on exact Chell"
assert_run_contains "tier: exact" "graphics --install-service --dry-run on exact Chell"
assert_run_contains "SIMULATED" "graphics --install-service --dry-run on exact Chell (simulated source)"

# setup.sh preflight in dry-run mode: warns via the gate, then the EC
# installer (world-executable in git) runs its own dry-run install.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/setup.sh" --ec --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "setup --ec --dry-run on unrelated"
assert_run_contains "mutation gate bypassed" "setup --ec --dry-run on unrelated"

# ---------------------------------------------------------------------------
# 5. Diagnostics and rollback stay accessible on unverified hardware:
#    --check paths are advisory (no gate refusal) and --uninstall --dry-run
#    is not gated. (EC/graphics have no --check; graphics runtime paths
#    are covered below.)
# ---------------------------------------------------------------------------

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/power/install-power.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "tier: unrelated" "power --check on unrelated"
assert_run_not_contains "refusing to mutate" "power --check on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "tier: unrelated" "keyboard --check on unrelated"
assert_run_not_contains "refusing to mutate" "keyboard --check on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/audio/install-audio.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "tier: unrelated" "audio --check on unrelated"
assert_run_not_contains "refusing to mutate" "audio --check on unrelated"

for installer in \
    power/install-power.sh \
    audio/install-audio.sh \
    ec/install-ec.sh \
    keyboard/install-keyboard.sh \
    scripts/fix-graphics.sh; do
    RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/$installer" --uninstall --dry-run 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "$installer --uninstall --dry-run on unrelated"
    assert_run_not_contains "refusing to mutate" "$installer --uninstall --dry-run on unrelated"
done

# Graphics runtime paths are exempt from the gate.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/scripts/fix-graphics.sh" --cycle-dpms --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "graphics --cycle-dpms --dry-run on unrelated"
assert_run_not_contains "refusing to mutate" "graphics --cycle-dpms --dry-run on unrelated"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" bash "$REPO_ROOT/scripts/fix-graphics.sh" --cycle-dpms-if-needed --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "graphics --cycle-dpms-if-needed --dry-run on unrelated"
assert_run_not_contains "refusing to mutate" "graphics --cycle-dpms-if-needed --dry-run on unrelated"

# ---------------------------------------------------------------------------
# 6. Blocked-install probes with a stubbed sudo (no real mutations possible:
#    every privileged command goes through the stub, which logs and fails).
#    A gate regression would both change the output/rc and touch the stub.
# ---------------------------------------------------------------------------

mkdir -p "$SANDBOX/bin"
cat > "$SANDBOX/bin/sudo" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${SUDO_STUB_LOG:?SUDO_STUB_LOG unset}"
exit 99
EOF
chmod +x "$SANDBOX/bin/sudo"
[ -x "$SANDBOX/bin/sudo" ] || {
    fail "sudo stub missing or not executable: $SANDBOX/bin/sudo"
    exit 1
}

# 6a. Graphics default install on unrelated DMI must be refused by the gate
# before GRUB/modprobe/service mutations (and before touching sudo at all).
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/graphics-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "graphics default install blocked on unrelated (stubbed sudo)"
assert_run_contains "tier: unrelated" "graphics default install blocked on unrelated (stubbed sudo)"
if [ ! -e "$SANDBOX/graphics-sudo.log" ]; then
    ok
else
    fail "graphics blocked install invoked stubbed sudo: $(cat "$SANDBOX/graphics-sudo.log")"
fi

# 6b. Audio installer in a copy WITHOUT lib/syscheck.sh: --help/--check must
# keep working (tolerant source), while --install fails closed via the
# type -t guard before any post-gate step (stubbed sudo stays untouched).
NOSYSCHECK_COPY="$SANDBOX/copy-without-syscheck"
mkdir -p "$NOSYSCHECK_COPY/lib" "$NOSYSCHECK_COPY/audio/wireplumber" "$NOSYSCHECK_COPY/power/wireplumber"
cp "$REPO_ROOT/lib/logger.sh" "$REPO_ROOT/lib/distro.sh" "$REPO_ROOT/lib/backup.sh" "$NOSYSCHECK_COPY/lib/"
cp "$REPO_ROOT/audio/install-audio.sh" "$NOSYSCHECK_COPY/audio/"
cp "$REPO_ROOT/audio/wireplumber/50-avs-chell.conf" "$NOSYSCHECK_COPY/audio/wireplumber/"
cp "$REPO_ROOT/power/wireplumber/50-disable-suspend.conf" "$NOSYSCHECK_COPY/power/wireplumber/"
if [ ! -e "$NOSYSCHECK_COPY/lib/syscheck.sh" ]; then
    ok
else
    fail "probe setup error: copy unexpectedly contains lib/syscheck.sh"
fi

RUN_OUT="$(bash "$NOSYSCHECK_COPY/audio/install-audio.sh" --help 2>&1)"
RUN_RC=$?
assert_run_rc 0 "audio copy without syscheck --help"
assert_run_contains "--allow-unverified" "audio copy without syscheck --help"

RUN_OUT="$(bash "$NOSYSCHECK_COPY/audio/install-audio.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "AVS Audio Status" "audio copy without syscheck --check"
assert_run_not_contains "syscheck_require_mutation_allowed helper missing" "audio copy without syscheck --check must not hit the install gate"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/audio-copy-sudo.log" bash "$NOSYSCHECK_COPY/audio/install-audio.sh" --install 2>&1)"
RUN_RC=$?
if [ "$RUN_RC" -ne 0 ]; then
    ok
else
    fail "audio copy without syscheck --install should fail closed, got rc 0"
fi
assert_run_contains "syscheck_require_mutation_allowed helper missing" "audio copy without syscheck --install blocked"
if [ ! -e "$SANDBOX/audio-copy-sudo.log" ]; then
    ok
else
    fail "audio blocked install invoked stubbed sudo: $(cat "$SANDBOX/audio-copy-sudo.log")"
fi

# 6c. Missing-syscheck probes (same copy-without-syscheck tree as 6b, other
# libs present): --help/--uninstall --dry-run must keep working for the
# tolerant-source scripts. detect-hardware.sh has no --help switch (it
# ignores args and runs diagnostics), so its probe asserts the diagnostic
# report still runs to completion despite the missing helper.
mkdir -p "$NOSYSCHECK_COPY/power" "$NOSYSCHECK_COPY/ec" "$NOSYSCHECK_COPY/keyboard" "$NOSYSCHECK_COPY/scripts"
cp "$REPO_ROOT/power/install-power.sh" "$NOSYSCHECK_COPY/power/"
cp "$REPO_ROOT/ec/install-ec.sh" "$NOSYSCHECK_COPY/ec/"
cp "$REPO_ROOT/keyboard/install-keyboard.sh" "$NOSYSCHECK_COPY/keyboard/"
cp "$REPO_ROOT/setup.sh" "$NOSYSCHECK_COPY/"
cp "$REPO_ROOT/scripts/detect-hardware.sh" "$NOSYSCHECK_COPY/scripts/"
if [ -e "$NOSYSCHECK_COPY/lib/syscheck.sh" ]; then
    fail "missing-syscheck probes: copy unexpectedly contains lib/syscheck.sh"
fi

for probe in \
    power/install-power.sh \
    ec/install-ec.sh \
    keyboard/install-keyboard.sh \
    setup.sh; do
    RUN_OUT="$(bash "$NOSYSCHECK_COPY/$probe" --help 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "copy without syscheck $probe --help"
    assert_run_contains "--allow-unverified" "copy without syscheck $probe --help"
done

RUN_OUT="$(bash "$NOSYSCHECK_COPY/scripts/detect-hardware.sh" --help 2>&1)"
RUN_RC=$?
assert_run_rc 0 "copy without syscheck detect-hardware.sh --help (runs diagnostics)"
assert_run_contains "Full Diagnostic Report" "copy without syscheck detect-hardware.sh --help (runs diagnostics)"
assert_run_not_contains "refusing to mutate" "copy without syscheck detect-hardware.sh --help (runs diagnostics)"

# EC uninstall has no gate call: it must work (dry-run) with syscheck missing.
RUN_OUT="$(bash "$NOSYSCHECK_COPY/ec/install-ec.sh" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "copy without syscheck ec --uninstall --dry-run"
assert_run_contains "EC utilities removed" "copy without syscheck ec --uninstall --dry-run"
assert_run_not_contains "refusing to mutate" "copy without syscheck ec --uninstall --dry-run"
assert_run_not_contains "syscheck_require_mutation_allowed helper missing" "copy without syscheck ec --uninstall --dry-run"

# 6d. Post-gate interior-failure probes: with the gate passed via explicit
# opt-in (ALLOW=1, DRY_RUN=0 so the install bodies really run past the
# gate), a failing sudo step inside install_ec_tools /
# install_autofix_service must abort the script (rc != 0) and must not
# print the success banner. The dispatches are plain calls (not
# `|| exit`, `if`, or a pipeline) precisely so set -e stays active
# inside those functions; a tested-context dispatch would swallow the
# stub's exit 99, print the banner, and exit 0. DRY_RUN=0 is set
# explicitly so an inherited DRY_RUN=1 cannot turn these into dry-run
# previews, which would never reach sudo.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/ec-postgate-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install 2>&1)"
RUN_RC=$?
if [ "$RUN_RC" -ne 0 ]; then
    ok
else
    fail "ec post-gate sudo failure should abort non-zero, got rc 0 (output: $RUN_OUT)"
fi
assert_run_not_contains "installed successfully" "ec post-gate sudo failure must not print success banner"
if [ -e "$SANDBOX/ec-postgate-sudo.log" ]; then
    ok
else
    fail "ec post-gate probe did not reach stubbed sudo (gate bypass or probe setup broken)"
fi

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/graphics-postgate-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service 2>&1)"
RUN_RC=$?
if [ "$RUN_RC" -ne 0 ]; then
    ok
else
    fail "graphics post-gate sudo failure should abort non-zero, got rc 0 (output: $RUN_OUT)"
fi
assert_run_not_contains "Enabled chell-cdclk-fix.service" "graphics post-gate sudo failure must not print success banner"
if [ -e "$SANDBOX/graphics-postgate-sudo.log" ]; then
    ok
else
    fail "graphics post-gate probe did not reach stubbed sudo (gate bypass or probe setup broken)"
fi

echo ""
echo "syscheck gating tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
