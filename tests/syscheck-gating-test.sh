#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/syscheck-gating-test.sh - Tier matrix and mutation-gate tests for
# lib/syscheck.sh (#42). DMI fixtures are supplied via CROS_DMI_DIR.
#
# Safety: installer coverage is --help, --check, --uninstall --dry-run,
# install --dry-run (gate warns and bypasses by design), the exempt
# graphics --cycle-dpms* --dry-run paths, and the section 6 blocked-install
# probes. Those two probes run graphics/audio WITHOUT --dry-run, but only
# with a stubbed sudo first in PATH (logs every invocation, exits 99), so
# no real mutation can occur even if the gate regresses; the gate must
# refuse before any privileged command runs. Successful real installs are
# covered by the container steps in .github/workflows/install-smoke.yml.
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
# 1. Tier matrix (exact wins across ALL fields, then related)
# ---------------------------------------------------------------------------

make_dmi exact-chell-board "Chell" "Unrelated Product" "QEMU" "Unrelated Family"
FIX_EXACT_CHELL="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_CHELL" "exact Chell board beats unrelated other fields"

make_dmi exact-hp-product "Base Board" "HP Chromebook 13 G1" "HP" "Unrelated Family"
FIX_EXACT_HP="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_HP" "exact HP Chromebook 13 G1 product"

make_dmi exact-hewlett "Base Board" "HP Chromebook 13 G1" "Hewlett-Packard" "Unrelated Family"
FIX_EXACT_HEWLETT="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_HEWLETT" "exact Hewlett-Packard vendor + HP product"

make_dmi exact-chell-family "Base Board" "Unrelated Product" "QEMU" "Chell"
FIX_EXACT_FAMILY="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_FAMILY" "exact Chell family (family list includes chell)"

make_dmi related-lars-board "Lars" "Unrelated Product" "QEMU" "Unrelated Family"
FIX_RELATED_LARS="$DMI_FIXTURE"
assert_tier "related" "$FIX_RELATED_LARS" "related Lars board"

make_dmi related-glados-family "Base Board" "Unrelated Product" "QEMU" "Glados"
FIX_RELATED_GLADOS_FAMILY="$DMI_FIXTURE"
assert_tier "related" "$FIX_RELATED_GLADOS_FAMILY" "related Glados family-only"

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

make_dmi mixed-lars-board-chell-family "Lars" "Unrelated Product" "QEMU" "Chell"
FIX_MIXED_EXACT="$DMI_FIXTURE"
assert_tier "exact" "$FIX_MIXED_EXACT" "mixed fields: Lars board + Chell family is exact (exact-first)"

make_dmi exact-uppercase "CHELL" "Unrelated Product" "QEMU" "Unrelated Family"
FIX_EXACT_UPPER="$DMI_FIXTURE"
assert_tier "exact" "$FIX_EXACT_UPPER" "uppercase CHELL board is exact (case-insensitive)"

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

# check_dmi_board compat wrapper: rc 0 for exact+related, rc 1 otherwise.
assert_check_rc 0 "$FIX_EXACT_CHELL" "compat exact rc0"
assert_check_rc 0 "$FIX_RELATED_LARS" "compat related rc0"
assert_check_rc 1 "$FIX_UNRELATED_QEMU" "compat unrelated rc1"
assert_check_rc 1 "$FIX_UNKNOWN" "compat unknown rc1"

# ---------------------------------------------------------------------------
# 2. Mutation gate (syscheck_require_mutation_allowed)
# ---------------------------------------------------------------------------

assert_require 0 "$FIX_EXACT_CHELL" power "" 0 0 "exact power allowed without opt-in"
assert_require 0 "$FIX_EXACT_HP" audio "" 0 0 "exact HP audio allowed without opt-in"
assert_require 1 "$FIX_RELATED_LARS" power "" 0 0 "related power blocked without opt-in"
assert_require 0 "$FIX_RELATED_LARS" power "" 0 1 "related power allowed with opt-in env"
assert_require 0 "$FIX_RELATED_LARS" power "" 1 0 "related power allowed in DRY_RUN"
assert_require 0 "$FIX_RELATED_LARS" keyboard allow-related 0 0 "related keyboard allowed by policy"
assert_require 1 "$FIX_RELATED_GLADOS_FAMILY" keyboard "" 0 0 "related keyboard without policy blocked"
assert_require 1 "$FIX_UNRELATED_QEMU" keyboard allow-related 0 0 "unrelated keyboard blocked despite related policy"
assert_require 1 "$FIX_UNRELATED_QEMU" power "" 0 0 "unrelated power blocked"
assert_require 0 "$FIX_UNRELATED_QEMU" power "" 0 1 "unrelated power allowed with opt-in env"
assert_require 0 "$FIX_UNRELATED_VMWARE" ec "" 1 0 "unrelated ec allowed in DRY_RUN"
assert_require 1 "$FIX_UNKNOWN" power "" 0 0 "unknown power blocked"
assert_require 0 "$FIX_UNKNOWN" graphics "" 0 1 "unknown graphics allowed with opt-in env"
assert_require 0 "$FIX_UNKNOWN_FILES" audio "" 1 0 "unknown (empty files) audio allowed in DRY_RUN"
assert_require 1 "$FIX_RELATED_LARS" power bogus-policy 0 0 "unknown policy fails closed (exact-only)"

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

RUN_OUT="$(CROS_DMI_DIR="$FIX_RELATED_LARS" bash "$REPO_ROOT/keyboard/install-keyboard.sh" --install --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "keyboard --install --dry-run on related Lars"
assert_run_contains "allowed by component policy" "keyboard --install --dry-run on related Lars"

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

RUN_OUT="$(CROS_DMI_DIR="$FIX_EXACT_CHELL" bash "$REPO_ROOT/scripts/fix-graphics.sh" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "graphics --install-service --dry-run on exact Chell"
assert_run_contains "tier: exact" "graphics --install-service --dry-run on exact Chell"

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

echo ""
echo "syscheck gating tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
