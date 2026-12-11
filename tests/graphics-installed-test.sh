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
# Optional failure injection (section 7): when STUB_SUDO_FAIL_PATTERN
# is set, a sudo line matching it (shell glob, pattern supplied
# unquoted in the case intentionally) exits 1 after logging.
if [ -n "${STUB_SUDO_FAIL_PATTERN:-}" ]; then
    case "$*" in
        $STUB_SUDO_FAIL_PATTERN)
            exit 1
            ;;
    esac
fi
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
cat > "$SANDBOX/stubbin/update-grub" << 'EOF'
#!/bin/sh
printf '%s\n' "update-grub $*" >> "${STUB_LOG:?STUB_LOG unset}"
exit 0
EOF
cat > "$SANDBOX/stubbin/grub-mkconfig" << 'EOF'
#!/bin/sh
printf '%s\n' "grub-mkconfig $*" >> "${STUB_LOG:?STUB_LOG unset}"
exit 0
EOF
cat > "$SANDBOX/stubbin/update-initramfs" << 'EOF'
#!/bin/sh
printf '%s\n' "update-initramfs $*" >> "${STUB_LOG:?STUB_LOG unset}"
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
chmod +x "$SANDBOX/stubbin/sudo" "$SANDBOX/stubbin/gdbus" "$SANDBOX/stubbin/chvt" "$SANDBOX/stubbin/fgconsole" "$SANDBOX/stubbin/sleep" "$SANDBOX/stubbin/update-grub" "$SANDBOX/stubbin/grub-mkconfig" "$SANDBOX/stubbin/update-initramfs"
for tool in sudo gdbus chvt fgconsole sleep update-grub grub-mkconfig update-initramfs; do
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
assert_run_contains "Would preserve untracked" "checkout --uninstall --dry-run untracked preservation report"
assert_run_contains "remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1" "checkout --uninstall --dry-run untracked opt-in report"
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
MANIFEST_DIR="${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}"
MANIFEST_FILE="$MANIFEST_DIR/install-manifest.json"
manifest_has_target() {
    if [ -n "${STUB_STATE_DIR:-}" ] && [ -e "$STUB_STATE_DIR/consumed" ]; then
        return "${CONSUMED_RC:-1}"
    fi
    # Optional per-path overrides (mixed tracked/untracked cases);
    # unset by default, so generic MANIFEST_HAS_TARGET_RC still applies.
    case "$1" in
        *chell-cdclk-fix.sh)
            if [ -n "${MANIFEST_HAS_TARGET_WORKER_RC:-}" ]; then
                return "$MANIFEST_HAS_TARGET_WORKER_RC"
            fi
            ;;
        *chell-cdclk-fix.service)
            if [ -n "${MANIFEST_HAS_TARGET_UNIT_RC:-}" ]; then
                return "$MANIFEST_HAS_TARGET_UNIT_RC"
            fi
            ;;
        */default/grub)
            if [ -n "${MANIFEST_HAS_TARGET_GRUB_RC:-}" ]; then
                return "$MANIFEST_HAS_TARGET_GRUB_RC"
            fi
            ;;
    esac
    if [ -n "${MANIFEST_HAS_TARGET_RC:-}" ]; then
        return "$MANIFEST_HAS_TARGET_RC"
    fi
    return 1
}
rollback_component() {
    printf 'rollback_component %s\n' "$*" >> "${ROLLBACK_STUB_LOG:?ROLLBACK_STUB_LOG unset}"
    local rollback_rc="${ROLLBACK_RC:-0}"
    if [ "$rollback_rc" -eq 0 ] && [ -n "${STUB_STATE_DIR:-}" ]; then
        touch "$STUB_STATE_DIR/consumed"
    fi
    return "$rollback_rc"
}
backup_file_manifest_aware() {
    # Model the real lib: record the target via manifest_add_entry
    # (was_existing from a host -e probe; /usr/local|/etc targets are
    # absent on the test host -> false) and propagate its failure, so
    # ADD_ENTRY_RC=1 aborts at the backup step exactly as in real lib.
    if [ "${BACKUP_RC:-0}" -ne 0 ]; then
        return "${BACKUP_RC:-0}"
    fi
    local existed=0
    if [ -e "$1" ]; then
        existed=1
    fi
    manifest_add_entry "$1" "$2" "$existed" || return 1
    return 0
}
manifest_add_entry() {
    if [ -n "${STUB_LOG:-}" ]; then
        printf 'manifest_add_entry %s\n' "$1" >> "$STUB_LOG"
    fi
    if [ "${ADD_ENTRY_RC:-0}" -ne 0 ]; then
        return "${ADD_ENTRY_RC:-0}"
    fi
    python3 - "$MANIFEST_FILE" "$1" "$2" "$3" << 'PYEOF'
import json, os, sys
mp, target, comp, existed = sys.argv[1:5]
data = {"version": "2.0", "records": [], "services": [], "groups": []}
if os.path.exists(mp):
    try:
        with open(mp) as f:
            data = json.load(f)
    except Exception:
        data = {"version": "2.0", "records": [], "services": [], "groups": []}
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
if not any(r.get("target") == target for r in data["records"]):
    data["records"].append({
        "target": target, "component": comp,
        "was_existing": existed == "1", "backup_path": ""
    })
os.makedirs(os.path.dirname(mp), exist_ok=True)
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp, mp)
PYEOF
    return 0
}
manifest_add_service() {
    if [ -n "${STUB_LOG:-}" ]; then
        printf 'manifest_add_service %s\n' "$1" >> "$STUB_LOG"
    fi
    if [ "${ADD_SERVICE_RC:-0}" -ne 0 ]; then
        return "${ADD_SERVICE_RC:-0}"
    fi
    # Bypass systemctl entirely (Stage 3 adds a systemctl stub):
    # was_enabled/was_active come from STUB_WAS_ENABLED/STUB_WAS_ACTIVE.
    python3 - "$MANIFEST_FILE" "$1" "$2" "${STUB_WAS_ENABLED:-0}" "${STUB_WAS_ACTIVE:-0}" << 'PYEOF'
import json, os, sys
mp, name, comp, enabled, active = sys.argv[1:6]
data = {"version": "2.0", "records": [], "services": [], "groups": []}
if os.path.exists(mp):
    try:
        with open(mp) as f:
            data = json.load(f)
    except Exception:
        data = {"version": "2.0", "records": [], "services": [], "groups": []}
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
if not any(s.get("name") == name and s.get("component") == comp for s in data["services"]):
    data["services"].append({
        "name": name, "component": comp,
        "was_enabled": enabled == "1", "was_active": active == "1"
    })
os.makedirs(os.path.dirname(mp), exist_ok=True)
tmp = mp + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
os.replace(tmp, mp)
PYEOF
    return 0
}
EOF

reset_rollback_log() {
    rm -f "$ROLLBACK_STUB_LOG_FILE"
}

# Section 6/7 state: consumed simulation (a successful stubbed
# rollback touches $RC2_STATE_DIR/consumed, after which
# manifest_has_target reports untracked, mirroring real rollback
# consuming the manifest records) plus the pending-regeneration
# marker under the sandbox manifest dir. Every section 6/7 run
# exports STUB_STATE_DIR="$RC2_STATE_DIR" and every case starts from
# reset_rc2_state (logs truncated initially via the helpers above).
RC2_STATE_DIR="$SANDBOX/rc2-state"
PENDING_REGEN_FILE="$CROS_ENABLEMENT_MANIFEST_DIR/graphics-regen.pending"
mkdir -p "$RC2_STATE_DIR" "$CROS_ENABLEMENT_MANIFEST_DIR"

reset_rc2_state() {
    mkdir -p "$RC2_STATE_DIR" "$CROS_ENABLEMENT_MANIFEST_DIR"
    rm -f "$RC2_STATE_DIR/consumed" "$PENDING_REGEN_FILE"
    reset_stub_log
    reset_rollback_log
}

assert_pending_marker_exists() {
    # $1=label
    if [ -e "$PENDING_REGEN_FILE" ]; then
        ok
    else
        fail "$1: pending regeneration marker missing at $PENDING_REGEN_FILE"
    fi
}

assert_pending_marker_absent() {
    # $1=label
    if [ -e "$PENDING_REGEN_FILE" ]; then
        fail "$1: pending regeneration marker unexpectedly present at $PENDING_REGEN_FILE"
    else
        ok
    fi
}

assert_pending_marker_content() {
    # $1=expected content (sans trailing newline) $2=label
    if [ -f "$PENDING_REGEN_FILE" ] && [ "$(cat "$PENDING_REGEN_FILE")" = "$1" ]; then
        ok
    else
        fail "$2: pending regeneration marker content mismatch at $PENDING_REGEN_FILE"
    fi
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
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "rc2 simulated --uninstall"
assert_run_contains "manifest corrupt/unreadable" "rc2 simulated --uninstall"
assert_run_contains "cannot determine ownership" "rc2 simulated --uninstall"
assert_run_not_contains "command not found" "rc2 simulated --uninstall"
assert_run_not_contains "Graphics fix uninstalled" "rc2 simulated --uninstall"
assert_stub_absent "rc2 simulated --uninstall invoked stubbed sudo (rm/regen/daemon-reload must not run)"
assert_rollback_absent "rc2 simulated --uninstall invoked stubbed rollback_component"
assert_pending_marker_absent "rc2 simulated --uninstall must abort before writing the pending marker"

# rc=2 dry-run preview: warn tracked-status-unknown, make no
# untracked-removal claim, preview rc stays 0, nothing is invoked.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "rc2 simulated --uninstall --dry-run"
assert_run_contains "tracked status unknown" "rc2 simulated --uninstall --dry-run"
assert_run_contains "manifest corrupt/unreadable" "rc2 simulated --uninstall --dry-run"
assert_run_contains "Would preserve untracked" "rc2 simulated --uninstall --dry-run preservation wording"
assert_run_not_contains "only if NOT manifest-tracked" "rc2 simulated --uninstall --dry-run must not claim untracked removal"
assert_stub_absent "rc2 simulated --uninstall --dry-run invoked stubbed sudo"
assert_rollback_absent "rc2 simulated --uninstall --dry-run invoked stubbed rollback_component"

# rc=1 untracked (ba4d059 semantics): rollback runs, untracked
# worker/unit files are PRESERVED by default (never-rm-on-miss,
# #60 P1 -- they may be originals rollback just restored), the
# opt-in/manual-removal warning is printed, daemon-reload still
# runs and success (rc 0) is reported.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "rc1 untracked simulated --uninstall"
assert_run_not_contains "manifest corrupt/unreadable" "rc1 untracked simulated --uninstall"
assert_run_contains "Graphics fix uninstalled" "rc1 untracked simulated --uninstall"
assert_run_contains "CROS_GRAPHICS_REMOVE_UNTRACKED" "rc1 untracked simulated --uninstall opt-in warning"
assert_run_contains "sudo rm -f /usr/local/bin/chell-cdclk-fix.sh /etc/systemd/system/chell-cdclk-fix.service" "rc1 untracked simulated --uninstall manual removal command"
assert_rollback_called "rc1 untracked simulated --uninstall"
assert_stub_not_contains "rm -f" "rc1 untracked simulated --uninstall must preserve untracked files by default"
assert_stub_contains "daemon-reload" "rc1 untracked simulated --uninstall"

# rc=0 tracked: rollback runs, NO rm fallback (restored originals
# are preserved), daemon-reload and GRUB regeneration run, the
# pending marker is cleared, success is reported.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "rc0 tracked simulated --uninstall"
assert_run_not_contains "manifest corrupt/unreadable" "rc0 tracked simulated --uninstall"
assert_run_contains "Graphics fix uninstalled" "rc0 tracked simulated --uninstall"
assert_rollback_called "rc0 tracked simulated --uninstall"
assert_stub_not_contains "rm -f" "rc0 tracked simulated --uninstall must not rm restored originals"
assert_stub_contains "daemon-reload" "rc0 tracked simulated --uninstall"
assert_stub_contains "update-grub" "rc0 tracked simulated --uninstall regenerates GRUB"
assert_pending_marker_absent "rc0 tracked simulated --uninstall"

# ---------------------------------------------------------------------------
# 7. Pending-regeneration marker + never-rm-on-miss (#60 P1): a
#    failed GRUB regeneration on uninstall must survive rollback
#    consuming the manifest records so a retry/second uninstall
#    regenerates instead of rm-ing restored originals as untracked
#    legacy files or skipping regeneration. The stubbed rollback
#    touches $RC2_STATE_DIR/consumed on success, after which
#    manifest_has_target reports untracked (CONSUMED_RC default 1)
#    regardless of MANIFEST_HAS_TARGET_RC. GRUB-tool failure is
#    injected via STUB_SUDO_FAIL_PATTERN='*grub*', which fails both
#    sudo update-grub and sudo grub-mkconfig (graphics_regenerate_grub
#    tries both); update-initramfs still succeeds, so the wrapper rc
#    comes from the GRUB part.
# ---------------------------------------------------------------------------

# (a) Regen-fail uninstall, then retry: run 1 (tracked) fails rc 1
#     with the marker recorded, run 2 (records consumed -> untracked,
#     marker still present) regenerates, preserves the files and
#     clears the marker.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=0 STUB_SUDO_FAIL_PATTERN='*grub*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "7a regen-fail uninstall run 1"
assert_run_contains "NOT regenerated" "7a regen-fail uninstall run 1 recovery wording"
assert_run_contains "pending regeneration is recorded" "7a regen-fail uninstall run 1 pending wording"
assert_rollback_called "7a regen-fail uninstall run 1"
assert_stub_not_contains "rm -f" "7a regen-fail uninstall run 1 must not rm tracked files"
assert_pending_marker_exists "7a regen-fail uninstall run 1"

reset_stub_log
reset_rollback_log
RUN_OUT="$(STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7a retry uninstall run 2 (consumed records, marker present)"
assert_run_contains "Graphics fix uninstalled" "7a retry uninstall run 2"
assert_run_contains "CROS_GRAPHICS_REMOVE_UNTRACKED" "7a retry uninstall run 2 preserves consumed/original files"
assert_rollback_called "7a retry uninstall run 2"
assert_stub_contains "update-grub" "7a retry uninstall run 2 regenerates GRUB from pending marker"
assert_stub_not_contains "rm -f" "7a retry uninstall run 2 must not rm restored originals"
assert_pending_marker_absent "7a retry uninstall run 2 clears marker on regen success"

# (b) Double successful uninstall: run 2 (records consumed ->
#     untracked, no marker) neither removes the restored files nor
#     regenerates GRUB.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7b double uninstall run 1"
assert_stub_contains "update-grub" "7b double uninstall run 1 regenerates GRUB"
assert_pending_marker_absent "7b double uninstall run 1"

reset_stub_log
reset_rollback_log
RUN_OUT="$(STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7b double uninstall run 2 (consumed records)"
assert_run_contains "Graphics fix uninstalled" "7b double uninstall run 2"
assert_stub_not_contains "rm -f" "7b double uninstall run 2 must not rm restored originals"
assert_stub_not_contains "update-grub" "7b double uninstall run 2 must not regenerate GRUB"
assert_stub_not_contains "grub-mkconfig" "7b double uninstall run 2 must not regenerate GRUB"
assert_pending_marker_absent "7b double uninstall run 2"

# (c) Untracked opt-in: preserved without CROS_GRAPHICS_REMOVE_UNTRACKED=1,
#     removed (logged) only with it.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7c untracked uninstall without opt-in"
assert_run_contains "CROS_GRAPHICS_REMOVE_UNTRACKED" "7c untracked uninstall without opt-in"
assert_stub_not_contains "rm -f" "7c untracked uninstall without opt-in must preserve files"

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7c untracked uninstall with opt-in"
assert_run_contains "Graphics fix uninstalled" "7c untracked uninstall with opt-in"
assert_stub_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "7c untracked uninstall with opt-in removes worker"
assert_stub_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "7c untracked uninstall with opt-in removes unit"

# (d) Marker dry-run: a pre-existing marker alone (untracked GRUB)
#     previews regeneration without writing/clearing anything. The
#     needle is unique to the uninstall dry-run pending branch (the
#     else branch says "only if ... is manifest-tracked"; the install
#     dry-run pending line lacks the leading "for"), and the marker
#     is seeded with sentinel content that only a never-write dry-run
#     leaves intact (a rewrite would replace it with "pending").
reset_rc2_state
mkdir -p "$CROS_ENABLEMENT_MANIFEST_DIR"
printf 'keep-me\n' > "$PENDING_REGEN_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7d marker --uninstall --dry-run"
assert_run_contains "for pending regeneration from an earlier failed run" "7d marker --uninstall --dry-run pending-branch report"
assert_run_not_contains "Would regenerate GRUB/boot configuration only if" "7d marker --uninstall --dry-run must not take the else branch"
assert_run_contains "Would preserve untracked" "7d marker --uninstall --dry-run preservation report"
assert_stub_absent "7d marker --uninstall --dry-run invoked stubbed sudo"
assert_rollback_absent "7d marker --uninstall --dry-run invoked stubbed rollback_component"
assert_pending_marker_exists "7d marker --uninstall --dry-run must not clear marker"
assert_pending_marker_content "keep-me" "7d marker --uninstall --dry-run must not rewrite marker"

# (e) Rollback-failure marker survival: tracked GRUB, stubbed
#     rollback_component fails (ROLLBACK_RC=1 passthrough). The
#     uninstall rc propagates the failure, the marker written before
#     rollback survives, and nothing is rm-ed or regenerated.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=0 ROLLBACK_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "7e rollback-fail uninstall propagates rc"
assert_run_contains "Rollback of the graphics component failed" "7e rollback-fail uninstall"
assert_run_not_contains "Graphics fix uninstalled" "7e rollback-fail uninstall"
assert_rollback_called "7e rollback-fail uninstall"
assert_stub_not_contains "rm -f" "7e rollback-fail uninstall must not rm tracked files"
assert_stub_not_contains "update-grub" "7e rollback-fail uninstall must not regenerate GRUB"
assert_stub_not_contains "daemon-reload" "7e rollback-fail uninstall must not daemon-reload"
assert_pending_marker_exists "7e rollback-fail uninstall marker survives rollback failure"

# (f) Opt-in rm-failure continuation: untracked files with
#     CROS_GRAPHICS_REMOVE_UNTRACKED=1, sudo rm -f injected to fail.
#     The run reports rc 1 but still reaches daemon-reload; no GRUB
#     regeneration (GRUB untracked and no pending marker).
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_SUDO_FAIL_PATTERN='*rm -f*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "7f opt-in rm-fail uninstall"
assert_run_contains "Failed to remove untracked" "7f opt-in rm-fail uninstall"
assert_run_not_contains "Graphics fix uninstalled" "7f opt-in rm-fail uninstall"
assert_rollback_called "7f opt-in rm-fail uninstall"
assert_stub_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "7f opt-in rm-fail uninstall attempts worker removal"
assert_stub_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "7f opt-in rm-fail uninstall attempts unit removal"
assert_stub_contains "daemon-reload" "7f opt-in rm-fail uninstall still daemon-reloads after rm failure"
assert_stub_not_contains "update-grub" "7f opt-in rm-fail uninstall must not regenerate GRUB (untracked, no marker)"
assert_pending_marker_absent "7f opt-in rm-fail uninstall"

# (g) Daemon-reload failure continuation: tracked files, sudo
#     daemon-reload injected to fail. The run reports rc 1 but GRUB
#     regeneration is still attempted and, succeeding, clears the
#     marker independent of the daemon-reload outcome.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=0 STUB_SUDO_FAIL_PATTERN='*daemon-reload*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "7g daemon-reload-fail uninstall"
assert_run_contains "systemctl daemon-reload failed after graphics rollback" "7g daemon-reload-fail uninstall"
assert_run_not_contains "Graphics fix uninstalled" "7g daemon-reload-fail uninstall"
assert_rollback_called "7g daemon-reload-fail uninstall"
assert_stub_contains "daemon-reload" "7g daemon-reload-fail uninstall attempts daemon-reload"
assert_stub_contains "update-grub" "7g daemon-reload-fail uninstall still regenerates GRUB"
assert_pending_marker_absent "7g daemon-reload-fail uninstall clears marker on regen success"

# (h) Mixed tracked/untracked summary: worker tracked (possibly
#     just-restored by rollback), unit untracked-preserved. The
#     manual-removal summary must name only the actually-preserved
#     unit path, never the tracked worker.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=1 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7h mixed tracked/untracked --uninstall"
assert_run_contains "Graphics fix uninstalled" "7h mixed tracked/untracked --uninstall"
assert_run_contains "sudo rm -f /etc/systemd/system/chell-cdclk-fix.service" "7h mixed summary names preserved unit"
assert_run_not_contains "sudo rm -f /usr/local/bin/chell-cdclk-fix.sh" "7h mixed summary must not name tracked worker"
assert_rollback_called "7h mixed tracked/untracked --uninstall"
assert_stub_not_contains "rm -f" "7h mixed tracked/untracked --uninstall must not rm files"
assert_stub_contains "update-grub" "7h mixed tracked/untracked --uninstall regenerates GRUB (tracked)"
assert_pending_marker_absent "7h mixed tracked/untracked --uninstall"

# ---------------------------------------------------------------------------
# 8. Install-path hardening (Stage 2): manifest_has_target rc capture
#    on install (forward-compat #54 rc=2=corrupt), service-state
#    snapshot BEFORE the unit overwrite, and failure propagation on
#    worker install / daemon-reload / manifest add_entry. Runs the
#    section-6 stub-lib copy with --install-service; sudo is the
#    log-only stub (STUB_SUDO_FAIL_PATTERN injects failures) and the
#    stub manifest writers append real records to the sandbox JSON.
# ---------------------------------------------------------------------------

MANIFEST_JSON_FILE="$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"

reset_install_state() {
    reset_rc2_state
    rm -f "$MANIFEST_JSON_FILE"
}

# 8.1 rc=2 (corrupt) install: the preflight probe in
#     install_autofix_service aborts before any backup/install
#     mutation -- the stub log stays completely empty.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.1 rc2 --install-service preflight abort"
assert_run_contains "manifest corrupt/unreadable" "8.1 rc2 --install-service"
assert_run_contains "aborting before install" "8.1 rc2 --install-service"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.1 rc2 --install-service must not claim success"
assert_stub_absent "8.1 rc2 --install-service must abort in preflight before any sudo/manifest write"

# 8.2 rc=1 (absent) install proceeds end to end: worker install,
#     manifest records for worker+unit, service-state snapshot,
#     daemon-reload and enable all logged; the sandbox manifest JSON
#     ends with both file records and the service record defaulting
#     to was_enabled=false/was_active=false (stub defaults).
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "8.2 rc1 --install-service proceeds"
assert_run_contains "Enabled chell-cdclk-fix.service" "8.2 rc1 --install-service success"
assert_stub_contains "install -Dm755" "8.2 worker install via sudo"
assert_stub_contains "manifest_add_entry /usr/local/bin/chell-cdclk-fix.sh" "8.2 worker manifest record"
assert_stub_contains "manifest_add_entry /etc/systemd/system/chell-cdclk-fix.service" "8.2 unit manifest record"
assert_stub_contains "cat > '/etc/systemd/system/chell-cdclk-fix.service'" "8.2 unit write via sudo"
assert_stub_contains "systemctl daemon-reload" "8.2 daemon-reload"
assert_stub_contains "systemctl enable chell-cdclk-fix.service" "8.2 enable"
python3 - "$MANIFEST_JSON_FILE" << 'PYEOF'
import json, sys
data = json.load(open(sys.argv[1]))
targets = {r.get("target") for r in data.get("records", [])}
need = {"/usr/local/bin/chell-cdclk-fix.sh", "/etc/systemd/system/chell-cdclk-fix.service"}
sys.exit(0 if need.issubset(targets) else 1)
PYEOF
if [ "$?" -eq 0 ]; then
    ok
else
    fail "8.2 manifest JSON missing worker/unit records"
fi
python3 - "$MANIFEST_JSON_FILE" << 'PYEOF'
import json, sys
data = json.load(open(sys.argv[1]))
svcs = [s for s in data.get("services", []) if s.get("name") == "chell-cdclk-fix.service"]
good = len(svcs) == 1 and svcs[0].get("was_enabled") is False and svcs[0].get("was_active") is False
sys.exit(0 if good else 1)
PYEOF
if [ "$?" -eq 0 ]; then
    ok
else
    fail "8.2 manifest JSON service record mismatch (want one chell-cdclk-fix.service, was_enabled=false, was_active=false)"
fi

# 8.3 Snapshot ordering: manifest_add_service (which cats the
#     pre-existing unit in the real lib) must be logged BEFORE the
#     unit-write sudo line, so state is captured pre-overwrite.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "8.3 snapshot-ordering run"
svc_line="$(grep -n '^manifest_add_service chell-cdclk-fix.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
unit_line="$(grep -n "cat > '/etc/systemd/system/chell-cdclk-fix.service'" "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$svc_line" ] && [ -n "$unit_line" ] && [ "$svc_line" -lt "$unit_line" ]; then
    ok
else
    fail "8.3 service snapshot (line '$svc_line') must precede unit write (line '$unit_line')"
fi

# 8.4 Worker-install failure: aborts before the unit is written and
#     before daemon-reload; no success claim.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*install -Dm755*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.4 worker-install failure aborts"
assert_run_contains "Failed to install /usr/local/bin/chell-cdclk-fix.sh" "8.4 worker-install failure"
assert_stub_not_contains "cat > '/etc/systemd/system/chell-cdclk-fix.service'" "8.4 no unit write after worker-install failure"
assert_stub_not_contains "daemon-reload" "8.4 no daemon-reload after worker-install failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.4 no success after worker-install failure"

# 8.5 Daemon-reload failure: unit write and service snapshot already
#     happened, but enable must not run and no success is claimed.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*daemon-reload*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.5 daemon-reload failure aborts"
assert_run_contains "systemctl daemon-reload failed" "8.5 daemon-reload failure"
assert_stub_contains "manifest_add_service chell-cdclk-fix.service" "8.5 service snapshot recorded before daemon-reload"
assert_stub_contains "cat > '/etc/systemd/system/chell-cdclk-fix.service'" "8.5 unit written before daemon-reload"
assert_stub_contains "systemctl daemon-reload" "8.5 daemon-reload attempted"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "8.5 no enable after daemon-reload failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.5 no success after daemon-reload failure"

# 8.6 add_entry failure (ADD_ENTRY_RC=1 with rc=1 has_target): the
#     stub backup propagates its internal manifest_add_entry
#     failure like the real lib, so the run aborts at the worker
#     backup step -- before sudo install and daemon-reload.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 ADD_ENTRY_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.6 add_entry failure aborts install"
assert_run_contains "Failed to back up/record /usr/local/bin/chell-cdclk-fix.sh" "8.6 add_entry failure surfaces at backup step"
assert_stub_not_contains "install -Dm755" "8.6 no worker install after manifest failure"
assert_stub_not_contains "daemon-reload" "8.6 no daemon-reload after manifest failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.6 no success after manifest failure"

# 8.7 Snapshot-guard failure (ADD_SERVICE_RC=1): the worker is
#     already installed and manifest_add_service is attempted, but
#     the failure aborts before the unit write, daemon-reload and
#     enable -- no success wording is printed.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 ADD_SERVICE_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.7 snapshot-guard failure aborts install"
assert_run_contains "Failed to record chell-cdclk-fix.service state in the manifest; aborting before writing" "8.7 snapshot-guard failure abort message"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.7 no success after snapshot failure"
assert_stub_contains "install -Dm755" "8.7 worker install logged before snapshot failure"
assert_stub_contains "manifest_add_service chell-cdclk-fix.service" "8.7 manifest_add_service attempted"
assert_stub_not_contains "cat > '/etc/systemd/system/chell-cdclk-fix.service'" "8.7 no unit write after snapshot failure"
assert_stub_not_contains "daemon-reload" "8.7 no daemon-reload after snapshot failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "8.7 no enable after snapshot failure"

# 8.8 Ensure-helper rc>1 branch, between-backup-and-ensure window:
#     the per-path worker override returns rc=2 while the generic
#     rc stays 1, so preflight (which probes the service_file/unit
#     target, rc=1) passes and the worker backup+install happen
#     before graphics_ensure_manifest_entry sees rc=2 for the
#     worker and aborts honestly -- no unit write, daemon-reload,
#     enable or success claim follows.
reset_install_state
RUN_OUT="$(CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 MANIFEST_HAS_TARGET_WORKER_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.8 ensure-helper rc>1 (worker) aborts install"
assert_run_contains "manifest corrupt/unreadable (manifest_has_target rc=2 for /usr/local/bin/chell-cdclk-fix.sh); aborting." "8.8 ensure-helper corrupt abort for worker path"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.8 no success after ensure-helper abort"
assert_stub_contains "install -Dm755" "8.8 worker install logged before ensure-helper abort"
assert_stub_not_contains "cat > '/etc/systemd/system/chell-cdclk-fix.service'" "8.8 no unit write after ensure-helper abort"
assert_stub_not_contains "daemon-reload" "8.8 no daemon-reload after ensure-helper abort"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "8.8 no enable after ensure-helper abort"

echo ""
echo "graphics installed-layout tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
