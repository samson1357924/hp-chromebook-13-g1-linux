#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/syscheck-gating-test.sh - Tier matrix and mutation-gate tests for
# lib/syscheck.sh (#42). DMI fixtures are supplied via CROS_DMI_DIR.
#
# Safety: installer coverage is --help, --check, --uninstall --dry-run,
# install --dry-run (gate warns and bypasses by design), the exempt
# graphics --cycle-dpms* --dry-run paths, the section 6 blocked-install
# probes, and the section 7 real-dispatch matrix. Those probes run the
# installers WITHOUT --dry-run, but only with a stubbed sudo first in PATH
# (logs every invocation, exits 99), so no real mutation can occur even if
# the gate regresses: blocked-install probes must refuse before any
# privileged command runs, and the section 6d/7 post-gate probes (gate
# passed via --allow-unverified or ALLOW=1) must abort on the stubbed sudo
# failure without printing the success banner. Successful real installs
# are covered by the container steps in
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
    if [ -n "$vendor" ] && [ -n "$product" ]; then
        printf 'dmi:bvnGoogle:bvr13579:bd01/01/2021:svn%s:pn%s:pvr1.0\n' "$vendor" "$product" > "$DMI_FIXTURE/modalias"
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

assert_keyboard_hwdb_nocasematch() {
    # $1=expected rc (0 = applies, 1 = not) $2=fixture dir $3=label
    # nocasematch is set in the subshell before the call, so it cannot
    # leak to the parent harness.
    local expected="$1" fixture="$2" label="$3" rc=0
    (
        shopt -s nocasematch
        export CROS_DMI_DIR="$fixture"
        syscheck_keyboard_hwdb_applies
    ) > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$expected" ]; then
        ok
    else
        fail "$label: expected syscheck_keyboard_hwdb_applies (nocasematch) rc $expected, got $rc"
    fi
}

assert_require_real_source_nocasematch() {
    # $1=expected rc $2=fixture $3=component $4=policy $5=label
    # Stubbed real source (see assert_require_real_source) plus
    # nocasematch set in the subshell before the gate call.
    local expected="$1" fixture="$2" component="$3" policy="$4" label="$5" rc=0
    (
        shopt -s nocasematch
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
        fail "$label: expected require (stubbed real source, nocasematch) rc $expected, got $rc"
    fi
}

assert_raw_glob_nocasematch() {
    # $1=expected rc $2=raw vendor $3=raw product $4=label
    # Direct raw-glob helper call with nocasematch set before it in a
    # subshell, so the setting cannot leak to the parent harness.
    local expected="$1" vendor="$2" product="$3" label="$4" rc=0
    (
        shopt -s nocasematch
        _syscheck_keyboard_hwdb_raw_glob_matches "dmi:bvnX:bvrX:bdX:svn${vendor}:pn${product}:pvrX"
    ) > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$expected" ]; then
        ok
    else
        fail "$label: expected raw glob (nocasematch) rc $expected, got $rc"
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

assert_run_rc_nonzero() {
    # $1=label (uses RUN_RC from the last installer run)
    if [ "$RUN_RC" -ne 0 ]; then
        ok
    else
        fail "$1: expected non-zero rc, got 0 (output: $RUN_OUT)"
    fi
}

assert_sudo_log_empty() {
    # $1=stub sudo log path $2=label
    if [ ! -s "$1" ]; then
        ok
    else
        fail "$2: stubbed sudo was invoked: $(cat "$1")"
    fi
}

assert_sudo_log_nonempty() {
    # $1=stub sudo log path $2=label
    if [ -s "$1" ]; then
        ok
    else
        fail "$2: stubbed sudo log empty/absent"
    fi
}

assert_sudo_log_nonempty_or_output() {
    # $1=stub sudo log path $2=fallback needle in RUN_OUT $3=label.
    # Some post-gate paths can abort (or complete) before their first
    # sudo call on unusual hosts (missing UCM sources, unsupported distro
    # family, already-configured/elevated graphics state). The fallbacks
    # are post-gate-flow markers, not proof on their own: the graphics-
    # default completion marker ("Graphics configuration and verification
    # completed.") can appear under DRY_RUN or if the gate were deleted,
    # in isolation, so discrimination relies on the conjunction with the
    # allow-message + no-dry-bypass asserts in each probe. The power
    # "Unsupported distribution family" fallback is apparently
    # unreachable via install_power's family case and harmless (the sudo
    # branch fires).
    if [ -s "$1" ]; then
        ok
    elif printf '%s' "$RUN_OUT" | grep -qF -- "$2"; then
        ok
    else
        fail "$3: stubbed sudo log empty/absent and no post-gate fallback marker '$2' (output: $RUN_OUT)"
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
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Hewlett Packard Enterprise+HP Pro c640 Chromebook pair does not apply (space vendor != svnHewlett-Packard*)"

make_dmi kb-hp-bare-g1 "Base Board" "Chromebook 13 G1" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+bare Chromebook 13 G1 pair does not apply (full sequence required)"

# Raw case-sensitive hwdb glob (intersection): the normalised token
# side passes for each pair below, but the shipped case-sensitive hwdb
# glob does not match the untrimmed vendor/product, so rc must be 1.
make_dmi kb-google-lars-lowercase "Base Board" "lars" "Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+lars pair does not apply (raw pn*Lars* is case-sensitive)"

make_dmi kb-google-glados-upper "Base Board" "GLADOS" "Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+GLADOS pair does not apply (raw pn*Glados*/pn*glados* case-sensitive)"

make_dmi kb-google-lars-upper "Base Board" "LARS" "Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+LARS pair does not apply (raw pn*Lars* is case-sensitive)"

make_dmi kb-google-hatch-lowercase "Base Board" "hatch" "Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+hatch pair does not apply (raw pn*Hatch* is case-sensitive)"

make_dmi kb-google-dratini-upper "Base Board" "DRATINI" "Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+DRATINI pair does not apply (raw pn*Dratini*/pn*dratini* case-sensitive)"

make_dmi kb-google-vendor-upper "Base Board" "Lars" "GOOGLE" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "GOOGLE+Lars pair does not apply (raw svnGOOGLE != svnGoogle*)"

make_dmi kb-google-vendor-lower "Base Board" "Lars" "google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "google+Lars pair does not apply (raw svngoogle != svnGoogle*)"

make_dmi kb-hp-c640-upper "Base Board" "C640" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+C640 pair does not apply (raw pn*c640* is case-sensitive)"

make_dmi kb-hp-chell-lowercase "Base Board" "chell" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+chell pair does not apply (HP hwdb has only pn*Chell*)"

make_dmi kb-hp-chell-upper "Base Board" "CHELL" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+CHELL pair does not apply (HP hwdb has only pn*Chell*)"

make_dmi kb-hp-g1-lowercase "Base Board" "hp chromebook 13 g1" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+hp chromebook 13 g1 pair does not apply (raw pn*HP*Chromebook*13*G1* case-sensitive)"

make_dmi kb-hewlett-space-c640 "Base Board" "c640" "Hewlett Packard" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Hewlett Packard+c640 pair does not apply (space vendor != svnHewlett-Packard*)"

# Canonical raw hwdb positives not already covered above (the
# capitalised Google/Chell, Google/Glados and Google/Dratini pairs are
# asserted earlier in this section; the lowercase hwdb arms
# pn*chell*/pn*glados*/pn*dratini* are asserted just below).
make_dmi kb-google-glados-lowercase "Base Board" "glados" "Google" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+glados pair applies (lowercase pn*glados* arm)"

make_dmi kb-google-dratini-lowercase "Base Board" "dratini" "Google" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+dratini pair applies (lowercase pn*dratini* arm)"

make_dmi kb-google-chell-lowercase "Base Board" "chell" "Google" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google+chell pair applies (lowercase pn*chell* arm)"

make_dmi kb-hewlett-c640 "Base Board" "c640" "Hewlett-Packard" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Hewlett-Packard+c640 pair applies"

make_dmi kb-hewlett-hp-pro-c640 "Base Board" "HP Pro c640 Chromebook" "Hewlett-Packard" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Hewlett-Packard+HP Pro c640 Chromebook pair applies"

make_dmi kb-hp-elite-c640 "Base Board" "Elite c640" "HP" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "HP+Elite c640 pair applies"

make_dmi kb-google-inc-lars "Base Board" "Lars" "Google Inc" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Google Inc+Lars pair applies"

make_dmi kb-hp-inc-c640 "Base Board" "c640" "HP Inc" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "HP Inc+c640 pair applies"

make_dmi kb-hewlett-pd-enterprise-elite-c640 "Base Board" "Elite c640" "Hewlett-Packard Enterprise" ""
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "Hewlett-Packard Enterprise+Elite c640 pair applies (hyphen contrast: raw prefix Hewlett-Packard* passes)"

# AND-guard: the raw hwdb glob passes but the normalised whole-token
# side fails, so the intersection must still be rc 1.
make_dmi kb-google-chella "Base Board" "Chella" "Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "Google+Chella pair does not apply (raw pn*Chell* passes but chella is not the chell token)"

make_dmi kb-hp-nospace-g1 "Base Board" "HPChromebook13G1" "HP" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "HP+HPChromebook13G1 pair does not apply (raw HP*Chromebook*13*G1* passes but no hp chromebook 13 g1 token sequence)"

# Raw value handling: untrimmed values reach the raw glob, so a leading
# space fails svn anchoring even though the normalised token passes.
make_dmi kb-google-lars-leading-space "Base Board" "Lars" " Google" ""
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "leading-space Google+Lars pair does not apply (raw svn Google != svnGoogle*)"

# CRLF line endings: only a single trailing CR is stripped, so a CRLF
# canonical pair still applies.
make_dmi kb-google-lars-crlf "Base Board" "Lars" "Google" ""
printf 'Google\r\n' > "$DMI_FIXTURE/sys_vendor"
printf 'Lars\r\n' > "$DMI_FIXTURE/product_name"
printf 'dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnLars:pvr1.0\r\n' > "$DMI_FIXTURE/modalias"
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "CRLF Google+Lars pair applies (single trailing CR stripped)"

# Interior CR is preserved in the raw value (only a trailing CR is
# stripped), so Goo<CR>gle does not match svnGoogle* like the real
# modalias would not.
make_dmi kb-google-lars-interior-cr "Base Board" "Lars" "Google" ""
printf 'Goo\rgle\n' > "$DMI_FIXTURE/sys_vendor"
printf 'dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoo\rgle:pnLars:pvr1.0\n' > "$DMI_FIXTURE/modalias"
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "interior-CR Goo<CR>gle+Lars pair does not apply (interior CR preserved)"

# Acceptance: modalias sourcing (PR #57 R57-04). The raw side now reads
# the kernel modalias from the DMI source and fails closed when it is
# missing or incomplete.
make_dmi kb-modalias-missing "Base Board" "Lars" "Google" ""
rm -f "$DMI_FIXTURE/modalias"
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "missing modalias file -> helper does not apply"

make_dmi kb-modalias-incomplete-colon "Base Board" "Lars" "Google" ""
printf 'dmi:svnGoogle:pnLars:\n' > "$DMI_FIXTURE/modalias"
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "incomplete modalias (no bvn/pvr) -> helper does not apply"

make_dmi kb-modalias-incomplete-bare "Base Board" "Lars" "Google" ""
printf 'dmi:svnGoogle:pnLars\n' > "$DMI_FIXTURE/modalias"
assert_keyboard_hwdb 1 "$DMI_FIXTURE" "incomplete modalias (bare, no bvn/pvr) -> helper does not apply"

make_dmi kb-modalias-full-kernel "Base Board" "Lars" "Google" ""
printf 'dmi:bvnGoogle:bvr13579:bd01/01/2021:svnGoogle:pnLars:pvr1.0:rnLars:rvr1.0:cvnGoogle:ct9:cvr:sku:pfaGoogle_Glados:\n' > "$DMI_FIXTURE/modalias"
assert_keyboard_hwdb 0 "$DMI_FIXTURE" "full kernel-style modalias (trailing fields) -> helper applies for Google/Lars"

# Gate-level (stubbed real source, keyboard allow-keyboard-hwdb, no
# opt-in): helper false blocks the hwdb pair exception; canonical raw
# matches pass; exact-tier pairs pass via the exact branch instead.
make_dmi kb-gate-google-lars-lowercase "Base Board" "lars" "Google" ""
assert_require_real_source 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+lars keyboard gate blocked on stubbed real source (raw case-sensitive)"

make_dmi kb-gate-google-glados-upper "Base Board" "GLADOS" "Google" ""
assert_require_real_source 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+GLADOS keyboard gate blocked on stubbed real source (raw case-sensitive)"

make_dmi kb-gate-google-hatch-lowercase "Base Board" "hatch" "Google" ""
assert_require_real_source 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+hatch keyboard gate blocked on stubbed real source (raw case-sensitive)"

make_dmi kb-gate-google-dratini-upper "Base Board" "DRATINI" "Google" ""
assert_require_real_source 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+DRATINI keyboard gate blocked on stubbed real source (raw case-sensitive)"

make_dmi kb-gate-hp-c640-upper "Base Board" "C640" "HP" ""
assert_require_real_source 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "HP+C640 keyboard gate blocked on stubbed real source (raw case-sensitive)"

make_dmi kb-gate-hewlett-space-enterprise-c640 "Base Board" "HP Pro c640 Chromebook" "Hewlett Packard Enterprise" ""
assert_require_real_source 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Hewlett Packard Enterprise+HP Pro c640 Chromebook keyboard gate blocked on stubbed real source (space vendor != svnHewlett-Packard*)"

make_dmi kb-gate-google-glados-canonical "Base Board" "Glados" "Google" ""
assert_require_real_source 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+Glados keyboard gate allowed on stubbed real source"

make_dmi kb-gate-google-dratini-canonical "Base Board" "Dratini" "Google" ""
assert_require_real_source 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+Dratini keyboard gate allowed on stubbed real source"

make_dmi kb-gate-google-hatch-canonical "Base Board" "Hatch" "Google" ""
assert_require_real_source 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+Hatch keyboard gate allowed on stubbed real source"

make_dmi kb-gate-hewlett-hp-pro-c640 "Base Board" "HP Pro c640 Chromebook" "Hewlett-Packard" ""
assert_require_real_source 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Hewlett-Packard+HP Pro c640 Chromebook keyboard gate allowed on stubbed real source"

make_dmi kb-gate-hp-chell-lowercase "Base Board" "chell" "HP" ""
assert_require_real_source 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "HP+chell keyboard gate allowed via exact branch despite helper false"

make_dmi kb-gate-hp-g1-lowercase "Base Board" "hp chromebook 13 g1" "HP" ""
assert_require_real_source 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "HP+hp chromebook 13 g1 keyboard gate allowed via exact branch despite helper false"

# nocasematch regression: a caller with nocasematch set before the call
# must not make the raw hwdb glob case-insensitive. The raw helper
# forces case-sensitive matching in a subshell, so Google/lars stays
# rc 1 (helper and gate) while canonical Google/Lars stays rc 0.
assert_raw_glob_nocasematch 1 "Google" "lars" "Google+lars raw glob does not apply under nocasematch (case-sensitive)"
assert_raw_glob_nocasematch 0 "Google" "Lars" "Google+Lars raw glob applies under nocasematch (canonical)"

make_dmi kb-nocasematch-google-lars "Base Board" "lars" "Google" ""
assert_keyboard_hwdb_nocasematch 1 "$DMI_FIXTURE" "Google+lars pair does not apply under nocasematch (case-sensitive)"
assert_require_real_source_nocasematch 1 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+lars keyboard gate blocked on stubbed real source under nocasematch (case-sensitive)"

make_dmi kb-nocasematch-google-Lars "Base Board" "Lars" "Google" ""
assert_keyboard_hwdb_nocasematch 0 "$DMI_FIXTURE" "Google+Lars pair applies under nocasematch (canonical)"
assert_require_real_source_nocasematch 0 "$DMI_FIXTURE" keyboard allow-keyboard-hwdb "Google+Lars keyboard gate allowed on stubbed real source under nocasematch (canonical)"

# ---------------------------------------------------------------------------
# 2b. systemd-hwdb cross-check: the helper's raw-glob mirror must agree
#     with the real shipped hwdb (keyboard/90-chromebook-keyboard.hwdb)
#     compiled and queried with systemd-hwdb. Together the canonical
#     non-exact (B) and exact-tier (C) cases below cover all 16 hwdb
#     rows (L7-22), one case per row. The AND-strictness (F) cases show
#     the hwdb substring glob alone is broader than the helper (whole-
#     token side): hwdb returns 10 keys while the helper correctly
#     refuses. Each case counts: helper rc (1), hwdb KEYBOARD_KEY_ line
#     count (1), and — only when the helper actually applies on a
#     non-exact tier — the invariant that the hwdb must return all 10
#     keys (1; exact-tier cases are exempt because exact hardware does
#     not rely on this helper to pass the gate).
# ---------------------------------------------------------------------------

HWDB_ROOT=""
HWDB_XCHECK_SEQ=0

assert_hwdb_crosscheck() {
    # $1=vendor $2=product $3=expected helper rc $4=expected hwdb keys $5=label
    local vendor="$1" product="$2" expected_helper_rc="$3" expected_keys="$4" label="$5"
    local fixture_name fixture tier helper_rc=0 hwdb_out key_count
    HWDB_XCHECK_SEQ=$((HWDB_XCHECK_SEQ + 1))
    fixture_name="hwdb-xcheck-$HWDB_XCHECK_SEQ-$(printf '%s-%s' "$vendor" "$product" | tr -c 'A-Za-z0-9' '-')"
    make_dmi "$fixture_name" "Base Board" "$product" "$vendor" ""
    fixture="$DMI_FIXTURE"
    assert_keyboard_hwdb "$expected_helper_rc" "$fixture" "$label (helper)"
    # Actual helper rc (uncounted second call) gates the invariant
    # below, so a helper that wrongly applies (rc 0) on a case whose
    # hwdb query returns no keys is caught by the invariant as well
    # as by the expected-rc assert above.
    (
        export CROS_DMI_DIR="$fixture"
        syscheck_keyboard_hwdb_applies
    ) > /dev/null 2>&1 || helper_rc=$?
    # Query format mirrors the hardware-configs CI job verbatim;
    # vendor/product form a single argument (spaces included). The
    # query exits 0 with empty output on no match, so assert the
    # KEYBOARD_KEY_ line count, not the rc.
    local modalias
    modalias="$(cat "$fixture/modalias")"
    hwdb_out="$(systemd-hwdb --root="$HWDB_ROOT" query "evdev:atkbd:${modalias}" 2> /dev/null)"
    key_count="$(printf '%s\n' "$hwdb_out" | grep -c '^KEYBOARD_KEY_' || true)"
    if [ "$key_count" -eq "$expected_keys" ]; then
        ok
    else
        fail "$label: expected $expected_keys hwdb KEYBOARD_KEY_ lines, got $key_count"
    fi
    if [ "$helper_rc" -eq 0 ]; then
        tier="$(CROS_DMI_DIR="$fixture" syscheck_dmi_tier)"
        if [ "$tier" != "exact" ]; then
            if [ "$key_count" -eq 10 ]; then
                ok
            else
                fail "$label: helper applies on non-exact tier '$tier' but hwdb keys $key_count != 10 (cross-check invariant)"
            fi
        fi
    fi
}

if ! command -v systemd-hwdb > /dev/null 2>&1; then
    if [ "${CI:-}" = "true" ]; then
        fail "systemd-hwdb required in CI but not found in PATH"
    else
        printf '%s\n' "SKIP: hwdb cross-check not exercised (systemd-hwdb not found; install it to enable this section)"
    fi
else
    HWDB_ROOT="$SANDBOX/hwdb-root"
    mkdir -p "$HWDB_ROOT/etc/udev/hwdb.d"
    cp "$REPO_ROOT/keyboard/90-chromebook-keyboard.hwdb" "$HWDB_ROOT/etc/udev/hwdb.d/"
    hwdb_update_rc=0
    hwdb_update_out="$(systemd-hwdb --root="$HWDB_ROOT" --strict update 2>&1)" || hwdb_update_rc=$?
    # --strict still exits 0 on malformed records, so mirror the
    # hardware-configs CI lint: fail (once, no cascade) on rc != 0
    # or any ignoring/invalid diagnostic.
    if [ "$hwdb_update_rc" -ne 0 ]; then
        fail "systemd-hwdb --strict update failed rc=$hwdb_update_rc: $hwdb_update_out"
    elif printf '%s\n' "$hwdb_update_out" | grep -qiE 'ignoring|invalid'; then
        fail "systemd-hwdb --strict update reported ignoring/invalid records: $hwdb_update_out"
    else
        # B. Canonical non-exact: helper applies (rc 0), hwdb keys 10.
        assert_hwdb_crosscheck "Google" "Lars" 0 10 "hwdb cross-check Google/Lars canonical non-exact"
        assert_hwdb_crosscheck "Google" "Glados" 0 10 "hwdb cross-check Google/Glados canonical non-exact"
        assert_hwdb_crosscheck "Google" "glados" 0 10 "hwdb cross-check Google/glados canonical non-exact"
        assert_hwdb_crosscheck "Google" "Dratini" 0 10 "hwdb cross-check Google/Dratini canonical non-exact"
        assert_hwdb_crosscheck "Google" "dratini" 0 10 "hwdb cross-check Google/dratini canonical non-exact"
        assert_hwdb_crosscheck "Google" "Hatch" 0 10 "hwdb cross-check Google/Hatch canonical non-exact"
        assert_hwdb_crosscheck "HP" "c640" 0 10 "hwdb cross-check HP/c640 canonical non-exact"
        assert_hwdb_crosscheck "HP" "HP Pro c640 Chromebook" 0 10 "hwdb cross-check HP/HP Pro c640 Chromebook canonical non-exact"
        assert_hwdb_crosscheck "Hewlett-Packard" "c640" 0 10 "hwdb cross-check Hewlett-Packard/c640 canonical non-exact"
        assert_hwdb_crosscheck "Hewlett-Packard" "HP Pro c640 Chromebook" 0 10 "hwdb cross-check Hewlett-Packard/HP Pro c640 Chromebook canonical non-exact"

        # C. Exact tier: helper applies (rc 0), hwdb keys 10, invariant exempt.
        assert_hwdb_crosscheck "Google" "Chell" 0 10 "hwdb cross-check Google/Chell exact-tier"
        assert_hwdb_crosscheck "Google" "chell" 0 10 "hwdb cross-check Google/chell exact-tier"
        assert_hwdb_crosscheck "HP" "Chell" 0 10 "hwdb cross-check HP/Chell exact-tier"
        assert_hwdb_crosscheck "Hewlett-Packard" "Chell" 0 10 "hwdb cross-check Hewlett-Packard/Chell exact-tier"
        assert_hwdb_crosscheck "HP" "HP Chromebook 13 G1" 0 10 "hwdb cross-check HP/HP Chromebook 13 G1 exact-tier"
        assert_hwdb_crosscheck "Hewlett-Packard" "HP Chromebook 13 G1" 0 10 "hwdb cross-check Hewlett-Packard/HP Chromebook 13 G1 exact-tier"

        # D. Suffix vendors: leading-token anchoring, helper rc 0, keys 10.
        assert_hwdb_crosscheck "Google Inc" "Lars" 0 10 "hwdb cross-check Google Inc/Lars suffix vendor"
        assert_hwdb_crosscheck "HP Inc" "c640" 0 10 "hwdb cross-check HP Inc/c640 suffix vendor"
        assert_hwdb_crosscheck "Hewlett-Packard Inc" "c640" 0 10 "hwdb cross-check Hewlett-Packard Inc/c640 suffix vendor"

        # A. Counterexamples: helper refuses (rc 1), hwdb keys 0.
        assert_hwdb_crosscheck "Google" "lars" 1 0 "hwdb cross-check Google/lars counterexample"
        assert_hwdb_crosscheck "Google" "GLADOS" 1 0 "hwdb cross-check Google/GLADOS counterexample"
        assert_hwdb_crosscheck "Google" "hatch" 1 0 "hwdb cross-check Google/hatch counterexample"
        assert_hwdb_crosscheck "Google" "DRATINI" 1 0 "hwdb cross-check Google/DRATINI counterexample"
        assert_hwdb_crosscheck "HP" "C640" 1 0 "hwdb cross-check HP/C640 counterexample"
        assert_hwdb_crosscheck "Hewlett Packard Enterprise" "c640" 1 0 "hwdb cross-check Hewlett Packard Enterprise/c640 counterexample"
        assert_hwdb_crosscheck "Hewlett Packard Enterprise" "HP Pro c640 Chromebook" 1 0 "hwdb cross-check Hewlett Packard Enterprise/HP Pro c640 Chromebook counterexample"

        # F. AND-strictness: hwdb substring glob matches (10 keys) but
        # the whole-token side refuses (helper rc 1).
        assert_hwdb_crosscheck "Google" "Chella" 1 10 "hwdb cross-check Google/Chella AND-strictness"
        assert_hwdb_crosscheck "HP" "HP Chromebook 13 G10" 1 10 "hwdb cross-check HP/HP Chromebook 13 G10 AND-strictness"
    fi
fi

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
cp "$REPO_ROOT/scripts/check-s0ix.sh" "$NOSYSCHECK_COPY/scripts/"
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

# check-s0ix.sh is diagnostics-only (its sole syscheck call is
# check_dmi_board || true), so the tolerant source must let it run in a
# copy without lib/syscheck.sh. The missing helper may print
# command-not-found noise for check_dmi_board, hence the tolerant rc:
# reaching the final [4/4] marker proves there was no source-death.
# Stubbed sudo keeps its debugfs mount/cat attempts hermetic.
RUN_OUT="$(PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/s0ix-copy-sudo.log" bash "$NOSYSCHECK_COPY/scripts/check-s0ix.sh" 2>&1)"
RUN_RC=$?
if [ "$RUN_RC" -eq 0 ]; then
    ok
elif printf '%s' "$RUN_OUT" | grep -qF -- "[4/4] S0ix Live Test"; then
    ok
else
    fail "copy without syscheck check-s0ix.sh diagnostics died early (rc $RUN_RC, output: $RUN_OUT)"
fi
assert_run_contains "S0ix (s2idle) Modern Standby Diagnostic" "copy without syscheck check-s0ix.sh diagnostics"
assert_run_contains "[1/4] Supported ACPI Sleep Modes" "copy without syscheck check-s0ix.sh diagnostics"
assert_run_contains "[4/4] S0ix Live Test" "copy without syscheck check-s0ix.sh diagnostics complete"
assert_run_not_contains "refusing to mutate" "copy without syscheck check-s0ix.sh diagnostics"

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

# ---------------------------------------------------------------------------
# 7. Real-dispatch CLI matrix (non-dry, stubbed sudo, fresh log per case):
#    blocked installs must refuse before any privileged command (stub sudo
#    log stays empty/absent and the post-gate marker never appears);
#    opted-in installs (--allow-unverified flag, or ALLOW=1) must pass the
#    gate without DRY_RUN masking and reach a post-gate step (stub sudo
#    logs and exits 99, so rc is unconstrained there); diagnostics and the
#    exempt graphics runtime path must stay reachable. Every run pins
#    DRY_RUN and CROS_ENABLEMENT_ALLOW_UNVERIFIED explicitly (hermetic),
#    except the invalid-value probes in 7c which pin the invalid value.
# ---------------------------------------------------------------------------

# Minimal repo tree for the setup.sh probes (7c positive, 7d blocked): a
# sandbox copy is required because a non-dry setup would otherwise
# chmod +x the real sub-installers in the checkout. Only the files the
# setup modes touch are copied; the copy keeps lib/syscheck.sh.
SETUP_COPY="$SANDBOX/setup-copy"
mkdir -p "$SETUP_COPY/lib" "$SETUP_COPY/audio/wireplumber" "$SETUP_COPY/power/wireplumber" "$SETUP_COPY/ec" "$SETUP_COPY/keyboard" "$SETUP_COPY/scripts"
cp "$REPO_ROOT"/lib/*.sh "$SETUP_COPY/lib/"
cp "$REPO_ROOT/setup.sh" "$SETUP_COPY/"
cp "$REPO_ROOT/audio/install-audio.sh" "$SETUP_COPY/audio/"
cp "$REPO_ROOT/audio/wireplumber/50-avs-chell.conf" "$SETUP_COPY/audio/wireplumber/"
cp "$REPO_ROOT/power/install-power.sh" "$SETUP_COPY/power/"
cp "$REPO_ROOT/power/wireplumber/50-disable-suspend.conf" "$SETUP_COPY/power/wireplumber/"
cp "$REPO_ROOT/ec/install-ec.sh" "$SETUP_COPY/ec/"
cp "$REPO_ROOT/keyboard/install-keyboard.sh" "$REPO_ROOT/keyboard/90-chromebook-keyboard.hwdb" "$SETUP_COPY/keyboard/"
cp "$REPO_ROOT/scripts/fix-graphics.sh" "$REPO_ROOT/scripts/detect-hardware.sh" "$REPO_ROOT/scripts/sysreport.sh" "$SETUP_COPY/scripts/"
if [ -f "$SETUP_COPY/lib/syscheck.sh" ]; then
    ok
else
    fail "setup copy missing lib/syscheck.sh (probe setup broken)"
fi
for sub in keyboard/install-keyboard.sh audio/install-audio.sh power/install-power.sh ec/install-ec.sh scripts/fix-graphics.sh; do
    chmod 0644 "$SETUP_COPY/$sub"
done

assert_setup_mode_644() {
    # $1=path relative to SETUP_COPY $2=label
    local mode
    mode="$(stat -c '%a' "$SETUP_COPY/$1")"
    if [ "$mode" = "644" ]; then
        ok
    else
        fail "$2: expected mode 644 for $1 in setup copy, got $mode"
    fi
}

# 7a. Blocked non-dry installs on the unrelated fixture (DRY_RUN=0,
# ALLOW=0): rc != 0, refusal tier text, stub sudo untouched, and the
# first post-gate marker of each installer absent.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-audio-blocked-sudo.log" bash "$REPO_ROOT/audio/install-audio.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli audio --install blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for audio (tier: unrelated)" "cli audio --install blocked on unrelated"
assert_run_contains "tier: unrelated" "cli audio --install blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-audio-blocked-sudo.log" "cli audio --install blocked on unrelated"
assert_run_not_contains "Preflight: AVS modules" "cli audio --install blocked on unrelated post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-power-blocked-sudo.log" bash "$REPO_ROOT/power/install-power.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli power --install blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for power (tier: unrelated)" "cli power --install blocked on unrelated"
assert_run_contains "tier: unrelated" "cli power --install blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-power-blocked-sudo.log" "cli power --install blocked on unrelated"
assert_run_not_contains "Checking power management packages" "cli power --install blocked on unrelated post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-keyboard-blocked-sudo.log" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli keyboard --install blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for keyboard (tier: unrelated)" "cli keyboard --install blocked on unrelated"
assert_run_contains "tier: unrelated" "cli keyboard --install blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-keyboard-blocked-sudo.log" "cli keyboard --install blocked on unrelated"
assert_run_not_contains "Installing hwdb mapping to" "cli keyboard --install blocked on unrelated post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-blocked-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli ec --install blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec --install blocked on unrelated"
assert_run_contains "tier: unrelated" "cli ec --install blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-ec-blocked-sudo.log" "cli ec --install blocked on unrelated"
assert_run_not_contains "Installing c640-ec-control to" "cli ec --install blocked on unrelated post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-blocked-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli graphics default blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for graphics (tier: unrelated)" "cli graphics default blocked on unrelated"
assert_run_contains "tier: unrelated" "cli graphics default blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-graphics-blocked-sudo.log" "cli graphics default blocked on unrelated"
assert_run_not_contains "Graphics & Display Pipeline Diagnosis" "cli graphics default blocked on unrelated post-gate marker absent"

# 7b. Blocked opt-in-absent variants: graphics --install-service and the
# EC sub-installer entry points (non-dry, no opt-in). The EC dispatch
# runs install_ec_tools first (plain call, set -e), so a gate refusal
# there aborts before the sub-installers are reached.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-service-blocked-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli graphics --install-service blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for graphics (tier: unrelated)" "cli graphics --install-service blocked on unrelated"
assert_run_contains "tier: unrelated" "cli graphics --install-service blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-graphics-service-blocked-sudo.log" "cli graphics --install-service blocked on unrelated"
assert_run_not_contains "Installing Chell CDCLK Auto-Fix Service" "cli graphics --install-service blocked on unrelated post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-battery-blocked-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --enable-battery-limit 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli ec --enable-battery-limit blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec --enable-battery-limit blocked on unrelated"
assert_run_contains "tier: unrelated" "cli ec --enable-battery-limit blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-ec-battery-blocked-sudo.log" "cli ec --enable-battery-limit blocked on unrelated"
assert_run_not_contains "Battery Protection Service & Sleep Hook" "cli ec --enable-battery-limit blocked on unrelated post-gate marker absent"
assert_run_not_contains "Installing c640-ec-control to" "cli ec --enable-battery-limit blocked on unrelated install marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-battery85-blocked-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --battery-limit 85 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli ec --battery-limit 85 blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec --battery-limit 85 blocked on unrelated"
assert_run_contains "tier: unrelated" "cli ec --battery-limit 85 blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-ec-battery85-blocked-sudo.log" "cli ec --battery-limit 85 blocked on unrelated"
assert_run_not_contains "Battery Protection Service & Sleep Hook" "cli ec --battery-limit 85 blocked on unrelated post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-kbd-blocked-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --enable-kbd-follow-idle 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli ec --enable-kbd-follow-idle blocked on unrelated"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec --enable-kbd-follow-idle blocked on unrelated"
assert_run_contains "tier: unrelated" "cli ec --enable-kbd-follow-idle blocked on unrelated"
assert_sudo_log_empty "$SANDBOX/cli-ec-kbd-blocked-sudo.log" "cli ec --enable-kbd-follow-idle blocked on unrelated"
assert_run_not_contains "Enabling optional keyboard backlight follow-screen-dim" "cli ec --enable-kbd-follow-idle blocked on unrelated post-gate marker absent"
assert_run_not_contains "Installing c640-ec-control to" "cli ec --enable-kbd-follow-idle blocked on unrelated install marker absent"

# 7c. Opt-in positives WITHOUT --dry-run masking (DRY_RUN=0 throughout):
# --allow-unverified flag per installer, ALLOW=1 env variants for
# power/ec/graphics, and invalid ALLOW=true/01 values blocked for
# power/ec/graphics. rc is unconstrained where stubbed sudo (exit 99)
# aborts a post-gate step; the allow message must be present and the
# dry-run bypass message absent.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-audio-allow-sudo.log" bash "$REPO_ROOT/audio/install-audio.sh" --install --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; audio allowed on unverified hardware" "cli audio --install --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli audio --install --allow-unverified not dry-run masked"
# Audio acquires its backup-store lock immediately after the mutation
# gate. The generic sudo stub refuses the lock helper, so this case proves
# the CLI opt-in reached the lock attempt; the AVS preflight correctly
# cannot run until that lock is held.
assert_sudo_log_nonempty "$SANDBOX/cli-audio-allow-sudo.log" "cli audio --install --allow-unverified reaches backup lock helper"
if grep -q '^python3 -c ' "$SANDBOX/cli-audio-allow-sudo.log"; then ok; else fail "cli audio --install --allow-unverified lock helper invokes backup-store validation"; fi
assert_run_not_contains "Preflight: AVS modules" "cli audio --install --allow-unverified waits for backup lock"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-power-allow-sudo.log" bash "$REPO_ROOT/power/install-power.sh" --install --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; power allowed on unverified hardware" "cli power --install --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli power --install --allow-unverified not dry-run masked"
assert_run_contains "Checking power management packages" "cli power --install --allow-unverified post-gate marker"
assert_sudo_log_nonempty_or_output "$SANDBOX/cli-power-allow-sudo.log" "Unsupported distribution family" "cli power --install --allow-unverified reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-keyboard-allow-sudo.log" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --install --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; keyboard allowed on unverified hardware" "cli keyboard --install --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli keyboard --install --allow-unverified not dry-run masked"
assert_run_contains "Installing hwdb mapping to" "cli keyboard --install --allow-unverified post-gate marker"
assert_sudo_log_nonempty "$SANDBOX/cli-keyboard-allow-sudo.log" "cli keyboard --install --allow-unverified reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-allow-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; ec allowed on unverified hardware" "cli ec --install --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli ec --install --allow-unverified not dry-run masked"
assert_run_contains "Installing c640-ec-control to" "cli ec --install --allow-unverified post-gate marker"
assert_sudo_log_nonempty "$SANDBOX/cli-ec-allow-sudo.log" "cli ec --install --allow-unverified reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-allow-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; graphics allowed on unverified hardware" "cli graphics default --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli graphics default --allow-unverified not dry-run masked"
assert_run_contains "Graphics & Display Pipeline Diagnosis" "cli graphics default --allow-unverified post-gate marker"
assert_sudo_log_nonempty_or_output "$SANDBOX/cli-graphics-allow-sudo.log" "Graphics configuration and verification completed." "cli graphics default --allow-unverified reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-service-allow-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; graphics allowed on unverified hardware" "cli graphics --install-service --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli graphics --install-service --allow-unverified not dry-run masked"
assert_run_contains "Installing Chell CDCLK Auto-Fix Service" "cli graphics --install-service --allow-unverified post-gate marker"
assert_sudo_log_nonempty "$SANDBOX/cli-graphics-service-allow-sudo.log" "cli graphics --install-service --allow-unverified reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-setup-allow-sudo.log" bash "$SETUP_COPY/setup.sh" --keyboard --allow-unverified 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; keyboard allowed on unverified hardware" "cli setup --keyboard --allow-unverified gate passes"
assert_run_not_contains "mutation gate bypassed" "cli setup --keyboard --allow-unverified not dry-run masked"
assert_run_contains "Installing Chromebook Top-Row Function Keys Mapping" "cli setup --keyboard --allow-unverified post-gate marker"
assert_sudo_log_nonempty "$SANDBOX/cli-setup-allow-sudo.log" "cli setup --keyboard --allow-unverified reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-power-envallow-sudo.log" bash "$REPO_ROOT/power/install-power.sh" --install 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; power allowed on unverified hardware" "cli power --install ALLOW=1 gate passes"
assert_run_not_contains "mutation gate bypassed" "cli power --install ALLOW=1 not dry-run masked"
assert_run_contains "Checking power management packages" "cli power --install ALLOW=1 post-gate marker"
assert_sudo_log_nonempty_or_output "$SANDBOX/cli-power-envallow-sudo.log" "Unsupported distribution family" "cli power --install ALLOW=1 reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-envallow-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; ec allowed on unverified hardware" "cli ec --install ALLOW=1 gate passes"
assert_run_not_contains "mutation gate bypassed" "cli ec --install ALLOW=1 not dry-run masked"
assert_run_contains "Installing c640-ec-control to" "cli ec --install ALLOW=1 post-gate marker"
assert_sudo_log_nonempty "$SANDBOX/cli-ec-envallow-sudo.log" "cli ec --install ALLOW=1 reaches stubbed sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-envallow-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service 2>&1)"
RUN_RC=$?
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 / --allow-unverified; graphics allowed on unverified hardware" "cli graphics --install-service ALLOW=1 gate passes"
assert_run_not_contains "mutation gate bypassed" "cli graphics --install-service ALLOW=1 not dry-run masked"
assert_run_contains "Installing Chell CDCLK Auto-Fix Service" "cli graphics --install-service ALLOW=1 post-gate marker"
assert_sudo_log_nonempty "$SANDBOX/cli-graphics-envallow-sudo.log" "cli graphics --install-service ALLOW=1 reaches stubbed sudo"

# Invalid ALLOW spellings (true/01) are treated as 0: blocked with the
# not-recognised warning, stub sudo untouched, no post-gate marker.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=true PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-power-allowtrue-sudo.log" bash "$REPO_ROOT/power/install-power.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli power --install ALLOW=true blocked"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='true'" "cli power --install ALLOW=true blocked"
assert_run_contains "not recognised" "cli power --install ALLOW=true blocked"
assert_run_contains "refusing to mutate unverified hardware for power (tier: unrelated)" "cli power --install ALLOW=true blocked"
assert_sudo_log_empty "$SANDBOX/cli-power-allowtrue-sudo.log" "cli power --install ALLOW=true blocked"
assert_run_not_contains "Checking power management packages" "cli power --install ALLOW=true post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=01 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-power-allow01-sudo.log" bash "$REPO_ROOT/power/install-power.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli power --install ALLOW=01 blocked"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='01'" "cli power --install ALLOW=01 blocked"
assert_run_contains "not recognised" "cli power --install ALLOW=01 blocked"
assert_run_contains "refusing to mutate unverified hardware for power (tier: unrelated)" "cli power --install ALLOW=01 blocked"
assert_sudo_log_empty "$SANDBOX/cli-power-allow01-sudo.log" "cli power --install ALLOW=01 blocked"
assert_run_not_contains "Checking power management packages" "cli power --install ALLOW=01 post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=true PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-allowtrue-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli ec --install ALLOW=true blocked"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='true'" "cli ec --install ALLOW=true blocked"
assert_run_contains "not recognised" "cli ec --install ALLOW=true blocked"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec --install ALLOW=true blocked"
assert_sudo_log_empty "$SANDBOX/cli-ec-allowtrue-sudo.log" "cli ec --install ALLOW=true blocked"
assert_run_not_contains "Installing c640-ec-control to" "cli ec --install ALLOW=true post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=01 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-allow01-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli ec --install ALLOW=01 blocked"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='01'" "cli ec --install ALLOW=01 blocked"
assert_run_contains "not recognised" "cli ec --install ALLOW=01 blocked"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec --install ALLOW=01 blocked"
assert_sudo_log_empty "$SANDBOX/cli-ec-allow01-sudo.log" "cli ec --install ALLOW=01 blocked"
assert_run_not_contains "Installing c640-ec-control to" "cli ec --install ALLOW=01 post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=true PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-allowtrue-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli graphics --install-service ALLOW=true blocked"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='true'" "cli graphics --install-service ALLOW=true blocked"
assert_run_contains "not recognised" "cli graphics --install-service ALLOW=true blocked"
assert_run_contains "refusing to mutate unverified hardware for graphics (tier: unrelated)" "cli graphics --install-service ALLOW=true blocked"
assert_sudo_log_empty "$SANDBOX/cli-graphics-allowtrue-sudo.log" "cli graphics --install-service ALLOW=true blocked"
assert_run_not_contains "Installing Chell CDCLK Auto-Fix Service" "cli graphics --install-service ALLOW=true post-gate marker absent"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=01 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-allow01-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc_nonzero "cli graphics --install-service ALLOW=01 blocked"
assert_run_contains "CROS_ENABLEMENT_ALLOW_UNVERIFIED='01'" "cli graphics --install-service ALLOW=01 blocked"
assert_run_contains "not recognised" "cli graphics --install-service ALLOW=01 blocked"
assert_run_contains "refusing to mutate unverified hardware for graphics (tier: unrelated)" "cli graphics --install-service ALLOW=01 blocked"
assert_sudo_log_empty "$SANDBOX/cli-graphics-allow01-sudo.log" "cli graphics --install-service ALLOW=01 blocked"
assert_run_not_contains "Installing Chell CDCLK Auto-Fix Service" "cli graphics --install-service ALLOW=01 post-gate marker absent"

# 7d. setup.sh preflight: blocked modes refuse before make_executable
# can chmod any sub-installer in the sandbox copy. The positive
# setup-single probe in 7c chmodded the copy's keyboard installer via
# make_executable, so reset all sub-installer exec bits to 0644 first;
# a blocked run must leave them at 0644.
for sub in keyboard/install-keyboard.sh audio/install-audio.sh power/install-power.sh ec/install-ec.sh scripts/fix-graphics.sh; do
    chmod 0644 "$SETUP_COPY/$sub"
done

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-setup-all-sudo.log" bash "$SETUP_COPY/setup.sh" --all 2>&1)"
RUN_RC=$?
assert_run_rc 1 "cli setup --all blocked on unrelated at preflight"
assert_run_contains "refusing to mutate unverified hardware for setup:all (tier: unrelated)" "cli setup --all blocked on unrelated at preflight"
assert_run_contains "tier: unrelated" "cli setup --all blocked on unrelated at preflight"
assert_sudo_log_empty "$SANDBOX/cli-setup-all-sudo.log" "cli setup --all blocked on unrelated at preflight"
assert_run_not_contains "Starting Complete HP Chromebook 13 G1 Enablement" "cli setup --all blocked on unrelated post-gate marker absent"
assert_setup_mode_644 "keyboard/install-keyboard.sh" "cli setup --all blocked leaves keyboard installer non-executable"
assert_setup_mode_644 "audio/install-audio.sh" "cli setup --all blocked leaves audio installer non-executable"
assert_setup_mode_644 "power/install-power.sh" "cli setup --all blocked leaves power installer non-executable"

# Simulated source blocks the keyboard hwdb pair branch in setup too:
# the Lars pair fixture is related tier, but a fixture DMI can never
# authorise a real mutation without opt-in.
RUN_OUT="$(CROS_DMI_DIR="$FIX_RELATED_LARS" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-setup-kbd-lars-sudo.log" bash "$SETUP_COPY/setup.sh" --keyboard 2>&1)"
RUN_RC=$?
assert_run_rc 1 "cli setup --keyboard blocked on simulated Lars pair"
assert_run_contains "SIMULATED" "cli setup --keyboard blocked on simulated Lars pair"
assert_run_contains "refusing to mutate unverified hardware for keyboard (tier: related)" "cli setup --keyboard blocked on simulated Lars pair"
assert_run_not_contains "allowed by component policy" "cli setup --keyboard blocked on simulated Lars pair pair branch stays blocked"
assert_sudo_log_empty "$SANDBOX/cli-setup-kbd-lars-sudo.log" "cli setup --keyboard blocked on simulated Lars pair"
assert_run_not_contains "Installing Chromebook Top-Row Function Keys Mapping" "cli setup --keyboard blocked on simulated Lars pair post-gate marker absent"
assert_setup_mode_644 "keyboard/install-keyboard.sh" "cli setup --keyboard blocked leaves keyboard installer non-executable"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-setup-audio-sudo.log" bash "$SETUP_COPY/setup.sh" --audio 2>&1)"
RUN_RC=$?
assert_run_rc 1 "cli setup --audio blocked on unrelated at preflight"
assert_run_contains "refusing to mutate unverified hardware for setup:audio (tier: unrelated)" "cli setup --audio blocked on unrelated at preflight"
assert_run_contains "tier: unrelated" "cli setup --audio blocked on unrelated at preflight"
assert_sudo_log_empty "$SANDBOX/cli-setup-audio-sudo.log" "cli setup --audio blocked on unrelated at preflight"
assert_run_not_contains "Installing AVS Audio" "cli setup --audio blocked on unrelated post-gate marker absent"
assert_setup_mode_644 "audio/install-audio.sh" "cli setup --audio blocked leaves audio installer non-executable"

# 7e. Unknown tier (empty DMI fixture): ec --install blocked rc 1.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNKNOWN" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-ec-unknown-sudo.log" bash "$REPO_ROOT/ec/install-ec.sh" --install 2>&1)"
RUN_RC=$?
assert_run_rc 1 "cli ec --install blocked on unknown tier"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unknown)" "cli ec --install blocked on unknown tier"
assert_run_contains "tier: unknown" "cli ec --install blocked on unknown tier"
assert_sudo_log_empty "$SANDBOX/cli-ec-unknown-sudo.log" "cli ec --install blocked on unknown tier"
assert_run_not_contains "Installing c640-ec-control to" "cli ec --install blocked on unknown tier post-gate marker absent"

# 7f. Diagnostics stay reachable on unverified hardware (section 5
# style, now with stubbed sudo): --check reaches a downstream marker
# past check_dmi_board, prints no refusal, and never invokes sudo.
# rc is not asserted here (audio --check may return 0 or 1 depending
# on the host audio stack); the markers prove the path ran.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-power-check-sudo.log" bash "$REPO_ROOT/power/install-power.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "tier: unrelated" "cli power --check on unrelated"
assert_run_contains "Supported mem_sleep modes:" "cli power --check on unrelated downstream marker"
assert_run_not_contains "refusing to mutate" "cli power --check on unrelated no refusal"
assert_sudo_log_empty "$SANDBOX/cli-power-check-sudo.log" "cli power --check on unrelated invokes no sudo"

RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-keyboard-check-sudo.log" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "tier: unrelated" "cli keyboard --check on unrelated"
assert_run_contains "Keyboard hwdb mapping is" "cli keyboard --check on unrelated downstream marker"
assert_run_not_contains "refusing to mutate" "cli keyboard --check on unrelated no refusal"
assert_sudo_log_empty "$SANDBOX/cli-keyboard-check-sudo.log" "cli keyboard --check on unrelated invokes no sudo"

# Pin USER to the current user (and clear SUDO_USER) so the audio
# check's wpctl session probe takes its direct-user branch instead of
# a sudo -u branch; the sudo log must stay empty either way.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-audio-check-sudo.log" SUDO_USER='' USER="$(id -un)" bash "$REPO_ROOT/audio/install-audio.sh" --check 2>&1)"
RUN_RC=$?
assert_run_contains "tier: unrelated" "cli audio --check on unrelated"
assert_run_contains "AVS Kernel Modules:" "cli audio --check on unrelated downstream marker"
assert_run_contains "UCM Fallback Symlinks" "cli audio --check on unrelated downstream marker"
assert_run_not_contains "refusing to mutate" "cli audio --check on unrelated no refusal"
assert_sudo_log_empty "$SANDBOX/cli-audio-check-sudo.log" "cli audio --check on unrelated invokes no sudo"

# Graphics --cycle-dpms is exempt from the gate (runtime path): non-dry
# with stubbed sudo must exit 0 with no refusal and run the DPMS cycle.
# Host-dependent sudo attempt: with no/low CDCLK (e.g. no debugfs i915
# counters, as on a VM) the VT fallback logs a chvt attempt (or gdbus
# when a GDM bus exists); on a host whose CDCLK is already elevated
# and which has no GDM bus, no sudo attempt happens at all and the
# "CDCLK successfully raised" line is the behavioural proof instead.
RUN_OUT="$(CROS_DMI_DIR="$FIX_UNRELATED_QEMU" DRY_RUN=0 CROS_ENABLEMENT_ALLOW_UNVERIFIED=0 PATH="$SANDBOX/bin:$PATH" SUDO_STUB_LOG="$SANDBOX/cli-graphics-cycle-sudo.log" bash "$REPO_ROOT/scripts/fix-graphics.sh" --cycle-dpms 2>&1)"
RUN_RC=$?
assert_run_rc 0 "cli graphics --cycle-dpms non-dry exempt on unrelated"
assert_run_not_contains "refusing to mutate" "cli graphics --cycle-dpms non-dry exempt on unrelated"
assert_run_contains "Attempting DPMS display cycle" "cli graphics --cycle-dpms non-dry exempt on unrelated"
if { [ -f "$SANDBOX/cli-graphics-cycle-sudo.log" ] && grep -qE 'chvt|gdbus' "$SANDBOX/cli-graphics-cycle-sudo.log"; } \
    || printf '%s' "$RUN_OUT" | grep -qF -- "CDCLK successfully raised"; then
    ok
else
    fail "cli graphics --cycle-dpms non-dry exempt on unrelated: no sudo chvt/gdbus attempt and no raised-CDCLK marker (output: $RUN_OUT)"
fi

# 7g. EC sub-gate independence: source a copy of the EC installer with
# only the bottom dispatch case stripped (copy only; the real file is
# untouched), stub install_ec_tools, then call the sub-installers
# directly. Each must gate on its own (rc 1, refusal printed, post-gate
# section absent, stub sudo untouched) even though the top-level
# install dispatch never ran. Sourcing needs `set --` first so the
# installer's own argument loop sees no arguments. The payload files
# the sub-installers check before their first sudo (ec/systemd/** for
# battery; ec/systemd/user/ + power/systemd/user/ service and
# power/kbd-follow-idle.sh for kbd) are copied too, so an ungated
# sub-installer would proceed to the stubbed sudo and fail the
# sudo-empty assert instead of returning early on a missing payload.
EC_SOURCE_COPY="$SANDBOX/ec-source-copy"
mkdir -p "$EC_SOURCE_COPY/ec/systemd/user" "$EC_SOURCE_COPY/lib" "$EC_SOURCE_COPY/power/systemd/user"
cp "$REPO_ROOT"/lib/*.sh "$EC_SOURCE_COPY/lib/"
cp "$REPO_ROOT/ec/install-ec.sh" "$EC_SOURCE_COPY/ec/install-ec.sh"
cp "$REPO_ROOT/ec/systemd/c640-battery-limit.service" "$REPO_ROOT/ec/systemd/c640-ec-sleep.sh" "$EC_SOURCE_COPY/ec/systemd/"
cp "$REPO_ROOT/ec/systemd/user/kbd-backlight-follow-idle.service" "$EC_SOURCE_COPY/ec/systemd/user/"
cp "$REPO_ROOT/power/kbd-follow-idle.sh" "$EC_SOURCE_COPY/power/"
cp "$REPO_ROOT/power/systemd/user/kbd-backlight-follow-idle.service" "$EC_SOURCE_COPY/power/systemd/user/"
sed -i '/^case "\$ACTION" in$/,$d' "$EC_SOURCE_COPY/ec/install-ec.sh"
if grep -q '^enable_kbd_follow_idle()' "$EC_SOURCE_COPY/ec/install-ec.sh"; then
    ok
else
    fail "ec sourced-copy probe setup: enable_kbd_follow_idle missing after strip"
fi
if ! grep -q '^case "$ACTION" in$' "$EC_SOURCE_COPY/ec/install-ec.sh"; then
    ok
else
    fail "ec sourced-copy probe setup: bottom dispatch still present after strip"
fi

RUN_RC=0
RUN_OUT="$(
    (
        export CROS_DMI_DIR="$FIX_UNRELATED_QEMU"
        export DRY_RUN=0
        export CROS_ENABLEMENT_ALLOW_UNVERIFIED=0
        export PATH="$SANDBOX/bin:$PATH"
        export SUDO_STUB_LOG="$SANDBOX/cli-ec-subgate-sudo.log"
        set --
        # shellcheck disable=SC1091 # sandbox copy generated just above; path is not in the checkout
        source "$EC_SOURCE_COPY/ec/install-ec.sh"
        set +e
        install_ec_tools() { return 0; }
        enable_battery_service 85
        batt_rc=$?
        printf 'EC_BATTERY_RC=%s\n' "$batt_rc"
        enable_kbd_follow_idle
        kbd_rc=$?
        printf 'EC_KBD_RC=%s\n' "$kbd_rc"
    ) 2>&1
)" || RUN_RC=$?
assert_run_contains "EC_BATTERY_RC=1" "cli ec sub-gate enable_battery_service independent gate"
assert_run_contains "EC_KBD_RC=1" "cli ec sub-gate enable_kbd_follow_idle independent gate"
assert_run_contains "refusing to mutate unverified hardware for ec (tier: unrelated)" "cli ec sub-gate independent gate refusal"
assert_run_not_contains "Enabling 85% Battery Protection Service" "cli ec sub-gate enable_battery_service post-gate marker absent"
assert_run_not_contains "Enabling optional keyboard backlight follow-screen-dim" "cli ec sub-gate enable_kbd_follow_idle post-gate marker absent"
assert_sudo_log_empty "$SANDBOX/cli-ec-subgate-sudo.log" "cli ec sub-gate independent gate invokes no sudo"

echo ""
echo "syscheck gating tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
