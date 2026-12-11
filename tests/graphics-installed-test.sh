#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/graphics-installed-test.sh - Installed-layout (#39), uninstall
# (#41) and generated-unit ordering (#51 graphics half) tests for
# scripts/fix-graphics.sh.
#
# Hermetic: the worker is tested from isolated copies with no lib/
# directory (and from copies with logger/syscheck but no backup.sh),
# run from cwd=/ with stubbed sudo/gdbus/chvt/fgconsole/sleep first in
# PATH. The sudo stub only logs (and, on a chvt call, rewrites the
# CDCLK fixture to the optimal value), so no real mutation can occur
# even if a guard regresses. Real installs -- sentinel backup/restore,
# hiding the checkout inside a container, GRUB regen stubs, corrupt
# manifest -- are covered by the graphics job in
# .github/workflows/install-smoke.yml. Post-#40 manifest_has_target
# rc=2 semantics are simulated with a stub lib/backup.sh (section 6).
#
# CDCLK fixtures use the CROS_CDCLK_INFO_FILE seam: fixture lines are
# shaped like i915 debugfs ("Current CD clock frequency: N kHz"), with
# $5 parsed by get_cdclk_khz. Low (< 400000) triggers the DPMS cycle,
# optimal (>= 400000) reports already optimal.
#
#   bash tests/graphics-installed-test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GRAPHICS_SCRIPT="$REPO_ROOT/scripts/fix-graphics.sh"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/graphics-installed-test.XXXXXX")"
if [ -z "$SANDBOX" ] || [ ! -d "$SANDBOX" ]; then
    echo "FAIL: could not create sandbox directory (TMPDIR=${TMPDIR:-/tmp})" >&2
    exit 1
fi
trap 'rm -rf "$SANDBOX"' EXIT

# Keep checkout dry-runs hermetic: logs, backups and manifests stay in
# the sandbox even if a dry-run guard regresses.
export LOG_FILE="$SANDBOX/graphics.log"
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

STUB_LOG_FILE="$SANDBOX/stub.log"

# ---------------------------------------------------------------------------
# Stubbed privileged/display tools (log-only sudo, no exec of payload)
# ---------------------------------------------------------------------------

mkdir -p "$SANDBOX/stubbin"
cat > "$SANDBOX/stubbin/sudo" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_LOG:?STUB_LOG unset}"
case "$*" in
    *chvt*)
        # Simulate the VT toggle raising CDCLK so cycle_dpms reaches
        # its log_success branch on the second fixture read.
        if [ -n "${CROS_CDCLK_INFO_FILE:-}" ]; then
            printf 'Current CD clock frequency: 675000 kHz\n' > "$CROS_CDCLK_INFO_FILE"
        fi
        ;;
esac
exit 0
EOF
cat > "$SANDBOX/stubbin/gdbus" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_LOG:?STUB_LOG unset}"
exit 0
EOF
cat > "$SANDBOX/stubbin/chvt" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_LOG:?STUB_LOG unset}"
exit 0
EOF
cat > "$SANDBOX/stubbin/fgconsole" << 'EOF'
#!/bin/sh
printf '1\n'
exit 0
EOF
cat > "$SANDBOX/stubbin/sleep" << 'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$SANDBOX/stubbin/sudo" "$SANDBOX/stubbin/gdbus" "$SANDBOX/stubbin/chvt" "$SANDBOX/stubbin/fgconsole" "$SANDBOX/stubbin/sleep"
for tool in sudo gdbus chvt fgconsole sleep; do
    if [ ! -x "$SANDBOX/stubbin/$tool" ]; then
        echo "FAIL: stub missing or not executable: $SANDBOX/stubbin/$tool" >&2
        exit 1
    fi
done

# ---------------------------------------------------------------------------
# Fixtures and script copies
# ---------------------------------------------------------------------------

LOW_FIXTURE="$SANDBOX/cdclk-low.info"
OPTIMAL_FIXTURE="$SANDBOX/cdclk-optimal.info"

reset_low_fixture() {
    printf 'Current CD clock frequency: 300000 kHz\n' > "$LOW_FIXTURE"
}
printf 'Current CD clock frequency: 675000 kHz\n' > "$OPTIMAL_FIXTURE"

reset_low_fixture
reset_stub_log() {
    rm -f "$STUB_LOG_FILE"
}

# Isolated copy: fix-graphics.sh alone, no lib/ at all (the installed
# /usr/local/bin/chell-cdclk-fix.sh layout from #39).
ISOLATED_ROOT="$SANDBOX/isolated"
ISOLATED_BIN="$ISOLATED_ROOT/bin/chell-cdclk-fix.sh"
mkdir -p "$ISOLATED_ROOT/bin"
cp "$GRAPHICS_SCRIPT" "$ISOLATED_BIN"
if [ -e "$ISOLATED_ROOT/lib" ]; then
    echo "FAIL: isolated setup error: $ISOLATED_ROOT unexpectedly has a lib dir" >&2
    exit 1
fi

# Copy with a custom logger (defines every log_* plus the loaded guard)
# but no syscheck/backup: fallback loggers must NOT override it.
CUSTOM_ROOT="$SANDBOX/custom-logger"
CUSTOM_BIN="$CUSTOM_ROOT/bin/fix-graphics.sh"
mkdir -p "$CUSTOM_ROOT/bin" "$CUSTOM_ROOT/lib"
cp "$GRAPHICS_SCRIPT" "$CUSTOM_BIN"
cat > "$CUSTOM_ROOT/lib/logger.sh" << 'EOF'
_LIB_LOGGER_SH_LOADED=1
log_info() { printf 'CUSTOMLOG info: %s\n' "$*" >&2; }
log_success() { printf 'CUSTOMLOG success: %s\n' "$*" >&2; }
log_warn() { printf 'CUSTOMLOG warn: %s\n' "$*" >&2; }
log_error() { printf 'CUSTOMLOG error: %s\n' "$*" >&2; }
log_dryrun() { printf 'CUSTOMLOG dryrun: %s\n' "$*" >&2; }
log_section() { printf 'CUSTOMLOG section: %s\n' "$*" >&2; }
EOF

# Copy with real logger+syscheck but deliberately no backup.sh: the
# mutation gate passes (exact DMI fixture below) and the backup guard
# in graphics_require_backup_libs must abort before any sudo call.
NOBACKUP_ROOT="$SANDBOX/no-backup"
NOBACKUP_BIN="$NOBACKUP_ROOT/scripts/fix-graphics.sh"
mkdir -p "$NOBACKUP_ROOT/lib" "$NOBACKUP_ROOT/scripts"
cp "$REPO_ROOT/lib/logger.sh" "$REPO_ROOT/lib/syscheck.sh" "$NOBACKUP_ROOT/lib/"
cp "$GRAPHICS_SCRIPT" "$NOBACKUP_BIN"

DMI_EXACT="$SANDBOX/dmi-exact"
mkdir -p "$DMI_EXACT"
printf 'Chell\n' > "$DMI_EXACT/board_name"
printf 'HP Chromebook 13 G1\n' > "$DMI_EXACT/product_name"
printf 'Hewlett-Packard\n' > "$DMI_EXACT/sys_vendor"
printf 'Chell\n' > "$DMI_EXACT/product_family"

# ---------------------------------------------------------------------------
# Assertion helpers (RUN_OUT/RUN_RC from the last run)
# ---------------------------------------------------------------------------

RUN_OUT=""
RUN_RC=0

assert_run_rc() {
    # $1=expected rc $2=label
    if [ "$RUN_RC" -eq "$1" ]; then
        ok
    else
        fail "$2: expected rc $1, got $RUN_RC (output: $RUN_OUT)"
    fi
}

assert_run_nonzero() {
    # $1=label
    if [ "$RUN_RC" -ne 0 ]; then
        ok
    else
        fail "$1: expected nonzero rc, got 0 (output: $RUN_OUT)"
    fi
}

assert_run_contains() {
    # $1=needle $2=label
    if printf '%s' "$RUN_OUT" | grep -qF -- "$1"; then
        ok
    else
        fail "$2: output missing '$1' (output: $RUN_OUT)"
    fi
}

assert_run_not_contains() {
    # $1=needle $2=label
    if printf '%s' "$RUN_OUT" | grep -qF -- "$1"; then
        fail "$2: output unexpectedly contains '$1' (output: $RUN_OUT)"
    else
        ok
    fi
}

assert_stub_absent() {
    # $1=label: the log-only sudo stub must never have been invoked.
    if [ -s "$STUB_LOG_FILE" ]; then
        fail "$1 (stub log: $(cat "$STUB_LOG_FILE"))"
    else
        ok
    fi
}

assert_stub_contains() {
    # $1=needle $2=label
    if [ -f "$STUB_LOG_FILE" ] && grep -qF -- "$1" "$STUB_LOG_FILE"; then
        ok
    else
        fail "$2: stub log missing '$1'"
    fi
}

assert_file_contains() {
    # $1=needle $2=file $3=label
    if grep -qF -- "$1" "$2"; then
        ok
    else
        fail "$3: '$2' missing '$1'"
    fi
}

assert_file_not_contains() {
    # $1=needle $2=file $3=label
    if grep -qF -- "$1" "$2"; then
        fail "$3: '$2' unexpectedly contains '$1'"
    else
        ok
    fi
}

# ---------------------------------------------------------------------------
# 1. Generated unit ordering (#51 graphics half) -- static check here,
#    installed-unit check in the install-smoke container job
# ---------------------------------------------------------------------------

assert_file_contains "After=gdm.service display-manager.service" "$GRAPHICS_SCRIPT" "#51 unit depends on display managers"
assert_file_not_contains "After=gdm.service display-manager.service graphical.target" "$GRAPHICS_SCRIPT" "#51 unit must not order After its own target"
assert_file_contains "WantedBy=graphical.target" "$GRAPHICS_SCRIPT" "#51 unit still WantedBy graphical.target"

# ---------------------------------------------------------------------------
# 2. Isolated worker runtime (#39): zero libs, cwd=/, stubbed tools
# ---------------------------------------------------------------------------

reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_CDCLK_INFO_FILE="$OPTIMAL_FIXTURE" bash "$ISOLATED_BIN" --dry-run --cycle-dpms-if-needed 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated optimal --dry-run --cycle-dpms-if-needed"
assert_run_contains "already optimal" "isolated optimal --dry-run --cycle-dpms-if-needed"
assert_run_not_contains "command not found" "isolated optimal --dry-run --cycle-dpms-if-needed"
assert_stub_absent "isolated optimal dry-run invoked stubbed sudo"

reset_low_fixture
reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_CDCLK_INFO_FILE="$LOW_FIXTURE" bash "$ISOLATED_BIN" --dry-run --cycle-dpms-if-needed 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated low --dry-run --cycle-dpms-if-needed"
assert_run_contains "Would trigger DPMS cycle (cycle-dpms-if-needed)" "isolated low --dry-run --cycle-dpms-if-needed"
assert_run_not_contains "command not found" "isolated low --dry-run --cycle-dpms-if-needed"
assert_stub_absent "isolated low dry-run invoked stubbed sudo"

reset_low_fixture
reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_CDCLK_INFO_FILE="$LOW_FIXTURE" bash "$ISOLATED_BIN" --cycle-dpms-if-needed 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated low --cycle-dpms-if-needed"
assert_run_contains "Attempting DPMS display cycle" "isolated low --cycle-dpms-if-needed"
assert_run_contains "CDCLK successfully raised to 675000 kHz" "isolated low --cycle-dpms-if-needed"
assert_run_not_contains "command not found" "isolated low --cycle-dpms-if-needed"
assert_stub_contains "chvt" "isolated low --cycle-dpms-if-needed VT fallback"

reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_CDCLK_INFO_FILE="$OPTIMAL_FIXTURE" bash "$ISOLATED_BIN" --cycle-dpms-if-needed 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated optimal --cycle-dpms-if-needed"
assert_run_contains "already optimal" "isolated optimal --cycle-dpms-if-needed"
assert_run_not_contains "command not found" "isolated optimal --cycle-dpms-if-needed"
assert_stub_absent "isolated optimal invoked stubbed sudo"

reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$ISOLATED_BIN" --cycle-dpms --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated --cycle-dpms --dry-run"
assert_run_contains "Would trigger DPMS cycle (cycle-dpms)" "isolated --cycle-dpms --dry-run"
assert_run_not_contains "command not found" "isolated --cycle-dpms --dry-run"

RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$ISOLATED_BIN" --help 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated --help"
assert_run_contains "--cycle-dpms-if-needed" "isolated --help"

RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$ISOLATED_BIN" --bogus-option 2>&1)"
RUN_RC=$?
assert_run_rc 2 "isolated unknown option"
assert_run_contains "Unknown option" "isolated unknown option"
assert_run_not_contains "command not found" "isolated unknown option"

# ---------------------------------------------------------------------------
# 3. Fallback loggers are defined ONLY when the real ones are missing
# ---------------------------------------------------------------------------

reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_CDCLK_INFO_FILE="$OPTIMAL_FIXTURE" bash "$CUSTOM_BIN" --dry-run --cycle-dpms-if-needed 2>&1)"
RUN_RC=$?
assert_run_rc 0 "custom-logger optimal --cycle-dpms-if-needed"
assert_run_contains "CUSTOMLOG info:" "custom logger must not be overridden by fallback"
assert_run_not_contains "command not found" "custom-logger optimal --cycle-dpms-if-needed"

# ---------------------------------------------------------------------------
# 4. Mutating paths fail closed without backup.sh (#39/#41), before sudo
# ---------------------------------------------------------------------------

reset_stub_log
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$NOBACKUP_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "no-backup --install-service"
assert_run_contains "lib/backup.sh helpers unavailable" "no-backup --install-service"
assert_run_not_contains "command not found" "no-backup --install-service"
assert_stub_absent "no-backup --install-service invoked stubbed sudo"

reset_stub_log
RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$NOBACKUP_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "no-backup --uninstall"
assert_run_contains "lib/backup.sh helpers unavailable" "no-backup --uninstall"
assert_run_not_contains "command not found" "no-backup --uninstall"
assert_stub_absent "no-backup --uninstall invoked stubbed sudo"

reset_stub_log
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$NOBACKUP_BIN" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "no-backup default install"
assert_run_contains "lib/backup.sh helpers unavailable" "no-backup default install"
assert_stub_absent "no-backup default install invoked stubbed sudo"

# Fully isolated copy: --install-service must fail loudly (syscheck
# helper missing on a clean system, or tier/backup refusal where an
# EC lib dir happens to exist) and never reach sudo or a bare
# "command not found"; --uninstall must hit the backup guard.
reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$ISOLATED_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_nonzero "isolated --install-service"
assert_run_not_contains "command not found" "isolated --install-service"
assert_stub_absent "isolated --install-service invoked stubbed sudo"
if printf '%s' "$RUN_OUT" | grep -qF "helper missing"; then
    ok
elif printf '%s' "$RUN_OUT" | grep -qF "lib/backup.sh helpers unavailable"; then
    ok
elif printf '%s' "$RUN_OUT" | grep -qF "refusing to mutate"; then
    ok
else
    fail "isolated --install-service: expected syscheck/backup refusal, got: $RUN_OUT"
fi

reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$ISOLATED_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "isolated --uninstall"
assert_run_contains "lib/backup.sh helpers unavailable" "isolated --uninstall"
assert_run_not_contains "command not found" "isolated --uninstall"
assert_stub_absent "isolated --uninstall invoked stubbed sudo"

# ---------------------------------------------------------------------------
# 5. Checkout dry-runs stay side-effect free (stubbed sudo untouched)
#    and dry-run uninstall reports the would-regen behaviour (#41)
# ---------------------------------------------------------------------------

reset_stub_log
RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$GRAPHICS_SCRIPT" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "checkout --uninstall --dry-run"
assert_run_contains "Would regenerate GRUB/boot configuration" "checkout --uninstall --dry-run would-regen report"
assert_run_contains "only if NOT manifest-tracked" "checkout --uninstall --dry-run untracked-only removal report"
assert_stub_absent "checkout --uninstall --dry-run invoked stubbed sudo"

reset_stub_log
RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$GRAPHICS_SCRIPT" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "checkout --install-service --dry-run"
assert_run_contains "Would install portable copy" "checkout --install-service --dry-run"
assert_stub_absent "checkout --install-service --dry-run invoked stubbed sudo"

reset_stub_log
RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$GRAPHICS_SCRIPT" --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "checkout default --dry-run"
assert_run_contains "Would install /etc/systemd/system/chell-cdclk-fix.service" "checkout default --dry-run refreshes service"
assert_stub_absent "checkout default --dry-run invoked stubbed sudo"

# ---------------------------------------------------------------------------
# 6. Post-#40 manifest_has_target rc semantics in uninstall (#41 audit):
#    rc 2 (corrupt/malformed record -- possibly another component's,
#    which rollback_component "graphics" would isolate and still
#    succeed) must abort BEFORE rollback/rm/regen, not be treated as
#    untracked. Simulated with a stub lib/backup.sh whose
#    manifest_has_target returns $MANIFEST_HAS_TARGET_RC and whose
#    rollback_component succeeds while logging any call, so the
#    "rollback would have succeeded" hazard is exercised directly.
#    rc 0/1 cases pin the tracked/untracked derivations either side.
# ---------------------------------------------------------------------------

RC2_ROOT="$SANDBOX/rc2-backup"
RC2_BIN="$RC2_ROOT/scripts/fix-graphics.sh"
ROLLBACK_STUB_LOG_FILE="$SANDBOX/rollback-stub.log"
mkdir -p "$RC2_ROOT/scripts" "$RC2_ROOT/lib"
cp "$GRAPHICS_SCRIPT" "$RC2_BIN"
cp "$REPO_ROOT/lib/logger.sh" "$REPO_ROOT/lib/syscheck.sh" "$RC2_ROOT/lib/"
cat > "$RC2_ROOT/lib/backup.sh" << 'EOF'
manifest_has_target() {
    return "${MANIFEST_HAS_TARGET_RC:-1}"
}
rollback_component() {
    printf 'rollback_component %s\n' "$*" >> "${ROLLBACK_STUB_LOG:?ROLLBACK_STUB_LOG unset}"
    return 0
}
backup_file_manifest_aware() {
    return 0
}
manifest_add_entry() {
    return 0
}
manifest_add_service() {
    return 0
}
EOF

reset_rollback_log() {
    rm -f "$ROLLBACK_STUB_LOG_FILE"
}

assert_rollback_absent() {
    # $1=label: stubbed rollback_component must never have been invoked.
    if [ -s "$ROLLBACK_STUB_LOG_FILE" ]; then
        fail "$1 (rollback stub log: $(cat "$ROLLBACK_STUB_LOG_FILE"))"
    else
        ok
    fi
}

assert_rollback_called() {
    # $1=label
    if [ -f "$ROLLBACK_STUB_LOG_FILE" ] && grep -qF "rollback_component graphics" "$ROLLBACK_STUB_LOG_FILE"; then
        ok
    else
        fail "$1: rollback stub log missing 'rollback_component graphics'"
    fi
}

assert_stub_not_contains() {
    # $1=needle $2=label (passes when the stub log is absent, too)
    if [ -f "$STUB_LOG_FILE" ] && grep -qF -- "$1" "$STUB_LOG_FILE"; then
        fail "$2: stub log unexpectedly contains '$1'"
    else
        ok
    fi
}

# rc=2 real uninstall: abort before rollback/rm/regen despite the
# stubbed rollback_component being willing to succeed.
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=2 ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "rc2 simulated --uninstall"
assert_run_contains "manifest corrupt/unreadable" "rc2 simulated --uninstall"
assert_run_contains "cannot determine ownership" "rc2 simulated --uninstall"
assert_run_not_contains "command not found" "rc2 simulated --uninstall"
assert_run_not_contains "Graphics fix uninstalled" "rc2 simulated --uninstall"
assert_stub_absent "rc2 simulated --uninstall invoked stubbed sudo (rm/regen/daemon-reload must not run)"
assert_rollback_absent "rc2 simulated --uninstall invoked stubbed rollback_component"

# rc=2 dry-run preview: warn tracked-status-unknown, make no
# untracked-removal claim, preview rc stays 0, nothing is invoked.
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=2 ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "rc2 simulated --uninstall --dry-run"
assert_run_contains "tracked status unknown" "rc2 simulated --uninstall --dry-run"
assert_run_contains "manifest corrupt/unreadable" "rc2 simulated --uninstall --dry-run"
assert_run_not_contains "only if NOT manifest-tracked" "rc2 simulated --uninstall --dry-run must not claim untracked removal"
assert_stub_absent "rc2 simulated --uninstall --dry-run invoked stubbed sudo"
assert_rollback_absent "rc2 simulated --uninstall --dry-run invoked stubbed rollback_component"

# rc=1 untracked (ba4d059 semantics): rollback runs, the untracked
# rm fallback fires through stubbed sudo, success is reported.
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "rc1 untracked simulated --uninstall"
assert_run_not_contains "manifest corrupt/unreadable" "rc1 untracked simulated --uninstall"
assert_run_contains "Graphics fix uninstalled" "rc1 untracked simulated --uninstall"
assert_rollback_called "rc1 untracked simulated --uninstall"
assert_stub_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "rc1 untracked simulated --uninstall rm fallback"
assert_stub_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "rc1 untracked simulated --uninstall rm fallback"

# rc=0 tracked: rollback runs, NO rm fallback (restored originals
# are preserved), daemon-reload runs, success is reported.
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=0 ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "rc0 tracked simulated --uninstall"
assert_run_not_contains "manifest corrupt/unreadable" "rc0 tracked simulated --uninstall"
assert_run_contains "Graphics fix uninstalled" "rc0 tracked simulated --uninstall"
assert_rollback_called "rc0 tracked simulated --uninstall"
assert_stub_not_contains "rm -f" "rc0 tracked simulated --uninstall must not rm restored originals"
assert_stub_contains "daemon-reload" "rc0 tracked simulated --uninstall"

echo ""
echo "graphics installed-layout tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
