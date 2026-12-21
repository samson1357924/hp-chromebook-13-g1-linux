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
# PATH. The sudo stub only logs (and delegates systemctl verbs to
# the stateful systemctl stub, section 9; on a chvt call it rewrites
# the CDCLK fixture to the optimal value), so no real mutation can occur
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
export STUB_SYSTEMCTL_STATE="$SANDBOX/systemctl-state"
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
    "mktemp -- $CROS_ENABLEMENT_MANIFEST_DIR/.graphics-uninstall-pending.XXXXXX")
        # As with tee and mv, simulate only. The rollback container
        # exercises actual atomic marker writes and read-back.
        printf '%s\n' "$CROS_ENABLEMENT_MANIFEST_DIR/.graphics-uninstall-pending.stub"
        exit 0
        ;;
    systemctl*)
        # Delegate systemctl verbs to the stateful systemctl stub
        # (section 9) so fail-<verb>/unit-exists state-file semantics
        # apply to 'sudo systemctl ...' calls exactly as a real sudo
        # would exec systemctl. STUB_SUDO_FAIL_PATTERN above still
        # preempts delegation (daemon-reload failure, section 7g).
        # All non-systemctl sudo calls stay log-only.
        stub_systemctl="$(dirname "$0")/systemctl"
        if [ ! -x "$stub_systemctl" ]; then
            stub_systemctl="systemctl"
        fi
        shift
        exec "$stub_systemctl" "$@"
        ;;
esac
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
cat > "$SANDBOX/stubbin/systemctl" << 'EOF'
#!/bin/sh
# Stateful-lite systemctl stub (section 9): state files under
# ${STUB_SYSTEMCTL_STATE:-/nonexistent-disabled} -- unit-exists,
# enabled, active, static, fail-<verb> (present -> that verb exits
# 1), kill-on-start (kill the fix-graphics.sh ancestor at start
# entry, section 11). Every call is logged to $STUB_LOG when set.
# Query tokens are canonical (section 14): is-enabled absent is
# "not-found" rc4, is-active absent (no unit-exists, not active)
# is "inactive" rc4. Token overrides take precedence over flag
# derivation (logging above still happens first): a state file
# named after an is-enabled token (indirect/enabled-runtime/
# alias/generated/transient rc0; masked/masked-runtime/linked/
# linked-runtime rc1), a generic token-is-enabled /
# token-is-active file (line 1 = token, line 2 = rc, for
# wrong-token pairings), and query-error-is-enabled /
# query-error-is-active (rc1, empty stdout, bus diagnostic on
# stderr; cat unaffected). Successful enable/disable/start/stop
# actions touch $STATE_DIR/action-seen; the section 14f-i modes
# query-error-after-action-is-enabled /
# query-error-after-action-is-active (same rc1/empty shape) and
# query-sleep-after-action-is-enabled (/usr/bin/sleep 5 via exec,
# never the stubbed bare sleep) only fire once action-seen
# exists, modelling a query that breaks after the mutation
# calls succeeded.
# 'sudo systemctl' reaches this stub through the sudo stub's delegation;
# STUB_SUDO_FAIL_PATTERN daemon-reload failures still preempt it.
STATE_DIR="${STUB_SYSTEMCTL_STATE:-/nonexistent-disabled}"
if [ -n "${STUB_LOG:-}" ]; then
    printf 'systemctl %s\n' "$*" >> "$STUB_LOG"
fi
verb="${1:-}"
unit="${2:-}"
case "$verb" in
    show)
        case "$2" in
            --property=UnitPath) echo /usr/lib/systemd/system ;;
            --property=FragmentPath) echo FragmentPath= ;;
            *) exit 1 ;;
        esac
        exit 0
        ;;
    cat)
        if [ -f "$STATE_DIR/unit-exists" ]; then
            exit 0
        fi
        exit 1
        ;;
    is-enabled)
        if [ -f "$STATE_DIR/query-error-after-action-is-enabled" ] && [ -f "$STATE_DIR/action-seen" ]; then
            printf '%s\n' "Failed to get unit file state for $unit: transport error" >&2
            exit 1
        fi
        if [ -f "$STATE_DIR/query-sleep-after-action-is-enabled" ] && [ -f "$STATE_DIR/action-seen" ]; then
            exec /usr/bin/sleep 5
        fi
        if [ -f "$STATE_DIR/query-error-is-enabled" ]; then
            printf '%s\n' "Failed to get unit file state for $unit: transport error" >&2
            exit 1
        fi
        if [ -f "$STATE_DIR/token-is-enabled" ]; then
            override_token="$(sed -n '1p' "$STATE_DIR/token-is-enabled")"
            override_rc="$(sed -n '2p' "$STATE_DIR/token-is-enabled")"
            printf '%s\n' "$override_token"
            exit "$override_rc"
        fi
        for named_token in enabled-runtime alias generated transient indirect; do
            if [ -f "$STATE_DIR/$named_token" ]; then
                printf '%s\n' "$named_token"
                exit 0
            fi
        done
        for named_token in masked masked-runtime linked linked-runtime; do
            if [ -f "$STATE_DIR/$named_token" ]; then
                printf '%s\n' "$named_token"
                exit 1
            fi
        done
        if [ -f "$STATE_DIR/static" ]; then
            printf 'static\n'
            exit 0
        fi
        if [ -f "$STATE_DIR/enabled" ]; then
            printf 'enabled\n'
            exit 0
        fi
        if [ -f "$STATE_DIR/unit-exists" ]; then
            printf 'disabled\n'
            exit 1
        fi
        printf 'not-found\n'
        exit 4
        ;;
    is-active)
        if [ -f "$STATE_DIR/query-error-after-action-is-active" ] && [ -f "$STATE_DIR/action-seen" ]; then
            printf '%s\n' "Failed to access unit $unit: transport error" >&2
            exit 1
        fi
        if [ -f "$STATE_DIR/query-error-is-active" ]; then
            printf '%s\n' "Failed to access unit $unit: transport error" >&2
            exit 1
        fi
        if [ -f "$STATE_DIR/token-is-active" ]; then
            override_token="$(sed -n '1p' "$STATE_DIR/token-is-active")"
            override_rc="$(sed -n '2p' "$STATE_DIR/token-is-active")"
            printf '%s\n' "$override_token"
            exit "$override_rc"
        fi
        if [ -f "$STATE_DIR/active" ]; then
            printf 'active\n'
            exit 0
        fi
        if [ -f "$STATE_DIR/unit-exists" ]; then
            printf 'inactive\n'
            exit 3
        fi
        printf 'inactive\n'
        exit 4
        ;;
    is-system-running)
        exit 1
        ;;
    enable)
        if [ -f "$STATE_DIR/fail-enable" ]; then
            exit 1
        fi
        # Opt-in (section 10): unit-exists-on-enable models a
        # just-written unit becoming visible to the manager, so
        # enable creates unit-exists before succeeding. Unseeded
        # behavior is unchanged (enable still requires unit-exists).
        if [ -f "$STATE_DIR/unit-exists-on-enable" ]; then
            : > "$STATE_DIR/unit-exists"
        fi
        if [ ! -f "$STATE_DIR/unit-exists" ]; then
            exit 1
        fi
        : > "$STATE_DIR/enabled"
        : > "$STATE_DIR/action-seen"
        exit 0
        ;;
    disable)
        if [ -f "$STATE_DIR/fail-disable" ]; then
            exit 1
        fi
        if [ -f "$STATE_DIR/static" ]; then
            printf 'Failed to disable unit: %s is static\n' "$unit" >&2
            exit 1
        fi
        if [ ! -f "$STATE_DIR/unit-exists" ]; then
            exit 1
        fi
        rm -f "$STATE_DIR/enabled"
        : > "$STATE_DIR/action-seen"
        exit 0
        ;;
    start)
        # Interruption injection (section 11): kill the script at start
        # entry but BEFORE the active flag is set. 'sudo systemctl'
        # execs this stub from the sudo stub, so walking the /proc PPid
        # chain from $PPID finds the fix-graphics.sh ancestor (never the
        # test harness, whose cmdline does not name fix-graphics.sh).
        if [ -f "$STATE_DIR/kill-on-start" ]; then
            ancestor_pid="${PPID:-}"
            while [ -n "$ancestor_pid" ] && [ "$ancestor_pid" != "0" ]; do
                ancestor_cmd="$(tr '\0' ' ' < "/proc/$ancestor_pid/cmdline" 2> /dev/null || true)"
                case "$ancestor_cmd" in
                    *fix-graphics.sh*)
                        # Exit the stub immediately: otherwise the
                        # orphaned child would keep running and set
                        # the active flag after killing its parent.
                        kill -9 "$ancestor_pid" 2> /dev/null || true
                        exit 137
                        ;;
                esac
                ancestor_pid="$(awk '/^PPid:/ {print $2}' "/proc/$ancestor_pid/status" 2> /dev/null || true)"
            done
        fi
        # Real systemctl semantics: starting an already-active unit
        # is a no-op success (RemainAfterExit oneshots included),
        # evaluated BEFORE the fail-start injection.
        if [ -f "$STATE_DIR/active" ]; then
            : > "$STATE_DIR/action-seen"
            exit 0
        fi
        if [ -f "$STATE_DIR/fail-start" ]; then
            exit 1
        fi
        if [ ! -f "$STATE_DIR/unit-exists" ]; then
            exit 1
        fi
        : > "$STATE_DIR/active"
        : > "$STATE_DIR/action-seen"
        exit 0
        ;;
    restart)
        # NOTE: restart deliberately never touches action-seen
        # (unlike enable/disable/start/stop above): graphics never
        # uses restart post-apply (plain start only, by design), so
        # the asymmetry is intentional and harmless.
        if [ -f "$STATE_DIR/fail-restart" ]; then
            exit 1
        fi
        if [ ! -f "$STATE_DIR/unit-exists" ]; then
            exit 1
        fi
        : > "$STATE_DIR/active"
        exit 0
        ;;
    stop)
        if [ -f "$STATE_DIR/fail-stop" ]; then
            exit 1
        fi
        if [ ! -f "$STATE_DIR/unit-exists" ]; then
            exit 1
        fi
        rm -f "$STATE_DIR/active"
        : > "$STATE_DIR/action-seen"
        exit 0
        ;;
    daemon-reload)
        if [ -f "$STATE_DIR/fail-daemon-reload" ]; then
            exit 1
        fi
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
EOF
chmod +x "$SANDBOX/stubbin/sudo" "$SANDBOX/stubbin/gdbus" "$SANDBOX/stubbin/chvt" "$SANDBOX/stubbin/fgconsole" "$SANDBOX/stubbin/sleep" "$SANDBOX/stubbin/systemctl" "$SANDBOX/stubbin/update-grub" "$SANDBOX/stubbin/grub-mkconfig" "$SANDBOX/stubbin/update-initramfs"
for tool in sudo gdbus chvt fgconsole sleep systemctl update-grub grub-mkconfig update-initramfs; do
    if [ ! -x "$SANDBOX/stubbin/$tool" ]; then
        echo "FAIL: stub missing or not executable: $SANDBOX/stubbin/$tool" >&2
        exit 1
    fi
done
# The stub lib's systemctl_query_state (section 6) fails closed to
# unknown without timeout, and its manifest writers need python3:
# both are hard preconditions, never silent skips.
for tool in timeout python3; do
    if ! command -v "$tool" > /dev/null 2>&1; then
        echo "FAIL: required tool missing from PATH: $tool" >&2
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

reset_systemctl_state() {
    rm -rf "$STUB_SYSTEMCTL_STATE"
    mkdir -p "$STUB_SYSTEMCTL_STATE"
    # Host adaptation: the uninstall paths hardcode the real
    # /etc/systemd/system/chell-cdclk-fix.service, whose presence is
    # host-dependent (present on a chell dev host, absent in a clean
    # smoke container). When the file exists on the host, model the
    # manager knowing the unit (unit-exists) so the delegated
    # stop/disable calls succeed instead of failing against an
    # absent-proven check the real file defeats; section 9 cases
    # seed their own flags on top of this default.
    if [ -e /etc/systemd/system/chell-cdclk-fix.service ]; then
        : > "$STUB_SYSTEMCTL_STATE/unit-exists"
    fi
}

seed_systemctl_state() {
    # $* = state flag names to create under $STUB_SYSTEMCTL_STATE
    # (unit-exists, enabled, active, static, fail-<verb>,
    # kill-on-start for the section 11 start-window kill).
    mkdir -p "$STUB_SYSTEMCTL_STATE"
    local flag=""
    for flag in "$@"; do
        : > "$STUB_SYSTEMCTL_STATE/$flag"
    done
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

# Redirect the installed-library candidate in fixture copies only, keeping
# the zero-library case independent of EC libraries on the test host.
sed -i 's|/usr/local/lib/c640-ec|$ROOT_DIR/no-installed-ec|g' "$ISOLATED_BIN" || {
    echo "FAIL: isolated setup error: sed could not redirect the installed-library candidate in $ISOLATED_BIN" >&2
    exit 1
}
if ! grep -qF '$ROOT_DIR/no-installed-ec' "$ISOLATED_BIN"; then
    echo "FAIL: isolated setup error: sed replacement not found in $ISOLATED_BIN" >&2
    exit 1
fi
if [ -e "$ISOLATED_ROOT/no-installed-ec" ]; then
    echo "FAIL: isolated setup error: isolated candidate path already exists: $ISOLATED_ROOT/no-installed-ec" >&2
    exit 1
fi

# Copy with a custom logger (defines every log_* plus the loaded guard)
# but no syscheck/backup: fallback loggers must NOT override it.
CUSTOM_ROOT="$SANDBOX/custom-logger"
CUSTOM_BIN="$CUSTOM_ROOT/bin/fix-graphics.sh"
mkdir -p "$CUSTOM_ROOT/bin" "$CUSTOM_ROOT/lib"
cp "$GRAPHICS_SCRIPT" "$CUSTOM_BIN"
sed -i 's|/usr/local/lib/c640-ec|$ROOT_DIR/no-installed-ec|g' "$CUSTOM_BIN" || {
    echo "FAIL: custom-logger setup error: sed could not redirect the installed-library candidate in $CUSTOM_BIN" >&2
    exit 1
}
if ! grep -qF '$ROOT_DIR/no-installed-ec' "$CUSTOM_BIN"; then
    echo "FAIL: custom-logger setup error: sed replacement not found in $CUSTOM_BIN" >&2
    exit 1
fi
if [ -e "$CUSTOM_ROOT/no-installed-ec" ]; then
    echo "FAIL: custom-logger setup error: isolated candidate path already exists: $CUSTOM_ROOT/no-installed-ec" >&2
    exit 1
fi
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

assert_stub_contains_re() {
    # $1=ERE needle $2=label. The staging name embeds the runner PID
    # (.chell-cdclk.tmp.<pid>), so atomic-write pins must match by ERE.
    if [ -f "$STUB_LOG_FILE" ] && grep -qE -- "$1" "$STUB_LOG_FILE"; then
        ok
    else
        fail "$2: stub log missing ERE '$1'"
    fi
}

assert_stub_not_contains_re() {
    # $1=ERE needle $2=label
    if [ -f "$STUB_LOG_FILE" ] && grep -qE -- "$1" "$STUB_LOG_FILE"; then
        fail "$2: stub log unexpectedly contains ERE '$1'"
    else
        ok
    fi
}

UNIT_MV_RE='mv -fT /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+ /etc/systemd/system/chell-cdclk-fix\.service$'
WORKER_MV_RE='mv -fT /usr/local/bin/\.chell-cdclk\.tmp\.[0-9]+ /usr/local/bin/chell-cdclk-fix\.sh$'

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
# Installer paths must reject malformed overrides before privileged probes.
for override in CROS_ENABLEMENT_GRUB_FILE CROS_ENABLEMENT_CMDLINE_FILE \
    CROS_ENABLEMENT_CDCLK_SERVICE_FILE CROS_ENABLEMENT_CDCLK_SCRIPT_FILE \
    CROS_ENABLEMENT_MODPROBE_TARGET CHELL_SHARED_MODPROBE_TARGET CROS_GRAPHICS_MODPROBE_CONF; do
    reset_stub_log
    RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" env -u CHELL_SHARED_MODPROBE_TARGET -u CROS_GRAPHICS_MODPROBE_CONF "$override=relative" bash "$ISOLATED_BIN" --dry-run --uninstall 2>&1)"
    RUN_RC=$?
    assert_run_rc 2 "$override rejects relative paths"
    assert_run_contains "absolute file path" "$override explains invalid path"
    assert_stub_absent "$override must fail before invoking sudo"
done
for invalid_path in / "$SANDBOX/../file" "$SANDBOX/." "$SANDBOX/" $'/tmp/a\nb'; do
    reset_stub_log
    RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_ENABLEMENT_GRUB_FILE="$invalid_path" bash "$ISOLATED_BIN" --dry-run --install-service 2>&1)"
    RUN_RC=$?
    assert_run_rc 2 "reject malformed absolute path"
    assert_run_contains "Invalid GRUB_FILE" "identify malformed GRUB path"
    assert_stub_absent "malformed absolute path must fail before invoking sudo"
done

for worker in '/usr/local/bin/a b' '/usr/local/bin/%i' '/usr/local/bin/$arg'; do
    reset_stub_log
    RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_ENABLEMENT_CDCLK_SCRIPT_FILE="$worker" bash "$ISOLATED_BIN" --dry-run --install-service 2>&1)"
    RUN_RC=$?
    assert_run_rc 2 "reject unsafe systemd command"
    assert_run_contains "ExecStart" "diagnose unsafe worker"
    assert_stub_absent "invalid worker must fail before invoking sudo"
done
mkdir -p "$SANDBOX/scope" "$SANDBOX/outside"
ln -s "$SANDBOX/outside" "$SANDBOX/scope/alias"
for dest in "$SANDBOX/outside/file" "$SANDBOX/scope/alias/file"; do
    reset_stub_log
    RUN_OUT="$(PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/scope/ /etc/ /usr/" CROS_ENABLEMENT_GRUB_FILE="$dest" bash "$ISOLATED_BIN" --dry-run 2>&1)"
    RUN_RC=$?
    assert_run_rc 2 "reject out-of-scope destination"
    assert_run_contains "Invalid GRUB_FILE override outside" "diagnose out-of-scope destination"
    assert_stub_absent "invalid destination must fail before invoking sudo"
done

# 2. Isolated worker runtime (#39): zero libs, cwd=/, stubbed tools
# ---------------------------------------------------------------------------

reset_stub_log
RUN_OUT="$(cd / && PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" CROS_CDCLK_INFO_FILE="$OPTIMAL_FIXTURE" bash "$ISOLATED_BIN" --dry-run --cycle-dpms-if-needed 2>&1)"
RUN_RC=$?
assert_run_rc 0 "isolated optimal --dry-run --cycle-dpms-if-needed"
assert_run_contains "[INFO] CDCLK is already optimal" "isolated optimal --dry-run --cycle-dpms-if-needed"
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
assert_run_contains "left completely alone" "isolated --help opt-in service wording"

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
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$NOBACKUP_BIN" --install-service 2>&1)"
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
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$NOBACKUP_BIN" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "no-backup default install"
assert_run_contains "lib/backup.sh helpers unavailable" "no-backup default install"
assert_stub_absent "no-backup default install invoked stubbed sudo"

reset_stub_log
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" env -u CHELL_SHARED_MODPROBE_TARGET -u CROS_ENABLEMENT_MODPROBE_TARGET -u CROS_GRAPHICS_MODPROBE_CONF bash "$NOBACKUP_BIN" --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "no-backup default dry-run"
assert_run_contains "Shared modprobe target unavailable" "no-backup preview skips unknown modprobe target"
assert_run_not_contains "command not found" "no-backup default dry-run"
assert_stub_absent "no-backup default dry-run invoked stubbed sudo"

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
assert_run_contains "only if positive graphics service ownership is proven" "checkout --uninstall --dry-run conditional service preview"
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
# The simulated backup library below omits the shared path constants.
export CHELL_SHARED_MODPROBE_TARGET=/etc/modprobe.d/99-hp-chell-power.conf
ROLLBACK_STUB_LOG_FILE="$SANDBOX/rollback-stub.log"
mkdir -p "$RC2_ROOT/scripts" "$RC2_ROOT/lib"
# The sudo stub logs successful legacy removals without touching the
# machine. Model the resulting absence only for the two host paths.
# The legacy retry fixtures use actual temporary files and real lstat.
sed '/^graphics_path_absent() {/a\
    case "$1" in /usr/local/bin/chell-cdclk-fix.sh | /etc/systemd/system/chell-cdclk-fix.service) return 0 ;; esac
' "$GRAPHICS_SCRIPT" > "$RC2_BIN"
assert_file_contains '/usr/local/bin/chell-cdclk-fix.sh | /etc/systemd/system/chell-cdclk-fix.service) return 0 ;; esac' "$RC2_BIN" "legacy absence stub injected into graphics_path_absent"
chmod +x "$RC2_BIN"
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
    # Record the was_active value rollback would see at entry (both
    # rc paths, before consumption/return): the first graphics
    # chell-cdclk-fix.service manifest match wins; absent file, no
    # match, or parse error all report absent.
    local rollback_saw_active="absent"
    if [ -n "${MANIFEST_FILE:-}" ] && [ -f "$MANIFEST_FILE" ]; then
        rollback_saw_active="$(python3 - "$MANIFEST_FILE" << 'PYEOF'
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    print("absent")
    sys.exit(0)
value = "absent"
if isinstance(data, dict):
    for svc in data.get("services", []):
        if isinstance(svc, dict) and svc.get("name") == "chell-cdclk-fix.service" and svc.get("component") == "graphics":
            if svc.get("was_active") is True:
                value = "true"
            elif svc.get("was_active") is False:
                value = "false"
            break
print(value)
PYEOF
)"
    fi
    printf 'rollback_saw_active=%s\n' "$rollback_saw_active" >> "${STUB_LOG:?STUB_LOG unset}"
    # Interruption injection (section 11): kill the fix-graphics.sh
    # process (this stub runs inside it, so $$ is the script PID) at
    # either side of manifest consumption.
    if [ "${STUB_ROLLBACK_KILL:-}" = "before-consume" ]; then
        kill -9 $$
    fi
    local rollback_rc="${ROLLBACK_RC:-0}"
    if [ "$rollback_rc" -eq 0 ]; then
        if [ -n "${STUB_STATE_DIR:-}" ]; then
            touch "$STUB_STATE_DIR/consumed"
        fi
        # Model the real lib's manifest consumption (section 9):
        # a successful rollback removes the graphics services and
        # records from the sandbox JSON, exactly as the real
        # rollback_component rewrites the manifest without them.
        # Other components' entries are preserved. Skipped when no
        # manifest JSON was seeded (sections 6/7 cases).
        # STUB_ROLLBACK_RETAIN_TARGETS (space-separated) models the
        # lib's scope-skip retention (lib/backup.sh:2137-2146,
        # records kept verbatim): graphics records whose target is
        # listed there are KEPT while other graphics records are
        # stripped as above. Fidelity: only valid with ROLLBACK_RC=0
        # and a no-deferred-positive seed (sanitized false/false
        # service record) -- with a true/* POSITIVE retained seed the
        # real lib would gate the deferred services and return
        # nonzero, so such seeds must use ROLLBACK_RC=1 to model that
        # gate instead (sections 15a-i). STUB_ROLLBACK_CORRUPT_AFTER=1
        # writes garbage instead of the filtered JSON on this rc0
        # path (section 15h). STUB_ROLLBACK_CHMOD_MANIFEST_DIR (a
        # mode such as 000), when set, chmods the manifest dir AFTER
        # the consumption python above, modelling rollback leaving
        # the dir inaccessible to the following retained detector
        # (section 15j).
        if [ -n "${MANIFEST_FILE:-}" ] && [ -f "$MANIFEST_FILE" ]; then
            python3 - "$MANIFEST_FILE" "${STUB_ROLLBACK_RETAIN_TARGETS:-}" "${STUB_ROLLBACK_CORRUPT_AFTER:-}" << 'PYEOF'
import json, os, sys
mp = sys.argv[1]
retain_targets = set(sys.argv[2].split())
corrupt_after = len(sys.argv) > 3 and sys.argv[3] == "1"
try:
    with open(mp) as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
if isinstance(data, dict):
    data["services"] = [
        s for s in data.get("services", [])
        if not (isinstance(s, dict) and s.get("component") == "graphics")
    ]
    data["records"] = [
        r for r in data.get("records", [])
        if not (isinstance(r, dict) and r.get("component") == "graphics" and r.get("target") not in retain_targets)
    ]
    for record in data["records"]:
        if isinstance(record, dict) and record.get("component") != "graphics" and "graphics" in record.get("components", []) and record.get("target") not in retain_targets:
            record["components"].remove("graphics")
    tmp = mp + ".tmp"
    with open(tmp, "w") as f:
        if corrupt_after:
            f.write("NOT JSON\n")
        else:
            json.dump(data, f, indent=2)
    os.replace(tmp, mp)
PYEOF
        fi
        if [ -n "${STUB_ROLLBACK_CHMOD_MANIFEST_DIR:-}" ]; then
            chmod "$STUB_ROLLBACK_CHMOD_MANIFEST_DIR" "$MANIFEST_DIR"
        fi
    fi
    if [ "${STUB_ROLLBACK_KILL:-}" = "after-consume" ]; then
        kill -9 $$
    fi
    return "$rollback_rc"
}
register_dependency_if_tracked() {
    [ "$2" = graphics ] || return 2
    manifest_has_target "$1"
}
backup_file_manifest_aware() {
    # Model the real lib: record the target via manifest_add_entry
    # (was_existing from a host -e probe; /usr/local|/etc targets are
    # absent on the test host -> false) and propagate its failure, so
    # ADD_ENTRY_RC=1 aborts at the backup step exactly as in real lib.
    # BACKUP_FAKE_MISSING=1 models a lib backup_file that claimed a
    # backup path but never created it: graphics_backup_checked must
    # abort before overwriting the target (R2 backup verification).
    if [ "${BACKUP_RC:-0}" -ne 0 ]; then
        return "${BACKUP_RC:-0}"
    fi
    if [ "${BACKUP_FAKE_MISSING:-0}" = "1" ]; then
        BACKUP_LAST_PATH="$STUB_STATE_DIR/missing-backup"
        return 0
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
systemctl_query_state() {
    # Faithful copy of the merged lib/backup.sh contract (section
    # 14): $1=is-enabled|is-active $2=unit. Prints enabled|
    # disabled|absent|unknown (or active|inactive|absent|
    # unknown). A known state requires BOTH the documented rc
    # and stdout token; stderr is never parsed.
    local verb="$1" unit="$2" rc=0 out="" timeout_s
    case "$verb" in
        is-enabled | is-active) ;;
        *)
            echo unknown
            return 0
            ;;
    esac
    timeout_s="${CROS_SYSTEMCTL_QUERY_TIMEOUT:-10}"
    case "$timeout_s" in
        '' | *[!0-9]*) timeout_s=10 ;;
        *) [ "$timeout_s" -gt 0 ] 2> /dev/null || timeout_s=10 ;;
    esac
    if ! command -v timeout > /dev/null 2>&1; then
        echo unknown
        return 0
    fi
    out="$(timeout "$timeout_s" systemctl "$verb" "$unit" 2> /dev/null)" || rc=$?
    out="${out%%$'\n'*}"
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    if [ "$verb" = "is-enabled" ]; then
        case "$rc:$out" in
            0:enabled | 0:enabled-runtime | 0:alias | 0:generated | 0:transient) echo enabled ;;
            0:static | 0:indirect) echo disabled ;;
            1:disabled | 1:masked | 1:masked-runtime | 1:linked | 1:linked-runtime) echo disabled ;;
            4:not-found) echo absent ;;
            *) echo unknown ;;
        esac
    else
        case "$rc:$out" in
            0:active) echo active ;;
            3:inactive) echo inactive ;;
            4:inactive) echo absent ;;
            *) echo unknown ;;
        esac
    fi
}
manifest_service_record_state() {
    python3 - "$MANIFEST_FILE" "$1" "$2" << 'PYEOF'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
    matches = [s for s in data.get("services", []) if isinstance(s, dict)
               and s.get("name") == sys.argv[2] and s.get("component") == sys.argv[3]]
    if not matches:
        sys.exit(1)
    if len(matches) != 1 or any(type(matches[0].get(k)) is not bool for k in ("was_enabled", "was_active")):
        sys.exit(2)
except Exception:
    sys.exit(2)
PYEOF
}
manifest_unit_teardown_state() { return 1; }
manifest_add_service() {
    # Faithful strict semantics of the merged lib (section 14),
    # with one deliberate injection deviation: ADD_SERVICE_RC, when
    # nonzero, fails immediately after the log line (before the
    # first-wins check and before any query/write), so the
    # section 8.7 / 10e failure injections can force a lib failure
    # at this exact call site. Otherwise: a valid existing record
    # returns 0 WITHOUT querying (first record wins); a malformed
    # or duplicate matching record, or an untrusted manifest,
    # returns 1; unknown live state returns 1 and writes no new
    # record (any pre-existing record is untouched); a confirmed
    # absent pair records false/false; any other known pair
    # appends was_enabled/was_active from the query tokens.
    if [ -n "${STUB_LOG:-}" ]; then
        printf 'manifest_add_service %s\n' "$1" >> "$STUB_LOG"
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record service state: $1"
        return 0
    fi
    if [ "${ADD_SERVICE_RC:-0}" -ne 0 ]; then
        return "${ADD_SERVICE_RC:-0}"
    fi
    local rec_rc=0
    python3 - "$MANIFEST_FILE" "$1" "$2" << 'PYEOF' || rec_rc=$?
import json, os, sys
mp, name, comp = sys.argv[1:4]
# Faithful to the real lib's manifest_state classification (section
# 14m): a lexisting non-regular path (FIFO/directory/dangling
# symlink) is corrupt (rc 2), never absent and never opened --
# opening a FIFO would hang forever. Absent stays rc 1;
# symlink-to-regular proceeds to open below.
if os.path.lexists(mp) and not os.path.isfile(mp):
    sys.exit(2)
if not os.path.exists(mp):
    sys.exit(1)
try:
    with open(mp) as f:
        data = json.load(f)
except Exception:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
services = data.get("services", [])
if not isinstance(services, list):
    sys.exit(2)
matching = [
    s for s in services
    if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp
]
if not matching:
    sys.exit(1)
if len(matching) > 1:
    sys.exit(2)
svc = matching[0]
if type(svc.get("was_enabled")) is not bool or type(svc.get("was_active")) is not bool:
    sys.exit(2)
sys.exit(0)
PYEOF
    if [ "$rec_rc" -eq 0 ]; then
        log_info "Service state already recorded for $1; keeping the first record."
        return 0
    fi
    if [ "$rec_rc" -ne 1 ]; then
        log_error "Cannot trust the recorded service state for $1; refusing to update it."
        return 1
    fi
    local enabled=0 active=0 enabled_state active_state
    enabled_state="$(systemctl_query_state is-enabled "$1")"
    active_state="$(systemctl_query_state is-active "$1")"
    if [ "$enabled_state" = "unknown" ] || [ "$active_state" = "unknown" ]; then
        log_error "Cannot determine enable/active state of $1; not recording it."
        return 1
    fi
    [ "$enabled_state" = "enabled" ] && enabled=1
    [ "$active_state" = "active" ] && active=1
    python3 - "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" << 'PYEOF'
import json, os, sys
mp, name, comp, enabled, active = sys.argv[1:6]
data = {"version": "2.0", "records": [], "services": [], "groups": []}
if os.path.exists(mp):
    try:
        with open(mp) as f:
            data = json.load(f)
    except Exception:
        sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
if not isinstance(data["services"], list):
    sys.exit(1)
matching = [
    s for s in data["services"]
    if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp
]
if matching:
    # First record wins (or a malformed/duplicate match appeared
    # between the pre-check and here): never overwrite it.
    if len(matching) > 1:
        sys.exit(1)
    svc = matching[0]
    if type(svc.get("was_enabled")) is not bool or type(svc.get("was_active")) is not bool:
        sys.exit(1)
    sys.exit(0)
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
    # Second-python write failure is NOT propagated (unconditional
    # return 0; the real lib returns 1 on write failure): unreachable
    # in this harness because the first-python pre-check above just
    # validated the same file, and ADD_SERVICE_RC is the designed
    # injection point for a lib failure at this call site.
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
JOURNAL_FILE="$CROS_ENABLEMENT_MANIFEST_DIR/graphics-service-state.pending.json"
PROVENANCE_FILE="$CROS_ENABLEMENT_MANIFEST_DIR/graphics-uninstall-provenance.pending"
mkdir -p "$RC2_STATE_DIR" "$CROS_ENABLEMENT_MANIFEST_DIR"

reset_rc2_state() {
    mkdir -p "$RC2_STATE_DIR" "$CROS_ENABLEMENT_MANIFEST_DIR"
    rm -f "$RC2_STATE_DIR/consumed" "$PENDING_REGEN_FILE" "$JOURNAL_FILE" "$PROVENANCE_FILE" "$CROS_ENABLEMENT_MANIFEST_DIR/graphics-initramfs-regen.pending"
    reset_systemctl_state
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

assert_provenance_exists() {
    # $1=label
    if [ -e "$PROVENANCE_FILE" ] || [ -L "$PROVENANCE_FILE" ]; then
        ok
    else
        fail "$1: uninstall provenance tombstone missing at $PROVENANCE_FILE"
    fi
}

assert_provenance_absent() {
    # $1=label
    if [ -e "$PROVENANCE_FILE" ] || [ -L "$PROVENANCE_FILE" ]; then
        fail "$1: uninstall provenance tombstone unexpectedly present at $PROVENANCE_FILE"
    else
        ok
    fi
}

seed_provenance() {
    # Hand-seed a VALID provenance tombstone (section 16), mirroring
    # seed_journal / the marker sentinel seeds.
    mkdir -p "$(dirname "$PROVENANCE_FILE")"
    printf 'managed\n' > "$PROVENANCE_FILE"
}

assert_journal_exists() {
    # $1=label
    if [ -e "$JOURNAL_FILE" ]; then
        ok
    else
        fail "$1: pending service-state journal missing at $JOURNAL_FILE"
    fi
}

assert_journal_absent() {
    # $1=label
    if [ -e "$JOURNAL_FILE" ]; then
        fail "$1: pending service-state journal unexpectedly present at $JOURNAL_FILE"
    else
        ok
    fi
}

assert_journal_values() {
    # $1=desired_enabled(true|false) $2=desired_active $3=source
    # $4=sanitize_delete $5=label. Strict schema/type checks mirror
    # graphics_pending_service_state_read.
    if python3 - "$JOURNAL_FILE" "$1" "$2" "$3" "$4" << 'PYEOF'; then
import json, sys
try:
    with open(sys.argv[1]) as f:
        state = json.load(f)
except Exception:
    sys.exit(1)
keys = {"version", "unit", "desired_enabled", "desired_active", "source", "sanitize_delete"}
if not isinstance(state, dict) or set(state.keys()) != keys:
    sys.exit(1)
if type(state["version"]) is not int or state["version"] != 1:
    sys.exit(1)
if state["unit"] != "chell-cdclk-fix.service":
    sys.exit(1)
want = {
    "desired_enabled": sys.argv[2] == "true",
    "desired_active": sys.argv[3] == "true",
    "sanitize_delete": sys.argv[5] == "true",
}
for key, value in want.items():
    if type(state[key]) is not bool or state[key] is not value:
        sys.exit(1)
if sys.argv[4] not in ("manifest-service-record", "fresh-install-default", "explicit-legacy-cleanup"):
    sys.exit(1)
if state["source"] != sys.argv[4]:
    sys.exit(1)
PYEOF
        ok
    else
        fail "$5: journal values mismatch (want enabled=$1 active=$2 source=$3 sanitize_delete=$4) at $JOURNAL_FILE"
    fi
}

seed_journal() {
    # $1=desired_enabled(0|1) $2=desired_active(0|1) $3=source
    # $4=sanitize_delete(0|1): hand-seed a VALID journal (section 11).
    local enabled_json="false"
    local active_json="false"
    local sanitize_json="false"
    if [ "$1" = "1" ]; then
        enabled_json="true"
    fi
    if [ "$2" = "1" ]; then
        active_json="true"
    fi
    if [ "$4" = "1" ]; then
        sanitize_json="true"
    fi
    mkdir -p "$(dirname "$JOURNAL_FILE")"
    printf '{"version":1,"unit":"chell-cdclk-fix.service","desired_enabled":%s,"desired_active":%s,"source":"%s","sanitize_delete":%s}\n' "$enabled_json" "$active_json" "$3" "$sanitize_json" > "$JOURNAL_FILE"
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

assert_no_service_mutations() {
    # $1=label: no systemctl stop/disable/enable/start/restart of
    # chell-cdclk-fix.service may appear in the stub log (sudo
    # delegation double-logs each call, but any single line fails).
    # daemon-reload and queries (cat/is-enabled/is-active) are allowed.
    if [ -f "$STUB_LOG_FILE" ] && grep -Eq 'systemctl (stop|disable|enable|start|restart) chell-cdclk-fix\.service' "$STUB_LOG_FILE"; then
        fail "$1: unexpected chell-cdclk-fix.service mutation in stub log: $(grep -E 'systemctl (stop|disable|enable|start|restart) chell-cdclk-fix\.service' "$STUB_LOG_FILE")"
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
assert_no_service_mutations "rc1 untracked simulated --uninstall must not mutate unowned service"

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
assert_no_service_mutations "rc0 tracked simulated --uninstall without captured service/unit records must not mutate service"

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
assert_run_contains "pending regeneration is recorded and will be retried on the next default graphics install/uninstall run" "7a regen-fail uninstall run 1 pending wording"
assert_rollback_called "7a regen-fail uninstall run 1"
assert_stub_not_contains "rm -f" "7a regen-fail uninstall run 1 must not rm tracked files"
assert_pending_marker_exists "7a regen-fail uninstall run 1"

reset_stub_log
reset_rollback_log
RUN_OUT="$(STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7a retry uninstall run 2 (consumed records, marker present)"
assert_run_contains "Graphics fix uninstalled" "7a retry uninstall run 2"
assert_run_not_contains "re-run uninstall with CROS_GRAPHICS_REMOVE_UNTRACKED=1" "7a retry uninstall run 2 must not suggest the legacy opt-in for possibly-restored originals"
assert_run_contains "they may be originals restored by manifest rollback" "7a retry uninstall run 2 manual-only guidance for consumed/original files"
assert_run_contains "do NOT use CROS_GRAPHICS_REMOVE_UNTRACKED=1 for these paths on a retry" "7a retry uninstall run 2 preserved paths"
assert_rollback_called "7a retry uninstall run 2"
assert_stub_contains "update-grub" "7a retry uninstall run 2 regenerates GRUB from pending marker"
assert_stub_not_contains "rm -f" "7a retry uninstall run 2 must not rm restored originals"
assert_pending_marker_absent "7a retry uninstall run 2 clears marker on regen success"
assert_no_service_mutations "7a retry uninstall run 2 (consumed records) must not mutate service"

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
assert_no_service_mutations "7b double uninstall run 2 (consumed records) must not mutate service"

# (c) Untracked opt-in: preserved without CROS_GRAPHICS_REMOVE_UNTRACKED=1,
#     removed (logged) only with it.
reset_rc2_state
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7c untracked uninstall without opt-in"
assert_run_contains "CROS_GRAPHICS_REMOVE_UNTRACKED" "7c untracked uninstall without opt-in"
assert_stub_not_contains "rm -f" "7c untracked uninstall without opt-in must preserve files"
assert_no_service_mutations "7c untracked uninstall without opt-in must not mutate service"

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "7c untracked uninstall with opt-in"
assert_run_contains "Graphics fix uninstalled" "7c untracked uninstall with opt-in"
assert_stub_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "7c untracked uninstall with opt-in removes worker"
assert_stub_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "7c untracked uninstall with opt-in removes unit"
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "7c untracked uninstall with opt-in stops legacy service"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "7c untracked uninstall with opt-in disables legacy service"
assert_provenance_absent "7c genuine legacy opt-in writes no provenance tombstone"
# Ordering: the first quiesce stop/disable must precede unit
# removal. First occurrence (not last) is used because the
# post-apply may legitimately disable/stop again after removal
# when the unit still reads present (host /etc unit file).
svc_mut_line_7c="$(grep -nE 'systemctl (stop|disable) chell-cdclk-fix\.service' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
rm_svc_line_7c="$(grep -nF 'rm -f /etc/systemd/system/chell-cdclk-fix.service' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$svc_mut_line_7c" ] && [ -n "$rm_svc_line_7c" ] && [ "$svc_mut_line_7c" -lt "$rm_svc_line_7c" ]; then
    ok
else
    fail "7c opt-in quiesce stop/disable (first line '$svc_mut_line_7c') must precede unit removal (line '$rm_svc_line_7c')"
fi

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
assert_stub_not_contains "systemctl stop chell-cdclk-fix.service" "7e rollback-fail uninstall must not stop unowned service"
assert_run_not_contains "was stopped before rollback" "7e rollback-fail uninstall must not claim a quiesce stop"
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
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "7f opt-in stop attempted before rollback"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "7f opt-in disable attempted before rollback"
assert_stub_contains "daemon-reload" "7f opt-in rm-fail uninstall still daemon-reloads after rm failure"
assert_stub_not_contains "update-grub" "7f opt-in rm-fail uninstall must not regenerate GRUB (untracked, no marker)"
assert_pending_marker_absent "7f opt-in rm-fail uninstall"
assert_provenance_absent "7f genuine legacy opt-in writes no provenance tombstone"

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
assert_no_service_mutations "7g daemon-reload-fail uninstall without captured records must not mutate service"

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
assert_no_service_mutations "7h mixed tracked/untracked --uninstall (no svc record) must not mutate service"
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
    # The installer writes the unit file before daemon-reload/enable
    # (the write itself is log-only via the sudo stub), so model the
    # manager knowing the unit for the systemctl-stub enable below.
    seed_systemctl_state unit-exists
}

# 8.1 rc=2 (corrupt) install: the preflight probe in
#     install_autofix_service aborts before any backup/install
#     mutation -- the stub log stays completely empty.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.1 rc2 --install-service preflight abort"
assert_run_contains "manifest corrupt/unreadable" "8.1 rc2 --install-service"
assert_run_contains "aborting before install" "8.1 rc2 --install-service"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.1 rc2 --install-service must not claim success"
assert_stub_absent "8.1 rc2 --install-service must abort in preflight before any sudo/manifest write"

# 8.2 rc=1 (absent) install proceeds end to end: worker install,
#     manifest records for worker+unit, service-state snapshot,
#     daemon-reload and enable all logged; the sandbox manifest JSON
#     ends with both file records and the service record at
#     was_enabled=false/was_active=false, captured by the strict
#     lib query from the seeded disabled/inactive manager state
#     (unit-exists present, enabled/active flags explicitly absent
#     below -- no stub fabrication).
reset_install_state
rm -f "$STUB_SYSTEMCTL_STATE/enabled" "$STUB_SYSTEMCTL_STATE/active"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "8.2 rc1 --install-service proceeds"
assert_run_contains "Enabled chell-cdclk-fix.service" "8.2 rc1 --install-service success"
assert_stub_contains "install -Dm755" "8.2 worker install via sudo"
assert_stub_contains "manifest_add_entry /usr/local/bin/chell-cdclk-fix.sh" "8.2 worker manifest record"
assert_stub_contains "manifest_add_entry /etc/systemd/system/chell-cdclk-fix.service" "8.2 unit manifest record"
assert_stub_contains_re "$UNIT_MV_RE" "8.2 unit installed via atomic staging mv"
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
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "8.3 snapshot-ordering run"
svc_line="$(grep -n '^manifest_add_service chell-cdclk-fix.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
unit_line="$(grep -nE "$UNIT_MV_RE" "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$svc_line" ] && [ -n "$unit_line" ] && [ "$svc_line" -lt "$unit_line" ]; then
    ok
else
    fail "8.3 service snapshot (line '$svc_line') must precede unit install (line '$unit_line')"
fi

# 8.4 Worker-install failure: aborts before the unit is written and
#     before daemon-reload; no success claim.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*install -Dm755*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.4 worker-install failure aborts"
assert_run_contains "Failed to install /usr/local/bin/chell-cdclk-fix.sh" "8.4 worker-install failure"
assert_stub_not_contains "tee -- /etc/systemd/system/.chell-cdclk.tmp." "8.4 no unit write after worker-install failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "8.4 no atomic unit install after worker-install failure"
assert_stub_not_contains "daemon-reload" "8.4 no daemon-reload after worker-install failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.4 no success after worker-install failure"

# 8.5 Daemon-reload failure: unit write and service snapshot already
#     happened, but enable must not run and no success is claimed.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*daemon-reload*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.5 daemon-reload failure aborts"
assert_run_contains "systemctl daemon-reload failed" "8.5 daemon-reload failure"
assert_stub_contains "manifest_add_service chell-cdclk-fix.service" "8.5 service snapshot recorded before daemon-reload"
assert_stub_contains_re "$UNIT_MV_RE" "8.5 unit installed before daemon-reload"
assert_stub_contains "systemctl daemon-reload" "8.5 daemon-reload attempted"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "8.5 no enable after daemon-reload failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.5 no success after daemon-reload failure"

# 8.6 add_entry failure (ADD_ENTRY_RC=1 with rc=1 has_target): the
#     stub backup propagates its internal manifest_add_entry
#     failure like the real lib, so the run aborts at the worker
#     backup step -- before sudo install and daemon-reload.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 ADD_ENTRY_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.6 add_entry failure aborts install"
assert_run_contains "Failed to back up/record /usr/local/bin/chell-cdclk-fix.sh" "8.6 add_entry failure surfaces at backup step"
assert_stub_not_contains "install -Dm755" "8.6 no worker install after manifest failure"
assert_stub_not_contains "daemon-reload" "8.6 no daemon-reload after manifest failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.6 no success after manifest failure"

# 8.7 Snapshot-guard failure (ADD_SERVICE_RC=1, non-legacy seeded
#     case: no pre-existing records): the baseline determination
#     now runs BEFORE the worker backup/install, so the lib
#     failure aborts before the worker is touched at all (and
#     before the unit write, daemon-reload and enable) -- no
#     success wording is printed and no new baseline is written
#     by this call.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 ADD_SERVICE_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.7 snapshot-guard failure aborts install"
assert_run_contains "Failed to record chell-cdclk-fix.service state in the manifest; aborting before writing worker/unit; no new baseline written by this call (any pre-existing or legacy-proven record is untouched)." "8.7 snapshot-guard failure abort message"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.7 no success after snapshot failure"
assert_stub_not_contains "install -Dm755" "8.7 worker NOT installed before snapshot failure (baseline runs first)"
python3 - "$MANIFEST_JSON_FILE" << 'PYEOF'
import json, os, sys
if not os.path.exists(sys.argv[1]):
    sys.exit(0)
data = json.load(open(sys.argv[1]))
svcs = [s for s in data.get("services", []) if s.get("name") == "chell-cdclk-fix.service"]
sys.exit(0 if len(svcs) == 0 else 1)
PYEOF
if [ "$?" -eq 0 ]; then
    ok
else
    fail "8.7 no new service baseline written by failed call on snapshot failure"
fi
assert_stub_contains "manifest_add_service chell-cdclk-fix.service" "8.7 manifest_add_service attempted"
assert_stub_not_contains "tee -- /etc/systemd/system/.chell-cdclk.tmp." "8.7 no unit write after snapshot failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "8.7 no atomic unit install after snapshot failure"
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
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 MANIFEST_HAS_TARGET_WORKER_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.8 ensure-helper rc>1 (worker) aborts install"
assert_run_contains "manifest corrupt/unreadable (manifest_has_target rc=2 for /usr/local/bin/chell-cdclk-fix.sh); aborting." "8.8 ensure-helper corrupt abort for worker path"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.8 no success after ensure-helper abort"
assert_stub_contains "install -Dm755" "8.8 worker install logged before ensure-helper abort"
assert_stub_not_contains "tee -- /etc/systemd/system/.chell-cdclk.tmp." "8.8 no unit write after ensure-helper abort"
assert_stub_not_contains_re "$UNIT_MV_RE" "8.8 no atomic unit install after ensure-helper abort"
assert_stub_not_contains "daemon-reload" "8.8 no daemon-reload after ensure-helper abort"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "8.8 no enable after ensure-helper abort"

# 8.9 Backup verification failure (R2): the stub backup reports a
#     path that does not exist, so graphics_backup_checked must abort
#     at the first (worker) backup, before any sudo install, unit
#     write, daemon-reload, enable or success claim.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 BACKUP_FAKE_MISSING=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "8.9 missing-backup verification aborts install"
assert_run_contains "Backup verification failed for /usr/local/bin/chell-cdclk-fix.sh" "8.9 backup verification wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "8.9 no success after backup verification failure"
assert_stub_not_contains "install -Dm755" "8.9 no worker install after backup verification failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "8.9 no unit install after backup verification failure"
assert_stub_not_contains "daemon-reload" "8.9 no daemon-reload after backup verification failure"

# ---------------------------------------------------------------------------
# 9. Service-state capture, checked quiesce and authoritative
#    post-apply on uninstall (Stage 3, #60 P1#3 / #54 follow-up):
#    restoring unit FILE contents must also restore the ORIGINAL
#    captured enabled/active state onto the RESTORED unit. The stub
#    rollback consumes graphics records/services from the sandbox
#    manifest JSON on success (modelling the real lib), so a
#    reinserted service record after a failure is a strong signal.
#    'sudo systemctl' verbs delegate to the stubbin systemctl stub
#    (fail-<verb> state flags); direct queries (cat/is-*) hit it via
#    PATH. The real /etc unit path's presence is host-dependent (see
#    reset_systemctl_state), so cases seed unit-exists explicitly
#    wherever the post-apply present-branch is exercised; 9b uses
#    the host-adaptive default and asserts only branch-portable
#    outcomes.
# ---------------------------------------------------------------------------

seed_manifest_json() {
    mkdir -p "$(dirname "$MANIFEST_JSON_FILE")"
    cat > "$MANIFEST_JSON_FILE"
}

assert_manifest_svc_record() {
    # $1 expected was_enabled (true/false) $2 expected was_active $3 label
    if python3 - "$MANIFEST_JSON_FILE" "$1" "$2" << 'PYEOF'; then
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
svcs = [
    s for s in data.get("services", [])
    if isinstance(s, dict)
    and s.get("name") == "chell-cdclk-fix.service"
    and s.get("component") == "graphics"
]
want_enabled = sys.argv[2] == "true"
want_active = sys.argv[3] == "true"
good = (
    len(svcs) == 1
    and svcs[0].get("was_enabled") is want_enabled
    and svcs[0].get("was_active") is want_active
)
sys.exit(0 if good else 1)
PYEOF
        ok
    else
        fail "$3: manifest service record mismatch (want was_enabled=$1 was_active=$2)"
    fi
}

assert_manifest_svc_absent() {
    # $1 label. A missing manifest file is a missing record (the
    # section 14 baseline aborts happen before any manifest write).
    if python3 - "$MANIFEST_JSON_FILE" << 'PYEOF'; then
import json, os, sys
if not os.path.exists(sys.argv[1]):
    sys.exit(0)
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
svcs = [
    s for s in data.get("services", [])
    if isinstance(s, dict)
    and s.get("name") == "chell-cdclk-fix.service"
    and s.get("component") == "graphics"
]
sys.exit(0 if len(svcs) == 0 else 1)
PYEOF
        ok
    else
        fail "$1: manifest unexpectedly still has a graphics chell-cdclk-fix.service record"
    fi
}

assert_manifest_record_present() {
    # $1 target $2 component $3 label
    if python3 - "$MANIFEST_JSON_FILE" "$1" "$2" << 'PYEOF'; then
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
records = [
    r for r in data.get("records", [])
    if isinstance(r, dict)
    and r.get("target") == sys.argv[2]
    and r.get("component") == sys.argv[3]
]
sys.exit(0 if len(records) >= 1 else 1)
PYEOF
        ok
    else
        fail "$3: manifest missing $2 record for target $1"
    fi
}

assert_manifest_record_absent() {
    # $1 target $2 component $3 label
    if python3 - "$MANIFEST_JSON_FILE" "$1" "$2" << 'PYEOF'; then
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
records = [
    r for r in data.get("records", [])
    if isinstance(r, dict)
    and r.get("target") == sys.argv[2]
    and r.get("component") == sys.argv[3]
]
sys.exit(0 if len(records) == 0 else 1)
PYEOF
        ok
    else
        fail "$3: manifest unexpectedly still has $2 record for target $1"
    fi
}

# 9a Quiesce stop failure aborts BEFORE rollback: unit known to the
#    manager (cat succeeds, so absence is not proven) and the stub
#    stop fails via fail-stop. Records stay untouched for retry.
reset_rc2_state
seed_systemctl_state unit-exists enabled active fail-stop
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9a quiesce stop-fail uninstall"
assert_run_contains "could not be stopped" "9a quiesce stop-fail wording"
assert_run_contains "records untouched" "9a quiesce stop-fail records wording"
assert_rollback_absent "9a quiesce stop-fail must abort before rollback"
assert_stub_not_contains "daemon-reload" "9a quiesce stop-fail must not daemon-reload"
assert_stub_not_contains "update-grub" "9a quiesce stop-fail must not regenerate GRUB"
assert_pending_marker_exists "9a quiesce stop-fail marker written before capture/quiesce persists"
assert_manifest_svc_record true true "9a quiesce stop-fail service record untouched"
assert_journal_exists "9a journal written before quiesce (abort at stop still records desired state)"
assert_journal_values true true manifest-service-record false "9a journal values from derived svc record"

# 9b Absent/fresh success: captured svc record was disabled/inactive
#    and the unit record was_existing=false, seeded with no manager
#    unit beyond the host-adaptive default (see reset_systemctl_state).
#    The run succeeds: quiesce stop is attempted, no enable is ever
#    called, the marker clears, and the consumed service record is
#    NOT reinserted (success needs no durable retry state).
reset_rc2_state
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9b captured-disabled uninstall succeeds"
assert_run_contains "Graphics fix uninstalled" "9b captured-disabled uninstall"
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "9b quiesce stop attempted"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "9b must not enable a unit whose original state was disabled/absent"
assert_stub_contains "daemon-reload" "9b daemon-reload runs"
assert_rollback_called "9b captured-disabled uninstall"
assert_pending_marker_absent "9b marker cleared on successful regen"
assert_manifest_svc_absent "9b consumed service record not reinserted on success"
assert_journal_absent "9b journal cleared after successful post-apply"

# 9c Post-apply start failure reinserts durable retry state: the
#    captured record (enabled/active) is consumed by the stub
#    rollback, the post-apply start then fails via fail-start, and
#    the desired values must reappear in the manifest JSON. GRUB
#    regeneration is still attempted (and clears the marker).
reset_rc2_state
seed_systemctl_state unit-exists enabled active fail-start
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9c post-apply start-fail uninstall"
assert_run_contains "Failed to restore original chell-cdclk-fix.service state" "9c post-apply failure wording"
assert_run_not_contains "Graphics fix uninstalled" "9c post-apply start-fail must not claim success"
assert_rollback_called "9c post-apply start-fail"
assert_stub_contains "systemctl start chell-cdclk-fix.service" "9c post-apply start attempted"
assert_manifest_svc_record true true "9c desired state reinserted for retry after post-apply failure"
assert_stub_contains "update-grub" "9c regeneration still attempted after post-apply failure"
assert_pending_marker_absent "9c marker cleared on regen success despite post-apply failure"
assert_journal_exists "9c journal retained after post-apply failure"

# 9d No positive ownership: leave the service completely alone.
#    No service record, unit record was_existing=true
#    (cat-gate-miss shape), worker/unit tracked, GRUB untracked,
#    no pre-existing marker and no legacy-cleanup opt-in. Quiesce
#    must NOT stop/disable the unit and the post-apply must NOT
#    disable/enable/start it; the seeded enabled+active flags must
#    survive untouched.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9d desired-unknown uninstall succeeds with warning"
assert_run_contains "no captured original service state" "9d desired-unknown warning"
assert_run_contains "leaving enablement/state as-is" "9d desired-unknown leave-alone wording"
assert_run_not_contains "was stopped before rollback" "9d no quiesce-stop note for unowned service"
assert_stub_not_contains "systemctl stop chell-cdclk-fix.service" "9d must not stop when ownership is unproven"
assert_stub_not_contains "systemctl disable chell-cdclk-fix.service" "9d must not disable when desired state is unknown"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "9d must not enable when desired state is unknown"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "9d must not start when desired state is unknown"
assert_run_contains "Graphics fix uninstalled" "9d desired-unknown uninstall"
assert_pending_marker_absent "9d desired-unknown uninstall (no marker written: GRUB untracked)"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9d enabled flag must survive (unowned service left enabled)"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9d active flag must survive (unowned service left active)"
fi

# 9e Static unit: disable fails because the unit is static; both
#    quiesce and post-apply must tolerate it (warn) and verify the
#    desired disabled state as satisfied for a static unit.
reset_rc2_state
seed_systemctl_state unit-exists static active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9e static-unit uninstall succeeds"
assert_run_contains "cannot be disabled or is already disabled (static/indirect/masked/linked state)" "9e static disable tolerated wording"
assert_run_contains "Graphics fix uninstalled" "9e static-unit uninstall"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "9e disable attempted against static unit"
assert_manifest_svc_absent "9e consumed service record not reinserted on success"
assert_journal_absent "9e journal cleared after successful static-unit uninstall"

# 9f Fresh-install default (extra): no service record, but the unit
#    record was_existing=false, so the desired end-state is
#    disabled/inactive. The installer unit is disabled/stopped in
#    quiesce and again by the post-apply; nothing is reinserted.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9f fresh-install-default uninstall"
assert_run_contains "fresh-install-default" "9f fresh-install desired source reported"
assert_run_contains "Graphics fix uninstalled" "9f fresh-install-default uninstall"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "9f installer unit disabled"
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "9f quiesce stop attempted for fresh-install unit"
assert_manifest_svc_absent "9f no service record synthesized on success"
assert_pending_marker_absent "9f fresh-install-default uninstall"

# 9g Malformed service record aborts capture (extra): was_enabled is
#    a string, not a boolean (exit 4). Abort before rollback and
#    before any systemctl/sudo call or retry marker write.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": "yes", "was_active": true}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9g malformed service record aborts uninstall"
assert_run_contains "malformed" "9g malformed record wording"
assert_run_contains "aborting before rollback" "9g malformed record abort wording"
assert_rollback_absent "9g malformed record must abort before rollback"
assert_stub_absent "9g malformed record must abort before any systemctl/sudo call"
assert_pending_marker_absent "9g capture abort precedes marker write"
assert_journal_absent "9g capture abort happens before derivation/journal write"

# 9h Unparseable manifest aborts capture (extra, exit 3): the stub
#    tracked gate cannot see the corruption, so the uninstall-start
#    detector snapshot (rc2, cannot-verify) now aborts before the
#    marker write/capture and before rollback.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
printf '{not valid json\n' > "$MANIFEST_JSON_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9h unparseable manifest aborts uninstall"
assert_run_contains "cannot verify whether graphics records are present at uninstall start" "9h unparseable manifest abort wording (detector snapshot precedes marker/capture)"
assert_run_contains "detector rc=2" "9h unparseable manifest detector rc reported"
assert_rollback_absent "9h unparseable manifest must abort before rollback"
assert_stub_absent "9h unparseable manifest must abort before any systemctl/sudo call"
assert_pending_marker_absent "9h detector abort precedes the marker write"
assert_journal_absent "9h detector abort happens before derivation/journal write"

# 9i Sibling preservation (extra): a successful uninstall consumes
#    only the graphics manifest entries (stub rollback, modelling the
#    real lib) and must not disturb sibling components' records or
#    services, nor reinsert the consumed graphics service record on
#    success. Graphics svc record is captured-disabled and the unit
#    record was_existing=false; unit-exists is seeded explicitly so
#    the post-apply present-branch runs on any host.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/some-audio.conf", "component": "audio", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false},
    {"name": "audio-comp.service", "component": "audio", "was_enabled": true, "was_active": false}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9i sibling-preservation uninstall"
assert_run_contains "Graphics fix uninstalled" "9i sibling-preservation uninstall"
assert_manifest_svc_absent "9i graphics service record consumed and not reinserted on success"
if python3 - "$MANIFEST_JSON_FILE" << 'PYEOF'; then
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
audio_records = [
    r for r in data.get("records", [])
    if isinstance(r, dict)
    and r.get("target") == "/etc/some-audio.conf"
    and r.get("component") == "audio"
]
audio_services = [
    s for s in data.get("services", [])
    if isinstance(s, dict)
    and s.get("name") == "audio-comp.service"
    and s.get("component") == "audio"
]
graphics_records = [
    r for r in data.get("records", [])
    if isinstance(r, dict) and r.get("component") == "graphics"
]
graphics_services = [
    s for s in data.get("services", [])
    if isinstance(s, dict) and s.get("component") == "graphics"
]
good = (
    len(audio_records) == 1
    and audio_records[0].get("was_existing") is True
    and audio_records[0].get("backup_path") == ""
    and len(audio_services) == 1
    and audio_services[0].get("was_enabled") is True
    and audio_services[0].get("was_active") is False
    and len(graphics_records) == 0
    and len(graphics_services) == 0
)
sys.exit(0 if good else 1)
PYEOF
    ok
else
    fail "9i sibling audio record/service must survive unchanged with all graphics entries consumed"
fi

# 9j Post-apply disable-then-enable reconciliation: captured svc
#    record was_enabled=true was_active=false, unit record
#    was_existing=true. The post-apply must disable BEFORE enabling
#    the restored unit (so installer-era WantedBy links are removed
#    and the exact original enablement set is restored, not merely
#    added to), must end enabled-but-inactive, and must stop rather
#    than start the unit (desired_active=0).
reset_rc2_state
seed_systemctl_state unit-exists enabled
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": false}
  ],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9j post-apply disable-then-enable uninstall"
assert_run_contains "Graphics fix uninstalled" "9j post-apply disable-then-enable uninstall"
assert_run_contains "disable then enable" "9j post-apply disable-then-enable wording"
disable_line_j="$(grep -n '^systemctl disable chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | tail -1 | cut -d: -f1)"
enable_line_j="$(grep -n '^systemctl enable chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | tail -1 | cut -d: -f1)"
if [ -n "$disable_line_j" ] && [ -n "$enable_line_j" ] && [ "$disable_line_j" -lt "$enable_line_j" ]; then
    ok
else
    fail "9j post-apply must disable before enable (last disable line='$disable_line_j' last enable line='$enable_line_j' in stub log)"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9j unit must end enabled (enabled flag missing)"
fi
if [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9j unit must end inactive (active flag present)"
fi
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "9j must not start when desired_active=0"
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "9j post-apply stop attempted when desired_active=0"
assert_manifest_svc_absent "9j consumed service record not reinserted on success"

# Shared seed for 9k-9m: captured service record enabled+active,
# unit record was_existing=true, worker+grub records present.
seed_manifest_graphics_active() {
    seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
}

# 9k Sanitize: captured was_active=true must be rewritten to false
#    in the manifest BEFORE rollback runs, so rollback never starts
#    the installer unit; the post-apply plain start then executes
#    the restored definition exactly once. The stub rollback logs
#    rollback_saw_active=<value> at entry to the stub log.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9k sanitize uninstall"
assert_stub_contains "rollback_saw_active=false" "9k rollback saw sanitized was_active=false"
stop_line_k="$(grep -n '^systemctl stop chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
saw_line_k="$(grep -n '^rollback_saw_active=false$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
start_line_k="$(grep -n '^systemctl start chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$stop_line_k" ] && [ -n "$saw_line_k" ] && [ -n "$start_line_k" ] && [ "$stop_line_k" -lt "$saw_line_k" ] && [ "$saw_line_k" -lt "$start_line_k" ]; then
    ok
else
    fail "9k ordering stop (line '$stop_line_k') < rollback_saw_active=false (line '$saw_line_k') < start (line '$start_line_k')"
fi
start_lines_k="$(grep -c '^systemctl start chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null || true)"
if [ "$start_lines_k" -eq 2 ]; then
    ok
else
    fail "9k exactly one start execution expected (2 stub-log lines: sudo stub + systemctl stub), got $start_lines_k"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9k active flag must be present at end (post-apply start restored it)"
fi
assert_manifest_svc_absent "9k consumed service record not reinserted on success"
assert_journal_absent "9k journal cleared after successful post-apply start"

# 9k-fail Rollback failure after sanitize: the rollback-failure
#     upsert must restore the sanitized record to the captured
#     true/true values for retry.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 ROLLBACK_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9k-fail rollback-fail after sanitize"
assert_stub_contains "rollback_saw_active=false" "9k-fail rollback saw sanitized was_active=false"
assert_run_contains "Rollback of the graphics component failed" "9k-fail rollback-fail wording"
assert_run_contains "was stopped before rollback" "9k-fail owned quiesce-stop note present"
assert_manifest_svc_record true true "9k-fail captured state restored over sanitized record by upsert"
assert_journal_exists "9k-fail journal retained on rollback failure"

# 9l Double uninstall with captured enabled+active: run 1 restores
#     and consumes the record; run 2 (records consumed, no opt-in)
#     must leave the restored service completely untouched.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9l double-uninstall run 1"
assert_manifest_svc_absent "9l run 1 consumed service record"
assert_journal_absent "9l run 1 journal cleared on success"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9l run 1 enabled flag must be intact"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9l run 1 active flag must be intact"
fi

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9l double-uninstall run 2 (consumed records)"
assert_no_service_mutations "9l run 2 must not mutate restored service"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9l run 2 enabled flag must be intact"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9l run 2 active flag must be intact"
fi
assert_stub_not_contains "rm -f" "9l run 2 must not rm restored files"
assert_stub_not_contains "update-grub" "9l run 2 must not regenerate GRUB"
assert_manifest_svc_absent "9l run 2 service record still absent"
assert_journal_absent "9l run 2 unowned retry never creates a journal"

# 9m Regen failure then retry with captured enabled+active: run 1
#     post-apply start restores active despite the regen failure
#     and the marker persists; run 2 (records consumed) regenerates
#     without touching the service at all.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_SUDO_FAIL_PATTERN='*grub*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9m regen-fail uninstall run 1"
assert_pending_marker_exists "9m regen-fail uninstall run 1 marker persists"
assert_journal_absent "9m run 1 service work done: journal cleared while regen marker stays pending"
assert_manifest_svc_absent "9m run 1 consumed service record"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9m run 1 enabled flag must be intact"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9m run 1 active flag must be intact (post-apply start despite regen failure)"
fi

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9m regen-fail retry run 2 (consumed records)"
assert_pending_marker_absent "9m retry run 2 clears marker on regen success"
assert_stub_contains "update-grub" "9m retry run 2 regenerates GRUB from pending marker"
assert_no_service_mutations "9m retry run 2 must not mutate restored service"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9m run 2 enabled flag must be intact"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9m run 2 active flag must be intact"
fi
assert_stub_not_contains "rm -f" "9m run 2 must not rm restored files"

# 9n Admin-installed untracked service (empty manifest lists): without
#    the opt-in the service is left completely alone; with
#    CROS_GRAPHICS_REMOVE_UNTRACKED=1 (and no unit record) it is
#    owned legacy cleanup: stop+disable BEFORE unit removal.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9n admin-untracked uninstall without opt-in"
assert_no_service_mutations "9n without opt-in must not mutate unowned service"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9n without opt-in enabled flag must be intact"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9n without opt-in active flag must be intact"
fi
assert_stub_not_contains "rm -f" "9n without opt-in must preserve untracked files"
assert_run_contains "CROS_GRAPHICS_REMOVE_UNTRACKED" "9n without opt-in warning present"
assert_journal_absent "9n without opt-in: unowned service never gets a journal"

reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9n admin-untracked uninstall with opt-in"
stop_line_n="$(grep -n '^systemctl stop chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
disable_line_n="$(grep -n '^systemctl disable chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
rm_line_n="$(grep -nF 'rm -f /etc/systemd/system/chell-cdclk-fix.service' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$stop_line_n" ] && [ -n "$disable_line_n" ] && [ -n "$rm_line_n" ] && [ "$stop_line_n" -lt "$rm_line_n" ] && [ "$disable_line_n" -lt "$rm_line_n" ]; then
    ok
else
    fail "9n opt-in stop (line '$stop_line_n') and disable (line '$disable_line_n') must precede unit removal (line '$rm_line_n')"
fi
if [ ! -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9n opt-in enabled flag must be cleared"
fi
if [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9n opt-in active flag must be cleared"
fi
assert_stub_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "9n opt-in removes untracked worker"
assert_stub_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "9n opt-in removes untracked unit"
assert_journal_absent "9n opt-in journal cleared after successful owned post-apply"
assert_provenance_absent "9n genuine legacy opt-in writes no provenance tombstone"

# 9o Opt-in guard: the opt-in WITH a unit record (was_existing=true,
#    no service record) is NOT ownership -- a restored original
#    must not be stopped/disabled on a retry-shaped run.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "9o opt-in with unit record uninstall"
assert_no_service_mutations "9o opt-in with unit record must not mutate service"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9o enabled flag must be intact"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9o active flag must be intact"
fi
assert_manifest_svc_absent "9o no service record synthesized"
assert_stub_not_contains "rm -f" "9o tracked paths preserved without rm"

# 9p Duplicate service records abort capture (R6 P1): two valid but
#    contradictory graphics service records (true/true then
#    false/false) for the unit (was_existing=true) must abort at
#    precapture (capture rc 4) BEFORE ownership derivation, journal
#    write, quiesce, sanitize or rollback, leaving the manifest
#    bytes untouched. Mirror of the 9g malformed case, plus
#    byte-preservation and enabled/active survival pins. (Numbered
#    9p onward: 9n/9o above are the admin-untracked cases.)
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-9p.json"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9p duplicate TT/FF service records abort uninstall"
assert_run_contains "malformed" "9p duplicate record wording"
assert_run_contains "duplicate" "9p duplicate rc4 wording"
assert_run_contains "aborting before rollback" "9p duplicate record abort wording"
assert_rollback_absent "9p duplicate records must abort before rollback"
assert_stub_absent "9p duplicate records must abort before any systemctl/sudo call (no service mutations)"
assert_pending_marker_absent "9p capture abort precedes regeneration marker write"
assert_journal_absent "9p capture abort happens before derivation/journal write"
if cmp -s "$SANDBOX/before-9p.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "9p manifest bytes unchanged after duplicate abort (both records survive)"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "9p no .tmp left after duplicate abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9p enabled flag must survive duplicate abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9p active flag must survive duplicate abort"
fi

# 9q Duplicate service records reversed (false/false then
#    true/true): same precapture abort as 9p; record order must not
#    pick a winner.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-9q.json"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9q duplicate FF/TT service records abort uninstall"
assert_run_contains "malformed" "9q duplicate record wording"
assert_run_contains "duplicate" "9q duplicate rc4 wording"
assert_run_contains "aborting before rollback" "9q duplicate record abort wording"
assert_rollback_absent "9q duplicate records must abort before rollback"
assert_stub_absent "9q duplicate records must abort before any systemctl/sudo call (no service mutations)"
assert_pending_marker_absent "9q capture abort precedes regeneration marker write"
assert_journal_absent "9q capture abort happens before derivation/journal write"
if cmp -s "$SANDBOX/before-9q.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "9q manifest bytes unchanged after duplicate abort (both records survive)"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "9q no .tmp left after duplicate abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9q enabled flag must survive duplicate abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9q active flag must survive duplicate abort"
fi

# 9r Valid first / malformed second: capture must validate EVERY
#    matching record, not stop at the valid first match.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": "yes", "was_active": true}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-9r.json"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9r valid-first malformed-second records abort uninstall"
assert_run_contains "malformed" "9r malformed-second record wording"
assert_run_contains "duplicate" "9r duplicate rc4 wording"
assert_run_contains "aborting before rollback" "9r malformed-second abort wording"
assert_rollback_absent "9r valid-first/malformed-second must abort before rollback"
assert_stub_absent "9r valid-first/malformed-second must abort before any systemctl/sudo call"
assert_pending_marker_absent "9r capture abort precedes regeneration marker write"
assert_journal_absent "9r capture abort happens before derivation/journal write"
if cmp -s "$SANDBOX/before-9r.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "9r manifest bytes unchanged after malformed-second abort"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "9r no .tmp left after malformed-second abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9r enabled flag must survive malformed-second abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9r active flag must survive malformed-second abort"
fi

# 9s Malformed first / valid second (regression pin for the old
#    first-match break in the other direction): same abort.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": "yes", "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-9s.json"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9s malformed-first valid-second records abort uninstall"
assert_run_contains "malformed" "9s malformed-first record wording"
assert_run_contains "duplicate" "9s duplicate rc4 wording"
assert_run_contains "aborting before rollback" "9s malformed-first abort wording"
assert_rollback_absent "9s malformed-first/valid-second must abort before rollback"
assert_stub_absent "9s malformed-first/valid-second must abort before any systemctl/sudo call"
assert_pending_marker_absent "9s capture abort precedes regeneration marker write"
assert_journal_absent "9s capture abort happens before derivation/journal write"
if cmp -s "$SANDBOX/before-9s.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "9s manifest bytes unchanged after malformed-first abort"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "9s no .tmp left after malformed-first abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9s enabled flag must survive malformed-first abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9s active flag must survive malformed-first abort"
fi

# 9t Pending journal + duplicate records: even a journal-owned
#    retry must refuse duplicate manifest service records at
#    precapture, before the sanitize-skip log, quiesce or any
#    rewrite. The pre-existing journal and the manifest stay
#    byte-identical; the marker (written before precapture) stays.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
seed_journal 1 1 manifest-service-record 0
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-9t.json"
cp "$JOURNAL_FILE" "$SANDBOX/journal-before-9t.json"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9t pending-journal duplicate records abort uninstall"
assert_run_contains "malformed" "9t duplicate record wording"
assert_run_contains "duplicate" "9t duplicate rc4 wording"
assert_run_contains "aborting before rollback" "9t duplicate record abort wording"
assert_run_not_contains "Skipping sanitize-delete" "9t sanitize-skip log not reached on precapture abort"
assert_rollback_absent "9t pending-journal duplicate must abort before rollback"
assert_stub_absent "9t pending-journal duplicate must abort before any systemctl/sudo call"
assert_pending_marker_absent "9t capture abort precedes regeneration marker write"
assert_journal_exists "9t pre-existing journal retained on precapture abort"
if cmp -s "$SANDBOX/journal-before-9t.json" "$JOURNAL_FILE"; then
    ok
else
    fail "9t journal bytes unchanged after precapture abort"
fi
if cmp -s "$SANDBOX/before-9t.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "9t manifest bytes unchanged after precapture abort (both records survive)"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "9t no .tmp left after precapture abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9t enabled flag must survive precapture abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9t active flag must survive precapture abort"
fi

# 9u Sanitize-delete shape + duplicates: a was_existing=false unit
#    record with duplicate service records and no vendor unit must
#    abort at precapture; the sanitize-delete removal must never
#    run, so BOTH records survive byte-identical. The empty vendor
#    seam dir guarantees no vendor unit host-independently (the
#    capture abort fires before any vendor probe matters).
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-9u.json"
RUN_OUT="$(CROS_GRAPHICS_VENDOR_UNIT_DIRS="$SANDBOX/no-vendor-unit-dir" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "9u sanitize-delete-shape duplicate records abort uninstall"
assert_run_contains "malformed" "9u duplicate record wording"
assert_run_contains "duplicate" "9u duplicate rc4 wording"
assert_run_contains "aborting before rollback" "9u duplicate record abort wording"
assert_run_not_contains "Removed contradictory service record" "9u sanitize-delete removal must not run on precapture abort"
assert_rollback_absent "9u duplicate records must abort before rollback"
assert_stub_absent "9u duplicate records must abort before any systemctl/sudo call"
assert_pending_marker_absent "9u capture abort precedes regeneration marker write"
assert_journal_absent "9u capture abort happens before derivation/journal write"
if cmp -s "$SANDBOX/before-9u.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "9u manifest bytes unchanged after duplicate abort (both records survive)"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "9u no .tmp left after duplicate abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "9u enabled flag must survive duplicate abort"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "9u active flag must survive duplicate abort"
fi

# ---------------------------------------------------------------------------
# 10. First-install durable baseline + uninstall sanitize-delete
#     (Stage R2, finding 2): a fresh install records a durable
#     graphics baseline BEFORE the lib snapshot (append-if-absent,
#     first record wins forever), so a reinstall can never snapshot
#     installer-created enablement as the "original" state; and a
#     legacy contradictory service record (svc present against a
#     was_existing=0 unit record with no vendor unit) is deleted
#     at uninstall so the fresh-install derivation governs.
# ---------------------------------------------------------------------------

assert_manifest_graphics_clean() {
    # $1 label: no graphics services or records remain in the JSON.
    if python3 - "$MANIFEST_JSON_FILE" << 'PYEOF'; then
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
graphics_services = [
    s for s in data.get("services", [])
    if isinstance(s, dict) and s.get("component") == "graphics"
]
graphics_records = [
    r for r in data.get("records", [])
    if isinstance(r, dict) and r.get("component") == "graphics"
]
sys.exit(0 if len(graphics_services) == 0 and len(graphics_records) == 0 else 1)
PYEOF
        ok
    else
        fail "$1: manifest still has graphics services/records"
    fi
}

assert_no_vendor_unit() {
    # $1 label: precondition that no default probe dir ships a
    # vendor chell-cdclk-fix.service on this host (dev and CI).
    local vendor_dir=""
    local found=0
    for vendor_dir in /usr/lib/systemd/system /lib/systemd/system /run/systemd/system /usr/local/lib/systemd/system; do
        if [ -e "$vendor_dir/chell-cdclk-fix.service" ] || [ -L "$vendor_dir/chell-cdclk-fix.service" ]; then
            found=1
        fi
    done
    if [ "$found" -eq 0 ]; then
        ok
    else
        fail "$1: vendor chell-cdclk-fix.service present in a default probe dir (precondition for sanitize-delete case)"
    fi
}

seed_manifest_legacy_contradictory() {
    seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
}

# 10a Fresh -> reinstall -> uninstall -> second uninstall. The
#     first install runs with the unit invisible to the stub
#     manager (unit-exists removed after reset_install_state,
#     enabled/active flags absent, unit-exists-on-enable seeded
#     so the install-time enable creates it): the strict absent
#     pair (is-enabled not-found rc4 + is-active inactive rc4)
#     must record the false/false baseline via the lib capture.
#     Host-independent by construction: the manager state is
#     modelled only by the stub flags, and the baseline no
#     longer consults any real /etc unit file (the old host
#     branch and its cat-fail refusal are gone with the deleted
#     direct probes; section 14 locks the query-error abort).
reset_install_state
rm -f "$STUB_SYSTEMCTL_STATE/unit-exists" "$STUB_SYSTEMCTL_STATE/enabled" "$STUB_SYSTEMCTL_STATE/active"
seed_systemctl_state unit-exists-on-enable
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10a install1 fresh strict-absent install"
assert_manifest_svc_record false false "10a install1 baseline false/false from strict absent-pair lib capture"
svc_line_10a="$(grep -n '^manifest_add_service chell-cdclk-fix.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
unit_line_10a="$(grep -nE "$UNIT_MV_RE" "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$svc_line_10a" ] && [ -n "$unit_line_10a" ] && [ "$svc_line_10a" -lt "$unit_line_10a" ]; then
    ok
else
    fail "10a install1 manifest_add_service (line '$svc_line_10a') must precede unit write (line '$unit_line_10a')"
fi

# 10a continuation: simulate a boot (unit live enabled+active
#     via seeded manager flags), reinstall, uninstall, then a
#     second uninstall. The reinstall must keep the first record
#     even though the live flags now read enabled+active.
seed_systemctl_state enabled active
reset_stub_log
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10a reinstall"
assert_manifest_svc_record false false "10a reinstall keeps exactly one false/false (first baseline wins)"

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10a uninstall tracked"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "10a uninstall disable present (quiesce)"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "10a uninstall must not enable"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "10a uninstall must not start"
assert_manifest_svc_absent "10a uninstall consumed service record"
assert_manifest_graphics_clean "10a uninstall graphics records+services consumed"
assert_journal_absent "10a uninstall journal cleared on success"

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10a second uninstall"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "10a second uninstall must not enable"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "10a second uninstall must not start"
assert_manifest_graphics_clean "10a second uninstall graphics-clean"

# 10b Legacy contradictory record: unit was_existing=false with a
#     true/true service record and no vendor unit. Uninstall must
#     sanitize-delete the record and derive disabled/inactive
#     from the fresh-install unit record (no enable/start), then
#     a second uninstall stays clean and idle.
assert_no_vendor_unit "10b precondition"
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_legacy_contradictory
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10b legacy contradictory uninstall"
assert_run_contains "contradictory service record for originally-absent unit" "10b sanitize-delete wording"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "10b disable present (quiesce via fresh derivation)"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "10b must not enable from the contradictory record"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "10b must not start from the contradictory record"
assert_manifest_svc_absent "10b JSON svc absent at end"
assert_journal_absent "10b journal cleared after sanitize-delete uninstall succeeds"

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10b second uninstall"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "10b second uninstall must not enable"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "10b second uninstall must not start"

# 10b retry: a failed stop leaves the contradictory active record in the
# manifest. The journal must drive its deletion after a successful retry,
# without re-inserting or starting that stale active baseline.
reset_rc2_state
seed_systemctl_state unit-exists enabled active fail-stop
seed_manifest_legacy_contradictory
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10b stop failure preserves service record"
assert_manifest_svc_record true true "10b stop failure retains contradictory service record for safe rollback"
assert_journal_values false false fresh-install-default true "10b stop failure retains deletion journal"
assert_rollback_absent "10b stop failure prevents rollback"
rm -f "$STUB_SYSTEMCTL_STATE/fail-stop"
reset_stub_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10b retry after stop failure completes"
assert_manifest_svc_absent "10b retry does not reinsert contradictory record"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "10b retry does not re-enable contradictory service"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "10b retry does not start contradictory service"
assert_journal_absent "10b retry clears deletion journal"

# 10c Legacy contradictory record + rollback failure: the
#     rollback-failure path must upsert the sanitized false/false
#     baseline for retry, never the contradictory true/true.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_legacy_contradictory
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 ROLLBACK_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10c legacy contradictory rollback-fail uninstall"
assert_run_contains "contradictory service record for originally-absent unit" "10c sanitize-delete wording before rollback"
assert_rollback_called "10c rollback attempted after sanitize-delete"
assert_manifest_svc_record false false "10c sanitized baseline upserted on rollback failure (not true/true)"
assert_journal_values false false fresh-install-default true "10c journal records sanitize_delete=true and fresh-install source on rollback failure"

# 10d Vendor unit present: the same contradictory-looking seed is
#     genuine original state, so NO sanitize-delete: svc record
#     precedence (quiesce stop-only, post-apply disable-then-
#     enable + start), with the R1 was_active sanitize still
#     applied because the record is kept.
reset_rc2_state
mkdir -p "$SANDBOX/vendor-systemd"
printf '[Unit]\nDescription=vendor fixture\n' > "$SANDBOX/vendor-systemd/chell-cdclk-fix.service"
seed_systemctl_state unit-exists enabled active
seed_manifest_legacy_contradictory
RUN_OUT="$(CROS_GRAPHICS_VENDOR_UNIT_DIRS="$SANDBOX/vendor-systemd" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10d vendor-present uninstall"
assert_run_not_contains "contradictory service record for originally-absent unit" "10d must not sanitize-delete when a vendor unit is present"
assert_stub_contains "rollback_saw_active=false" "10d kept record still gets R1 was_active sanitize before rollback"
disable_line_10d="$(grep -n '^systemctl disable chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
saw_line_10d="$(grep -n '^rollback_saw_active=false$' "$STUB_LOG_FILE" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$disable_line_10d" ] && [ -n "$saw_line_10d" ] && [ "$disable_line_10d" -gt "$saw_line_10d" ]; then
    ok
else
    fail "10d quiesce must be stop-only: first disable (line '$disable_line_10d') must follow rollback_saw_active=false (line '$saw_line_10d', i.e. post-apply disable-then-enable)"
fi
assert_stub_contains "systemctl enable chell-cdclk-fix.service" "10d post-apply enable logged (svc precedence)"
assert_stub_contains "systemctl start chell-cdclk-fix.service" "10d post-apply start logged (svc precedence)"
assert_manifest_svc_absent "10d JSON svc absent at end (consumed on success)"

# 10e Legacy-proven reinsert before a failed lib snapshot
#     (section 8.7 analog with ADD_SERVICE_RC=1): pre-seed a
#     was_existing=0 unit record (a PRE-EXISTING record captured
#     before this run's unit backup) with no vendor unit and no
#     service record, so the legacy-proven path reinserts the
#     explicit false/false baseline BEFORE the lib call. The lib
#     then fails (stub ADD_SERVICE_RC injection fires after its
#     log line), the install aborts rc 1, the reinserted baseline
#     stays persisted, and neither worker nor unit is installed.
assert_no_vendor_unit "10e precondition"
reset_install_state
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 ADD_SERVICE_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10e baseline-before-failed-lib-snapshot install"
assert_run_contains "aborting before writing worker/unit" "10e abort before worker/unit wording"
assert_stub_contains "manifest_add_service chell-cdclk-fix.service" "10e lib snapshot attempted after legacy reinsert"
assert_stub_not_contains "install -Dm755" "10e worker NOT installed after lib snapshot failure"
assert_stub_not_contains_re "$WORKER_MV_RE" "10e no worker mv after lib snapshot failure"
assert_stub_not_contains "tee -- /etc/systemd/system/.chell-cdclk.tmp." "10e no unit write after lib snapshot failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "10e no atomic unit install after lib snapshot failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "10e no enable after lib snapshot failure"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "10e no success after lib snapshot failure"
assert_manifest_svc_record false false "10e graphics baseline persisted (exactly one false/false) before lib failure"

# 10f Svc-present refresh short-circuit (Stage-R2 review finding 1):
#     a durable service record (true/true) already recorded must
#     skip the legacy reinsert entirely and take the lib's
#     first-wins no-op (no live re-snapshot), so a manager that
#     cannot cat the unit (no unit-exists flag, stub cat fails)
#     with a vendor unit present still proceeds to
#     write/daemon-reload/enable with the seeded record
#     unchanged. The vendor seam dir keeps the legacy-proven
#     conditions false host-independently (regardless of a host
#     /etc shadow unit). unit-exists-on-enable only materialises
#     unit-exists at the enable verb, preserving cat-fail at
#     baseline time while letting enable succeed. Exactly one
#     true/true record is preserved.
reset_install_state
rm -f "$STUB_SYSTEMCTL_STATE/unit-exists"
seed_systemctl_state unit-exists-on-enable
mkdir -p "$SANDBOX/vendor-systemd"
printf '[Unit]\nDescription=vendor fixture\n' > "$SANDBOX/vendor-systemd/chell-cdclk-fix.service"
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
RUN_OUT="$(CROS_GRAPHICS_VENDOR_UNIT_DIRS="$SANDBOX/vendor-systemd" CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "10f svc-present cat-fail refresh proceeds"
assert_run_contains "baseline already recorded; not re-snapshotting on refresh" "10f short-circuit wording"
assert_run_not_contains "refusing to snapshot guessed baseline" "10f must not refuse a guessed baseline when baseline already recorded"
assert_stub_contains_re "$UNIT_MV_RE" "10f atomic unit install proceeds"
assert_stub_contains "systemctl daemon-reload" "10f daemon-reload proceeds"
assert_stub_contains "systemctl enable chell-cdclk-fix.service" "10f enable proceeds"
assert_manifest_svc_record true true "10f seeded baseline unchanged (exactly one true/true, no re-snapshot/reinsert overwrite)"

# 10g/10g2/10h Corrupt-manifest install preflight (Stage R4):
#     a NOT-JSON manifest folds to rc 1 under the current lib's
#     manifest_has_target, so the rc > 1 probe in §8.1 cannot see
#     it; the parse/shape capture validation added before the
#     first backup on both install entry points must abort there
#     instead, leaving the manifest bytes untouched (the stub
#     manifest_add_entry would otherwise reset NOT-JSON to empty,
#     modelling the real lib). MANIFEST_HAS_TARGET_RC=1 models
#     the current-lib fold. Seeding happens AFTER
#     reset_install_state, which removes the manifest.
# 10g --install-service with NOT-JSON manifest: capture rc 3.
reset_install_state
printf 'NOT JSON\n' > "$MANIFEST_JSON_FILE"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10g NOT-JSON --install-service preflight abort"
assert_run_contains "install manifest corrupt/unreadable" "10g preflight wording"
assert_run_contains "capture rc=3" "10g parse-validation capture rc"
assert_run_contains "$MANIFEST_JSON_FILE" "10g preflight wording includes manifest path"
assert_run_contains "aborting before install" "10g preflight abort wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "10g no success after preflight abort"
assert_stub_absent "10g preflight before first backup: no sudo/manifest write at all"
if printf 'NOT JSON\n' | cmp -s - "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "10g manifest bytes unchanged after preflight abort"
fi

# 10g2 --install-service with a shape-invalid manifest
#     (services is an object, not a list): capture rc 4 abort,
#     bytes unchanged.
reset_install_state
printf '%s\n' '{"version":"2.0","records":[],"services":{},"groups":[]}' > "$MANIFEST_JSON_FILE"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10g2 services-nonlist --install-service preflight abort"
assert_run_contains "install manifest corrupt/unreadable" "10g2 preflight wording"
assert_run_contains "capture rc=4" "10g2 shape-validation capture rc"
assert_run_contains "aborting before install" "10g2 preflight abort wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "10g2 no success after preflight abort"
assert_stub_absent "10g2 preflight before first backup: no sudo/manifest write at all"
if printf '%s\n' '{"version":"2.0","records":[],"services":{},"groups":[]}' | cmp -s - "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "10g2 manifest bytes unchanged after preflight abort"
fi

# 10h Default install path (no subcommand) with NOT-JSON
#     manifest: the default-path preflight fires after the
#     backup-libs guard and before the diagnosis section / first
#     GRUB backup, so the stub log stays empty and the diagnosis
#     heading is never printed.
reset_install_state
printf 'NOT JSON\n' > "$MANIFEST_JSON_FILE"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10h NOT-JSON default-path preflight abort"
assert_run_contains "install manifest corrupt/unreadable" "10h preflight wording"
assert_run_contains "capture rc=3" "10h parse-validation capture rc"
assert_run_contains "$MANIFEST_JSON_FILE" "10h preflight wording includes manifest path"
assert_run_contains "aborting before install" "10h preflight abort wording"
assert_run_not_contains "Graphics & Display Pipeline Diagnosis" "10h preflight before diagnosis section"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "10h no success after preflight abort"
assert_stub_absent "10h preflight before first GRUB backup: no sudo/manifest write at all"
if printf 'NOT JSON\n' | cmp -s - "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "10h manifest bytes unchanged after preflight abort"
fi

# 10i Duplicate service records on --install-service (R6 P1): the
#     parse/shape capture preflight must refuse a manifest with two
#     graphics service records (capture rc 4) before the first
#     backup, the lib snapshot or any worker/unit write, leaving
#     the manifest bytes untouched.
reset_install_state
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-10i.json"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10i duplicate-service --install-service preflight abort"
assert_run_contains "install manifest corrupt/unreadable" "10i preflight wording"
assert_run_contains "capture rc=4" "10i duplicate-validation capture rc"
assert_run_contains "aborting before install" "10i preflight abort wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "10i no success after preflight abort"
assert_stub_absent "10i preflight before first backup: no sudo/manifest write at all"
assert_stub_not_contains "manifest_add_service chell-cdclk-fix.service" "10i capture preflight aborts before lib snapshot"
assert_stub_not_contains "install -Dm755" "10i no worker install after preflight abort"
if cmp -s "$SANDBOX/before-10i.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "10i manifest bytes unchanged after preflight abort (both records survive)"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "10i no .tmp left after preflight abort"
fi

# 10j Duplicate service records on the default install path (no
#     subcommand): the default-path capture preflight refuses the
#     same manifest (capture rc 4) before the diagnosis section or
#     the first GRUB backup, leaving bytes untouched.
reset_install_state
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true},
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
cp "$MANIFEST_JSON_FILE" "$SANDBOX/before-10j.json"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "10j duplicate-service default-path preflight abort"
assert_run_contains "install manifest corrupt/unreadable" "10j preflight wording"
assert_run_contains "capture rc=4" "10j duplicate-validation capture rc"
assert_run_contains "aborting before install" "10j preflight abort wording"
assert_run_not_contains "Graphics & Display Pipeline Diagnosis" "10j preflight before diagnosis section"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "10j no success after preflight abort"
assert_stub_absent "10j preflight before first GRUB backup: no sudo/manifest write at all"
if cmp -s "$SANDBOX/before-10j.json" "$MANIFEST_JSON_FILE"; then
    ok
else
    fail "10j manifest bytes unchanged after preflight abort (both records survive)"
fi
if [ ! -e "$MANIFEST_JSON_FILE.tmp" ]; then
    ok
else
    fail "10j no .tmp left after preflight abort"
fi

# ---------------------------------------------------------------------------
# 11. Interruption-safe service baseline / journal recovery (Stage R1):
#     kill the uninstall at each durable boundary (before/after rollback
#     consumed the manifest, and at post-apply start entry) and prove a
#     retry re-applies the ORIGINAL enabled+active state from the journal
#     even when the manifest record is gone. A malformed journal aborts
#     before ANY mutation; dry-run only probes existence.
# ---------------------------------------------------------------------------

# 11a Kill before rollback consumes the manifest (W2). Run 1 uses the
#     §9k seed: captured true/true is sanitized to true/false in the
#     manifest before rollback; the kill lands after rollback_saw_active
#     is logged but before consumption. The journal still holds the
#     original true/true.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(STUB_ROLLBACK_KILL=before-consume MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 137 "11a run 1 killed before rollback consumption"
assert_journal_values true true manifest-service-record false "11a journal keeps original true/true across kill"
assert_manifest_svc_record true false "11a in-manifest record sanitized to was_active=false on kill"
assert_stub_contains "rollback_saw_active=false" "11a rollback never saw an active record"
if [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11a active flag must be cleared by quiesce stop"
fi
assert_pending_marker_exists "11a marker persists across kill"
# Retry: reset logs only. Consumer flag, journal and marker are untouched.
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11a retry resumes from journal"
assert_run_contains "pending-journal" "11a retry reports journal ownership/source"
assert_run_contains "Resuming interrupted uninstall" "11a retry resume wording"
assert_run_contains "does not re-snapshot" "11a retry must not re-snapshot from the sanitized record"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "11a retry must end enabled"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11a retry must end active (original active restored from journal)"
fi
assert_journal_absent "11a retry clears journal after successful post-apply"
assert_manifest_svc_absent "11a retry consumes the sanitized service record again"
start_lines_11a="$(grep -c '^systemctl start chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null || true)"
if [ "$start_lines_11a" -eq 2 ]; then
    ok
else
    fail "11a exactly one applied start expected (sudo + delegated lines), got '$start_lines_11a'"
fi
assert_stub_not_contains "rm -f" "11a retry must not rm restored/untracked files"

# 11b Kill after rollback consumed the manifest (W4): the journal is the
#     only surviving source of the true/true state. The retry must be
#     journal-owned (NOT the unowned skip), disable-then-enable and
#     start the restored unit, and clear the journal.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(STUB_ROLLBACK_KILL=after-consume MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 137 "11b run 1 killed after rollback consumption"
assert_journal_values true true manifest-service-record false "11b journal survives consumption"
assert_manifest_svc_absent "11b run 1 manifest service record consumed"
if [ -f "$RC2_STATE_DIR/consumed" ]; then
    ok
else
    fail "11b consumed marker must be set by run 1"
fi
assert_pending_marker_exists "11b marker persists across kill"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11b retry resumes from journal with consumed manifest"
assert_run_contains "pending-journal" "11b retry reports journal ownership/source"
assert_run_contains "Skipping sanitize-delete" "11b retry skips sanitize-delete on journal replay"
disable_line_11b="$(grep -n '^systemctl disable chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | tail -1 | cut -d: -f1)"
enable_line_11b="$(grep -n '^systemctl enable chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null | tail -1 | cut -d: -f1)"
if [ -n "$disable_line_11b" ] && [ -n "$enable_line_11b" ] && [ "$disable_line_11b" -lt "$enable_line_11b" ]; then
    ok
else
    fail "11b retry must disable before enable (disable='$disable_line_11b' enable='$enable_line_11b')"
fi
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "11b retry quiesce stop"
assert_stub_contains "systemctl start chell-cdclk-fix.service" "11b retry re-applies original active state"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "11b retry must end enabled"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11b retry must end active"
fi
assert_stub_not_contains "rm -f" "11b consumed-record retry must preserve files"
assert_journal_absent "11b retry clears journal after successful post-apply"
assert_pending_marker_absent "11b retry still clears the regen marker on regen success"

# 11c Kill at post-apply start entry (W5): the start call is logged but
#     the active flag is never set. The retry must apply the start
#     exactly once (two stub-log lines: sudo + delegated) and end active.
reset_rc2_state
seed_systemctl_state unit-exists enabled active kill-on-start
seed_manifest_graphics_active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 137 "11c run 1 killed at post-apply start entry"
assert_journal_values true true manifest-service-record false "11c journal present after start-window kill"
assert_stub_contains "systemctl start chell-cdclk-fix.service" "11c start entry logged before kill"
if [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11c active flag must NOT be set: kill precedes flag-setting in the start stub"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "11c enabled flag must survive (enable completed before start)"
fi
start_lines_11c_run1="$(grep -c '^systemctl start chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null || true)"
if [ "$start_lines_11c_run1" -eq 2 ]; then
    ok
else
    fail "11c run 1 start logged twice (sudo + delegated), got '$start_lines_11c_run1'"
fi
assert_pending_marker_exists "11c marker persists across start-window kill"
rm -f "$STUB_SYSTEMCTL_STATE/kill-on-start"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11c retry completes from journal"
assert_run_contains "pending-journal" "11c retry reports journal ownership/source"
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11c retry must end active"
fi
start_lines_11c_run2="$(grep -c '^systemctl start chell-cdclk-fix\.service$' "$STUB_LOG_FILE" 2> /dev/null || true)"
if [ "$start_lines_11c_run2" -eq 2 ]; then
    ok
else
    fail "11c retry must start exactly once (sudo + delegated lines), got '$start_lines_11c_run2'"
fi
assert_journal_absent "11c retry clears journal after successful post-apply"
assert_stub_not_contains "rm -f" "11c retry must not rm restored/untracked files"

# 11d Malformed journal: read happens before the tracked gate, marker
#     write, capture and rollback, so a garbage or type-wrong/skew-
#     version journal aborts with rc 1 at rc0 -- no mutation at all.
assert_uninstall_aborts_on_journal() {
    # $1=label: shared abort assertions for malformed-journal cases.
    assert_run_rc 1 "$1 rc 1"
    assert_rollback_absent "$1 rollback never invoked"
    assert_stub_absent "$1 no sudo/systemctl call"
    assert_manifest_svc_record true true "$1 captured service record untouched"
    assert_journal_exists "$1 malformed journal left in place for manual repair"
    assert_pending_marker_absent "$1 abort precedes marker write"
    assert_run_contains "$JOURNAL_FILE" "$1 error names the journal path"
}
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
printf 'garbage-not-json\n' > "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_uninstall_aborts_on_journal "11d garbage journal"
assert_run_contains "malformed" "11d garbage journal malformed wording"
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
printf '%s\n' '{"version":1,"unit":"chell-cdclk-fix.service","desired_enabled":true,"desired_active":"yes","source":"manifest-service-record","sanitize_delete":false}' > "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_uninstall_aborts_on_journal "11d type-wrong journal"
# Version skew is rejected too (strict schema, no forward compat).
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
printf '%s\n' '{"version":2,"unit":"chell-cdclk-fix.service","desired_enabled":true,"desired_active":true,"source":"manifest-service-record","sanitize_delete":false}' > "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_uninstall_aborts_on_journal "11d version skew journal"
# Dry-run: existence-only preview wording, never parse/write/clear.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
printf 'garbage-not-json\n' > "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11d dry-run does not abort on malformed journal"
assert_run_contains "complete a pending interrupted uninstall recorded in $JOURNAL_FILE" "11d dry-run mentions the journal from existence probe only"
assert_journal_exists "11d dry-run leaves journal in place"
if printf 'garbage-not-json\n' | cmp -s - "$JOURNAL_FILE"; then
    ok
else
    fail "11d dry-run must leave journal bytes identical"
fi
assert_rollback_absent "11d dry-run never invokes rollback"
assert_stub_absent "11d dry-run never invokes sudo"

# 11e Journal precedence over a hand-seeded sanitized manifest
#     (true/false): the journal's true/true must win and restore active.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": false}
  ],
  "groups": []
}
JSON
seed_journal 1 1 manifest-service-record 0
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11e journal-over-sanitized-manifest uninstall"
assert_run_contains "pending-journal" "11e journal source wins over captured true/false"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "11e unit must end enabled"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11e unit must end active from journal (not the sanitized manifest)"
fi
assert_journal_absent "11e journal cleared after precedence apply"
assert_manifest_svc_absent "11e manifest service record consumed"

# 11f Opt-in-shaped retry WITHOUT the opt-in env: a consumed manifest
#     (U=0, no service record) plus a journal false/false
#     explicit-legacy-cleanup still owns the service, so quiesce
#     stop+disable fires and no enable/start or rm happens.
reset_rc2_state
# Redirect the two real paths so this case is independent of host files.
legacy_copy="$RC2_ROOT/scripts/legacy-retry.sh"
sed -e "s|^    local installed_script=.*|    local installed_script=\"$SANDBOX/legacy-worker\"|" \
    -e "s|^    local service_file=.*|    local service_file=\"$SANDBOX/legacy-unit\"|" \
    "$RC2_BIN" > "$legacy_copy"
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
JSON
touch "$RC2_STATE_DIR/consumed"
seed_journal 0 0 explicit-legacy-cleanup 0
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$legacy_copy" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11f opt-in-retry without opt-in env"
assert_run_contains "pending-journal" "11f journal owns despite consumed manifest and no CROS_GRAPHICS_REMOVE_UNTRACKED"
assert_stub_contains "rollback_saw_active=absent" "11f capture U=0: no service record survived rollback"
assert_stub_contains "systemctl stop chell-cdclk-fix.service" "11f quiesce stop fires from journal"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "11f quiesce disable fires (desired_enabled=0)"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "11f must not enable"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "11f must not start"
if [ ! -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "11f enabled flag must be cleared"
fi
if [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "11f active flag must be cleared"
fi
assert_stub_not_contains "rm -f" "11f no opt-in: preserved files must not be rm-ed"
assert_journal_absent "11f journal cleared after successful owned apply"
assert_provenance_exists "11f journal retry writes provenance tombstone (not cleared by uninstall success)"

# 11g. The opt-in journal was written but neither file was removed.
# A retry must reconcile the service without deleting the leftovers
# or claiming that the requested legacy cleanup finished.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{"version":"2.0","records":[],"services":[],"groups":[]}
JSON
seed_journal 0 0 explicit-legacy-cleanup 0
printf 'worker\n' > "$SANDBOX/legacy-worker"
ln -s nonexistent "$SANDBOX/legacy-unit"
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$legacy_copy" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "11g interrupted legacy cleanup remains incomplete"
assert_run_contains "Interrupted legacy cleanup incomplete: $SANDBOX/legacy-worker" "11g worker requires manual verification"
assert_run_contains "Interrupted legacy cleanup incomplete: $SANDBOX/legacy-unit" "11g dangling unit requires manual verification"
assert_run_not_contains "Graphics fix uninstalled" "11g no false success"
assert_stub_not_contains "rm -f $SANDBOX/legacy-" "11g retry preserves ambiguous files"
assert_stub_contains "systemctl disable chell-cdclk-fix.service" "11g reconcile journaled service"
assert_journal_exists "11g unfinished file obligation retained"
reset_stub_log
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$legacy_copy" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "11g second retry still reports leftovers"
assert_run_contains "Interrupted legacy cleanup incomplete: $SANDBOX/legacy-worker" "11g second retry reports worker"
assert_stub_not_contains "rm -f $SANDBOX/legacy-" "11g second retry preserves files"
assert_journal_exists "11g second retry retains obligation"
rm -f "$SANDBOX/legacy-worker" "$SANDBOX/legacy-unit"
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$legacy_copy" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "11g verified absence resolves obligation"
assert_journal_absent "11g journal cleared after verified absence"
assert_provenance_exists "11g provenance remains"

# 11h. The initial opt-in leaves a worker behind even though service
# reconciliation succeeds and the untracked unit is already absent.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{"version":"2.0","records":[],"services":[],"groups":[]}
JSON
printf 'worker\n' > "$SANDBOX/legacy-worker"
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_SUDO_FAIL_PATTERN="rm -f $SANDBOX/legacy-worker" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$legacy_copy" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "11h first worker removal fails"
assert_run_contains "Failed to remove untracked $SANDBOX/legacy-worker" "11h injected worker failure"
assert_run_contains "Interrupted legacy cleanup incomplete: $SANDBOX/legacy-worker" "11h first run verifies leftovers"
assert_journal_exists "11h preserved obligation on first failure"
reset_stub_log
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$legacy_copy" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "11h retry cannot silently abandon cleanup"
assert_stub_not_contains "rm -f $SANDBOX/legacy-" "11h retry never deletes an ambiguous leftover"
assert_journal_exists "11h retry preserves journal"
rm -f "$SANDBOX/legacy-worker"

# Shared-only ownership conservatively blocks legacy cleanup on both runs.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
shared_copy="$RC2_ROOT/scripts/shared-retry.sh"
sed -e "s|^    local installed_script=.*|    local installed_script=\"$SANDBOX/chell-cdclk-fix.sh\"|" \
    -e "s|^    local service_file=.*|    local service_file=\"$SANDBOX/chell-cdclk-fix.service\"|" \
    "$RC2_BIN" > "$shared_copy"
seed_manifest_json << 'JSON'
{"version":"2.0","records":[{"target":"/etc/modprobe.d/99-hp-chell-power.conf","component":"power","components":["power","graphics"],"was_existing":false,"backup_path":""}],"services":[],"groups":[]}
JSON
printf 'original worker\n' > "$SANDBOX/chell-cdclk-fix.sh"
printf 'original unit\n' > "$SANDBOX/chell-cdclk-fix.service"
for attempt in 1 2; do
    reset_stub_log
    rm -f "$RC2_STATE_DIR/consumed"
    RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_RC=0 MANIFEST_HAS_TARGET_WORKER_RC=1 MANIFEST_HAS_TARGET_UNIT_RC=1 MANIFEST_HAS_TARGET_GRUB_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$shared_copy" --uninstall 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "shared attempt $attempt succeeds"
    assert_provenance_exists "shared attempt $attempt records provenance"
    assert_stub_not_contains "rm -f $SANDBOX/chell-cdclk" "shared attempt $attempt preserves originals"
    assert_stub_not_contains "systemctl disable chell-cdclk-fix.service" "shared attempt $attempt does not own service"
    assert_manifest_record_present "/etc/modprobe.d/99-hp-chell-power.conf" power "shared attempt $attempt retains power record"
    assert_stub_contains "update-initramfs -u" "shared attempt $attempt regenerates initramfs"
done
assert_file_contains "original worker" "$SANDBOX/chell-cdclk-fix.sh" "shared worker preserved"
assert_file_contains "original unit" "$SANDBOX/chell-cdclk-fix.service" "shared unit preserved"

# ---------------------------------------------------------------------------
# 12. R2 (round 3 finding 2): symlink-safe atomic writes + backup
#     verification. Dynamic failure injections use the log-only sudo
#     stub (which never actually creates the staging file), so the
#     cleanup `rm -f` line proves the cleanup branch was reached.
# ---------------------------------------------------------------------------

# 12a Unit final mv fails: rc1, cleanup attempted, no daemon/enable/success.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*mv -fT * /etc/systemd/system/chell-cdclk-fix.service*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "12a unit mv failure aborts"
assert_run_contains "Failed to write /etc/systemd/system/chell-cdclk-fix.service" "12a unit mv failure wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "12a no success after unit mv failure"
assert_stub_contains_re "$UNIT_MV_RE" "12a unit mv attempted"
assert_stub_contains_re 'rm -f /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+$' "12a staging cleanup after unit mv failure"
assert_stub_not_contains "systemctl daemon-reload" "12a no daemon-reload after unit mv failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "12a no enable after unit mv failure"

# 12b Unit staging tee fails: same cleanup contract.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN="*tee -- /etc/systemd/system/.chell-cdclk.tmp.*" STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "12b unit staging tee failure aborts"
assert_run_contains "Failed to write /etc/systemd/system/chell-cdclk-fix.service" "12b unit tee failure wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "12b no success after unit tee failure"
assert_stub_contains_re "tee -- /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+" "12b staging tee attempted"
assert_stub_contains_re 'rm -f /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+$' "12b staging cleanup after tee failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "12b no unit mv after tee failure"
assert_stub_not_contains "systemctl daemon-reload" "12b no daemon-reload after tee failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "12b no enable after tee failure"

# 12b2 Modprobe embedded-fallback staging tee fails (default path):
#     RC2_BIN has no power/ tree, so the embedded options branch runs
#     (fix-graphics.sh:3101); its staging tee failure must abort before
#     the success claim and before any GRUB regeneration, with the
#     initramfs retry marker (written first, :3091) retained.
reset_install_state
MODPROBE_FIXTURE_CONF="$SANDBOX/modprobe.d/99-hp-chell-power.conf"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/ /etc/ /usr/" CROS_GRAPHICS_MODPROBE_CONF="$MODPROBE_FIXTURE_CONF" CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN="*tee -- $SANDBOX/modprobe.d/.chell-cdclk.tmp.*" STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "12b2 modprobe staging tee failure aborts"
assert_run_contains "Failed to write $MODPROBE_FIXTURE_CONF" "12b2 modprobe tee failure wording"
assert_run_not_contains "Installed $MODPROBE_FIXTURE_CONF" "12b2 no success after modprobe tee failure"
assert_stub_contains_re 'tee -- '"$SANDBOX"'/modprobe\.d/\.chell-cdclk\.tmp\.[0-9]+' "12b2 modprobe staging tee attempted"
assert_stub_contains_re 'rm -f '"$SANDBOX"'/modprobe\.d/\.chell-cdclk\.tmp\.[0-9]+$' "12b2 modprobe staging cleanup after tee failure"
assert_stub_not_contains_re 'mv -fT '"$SANDBOX"'/modprobe\.d/\.chell-cdclk\.tmp\.[0-9]+ '"$SANDBOX"'/modprobe\.d/99-hp-chell-power\.conf$' "12b2 no modprobe mv after tee failure"
assert_stub_not_contains "update-grub" "12b2 no GRUB regeneration after modprobe tee failure"
assert_stub_not_contains "grub-mkconfig" "12b2 no grub-mkconfig after modprobe tee failure"
if [ -f "$CROS_ENABLEMENT_MANIFEST_DIR/graphics-initramfs-regen.pending" ]; then
    ok
else
    fail "12b2 initramfs pending-regen marker retained after modprobe tee failure"
fi

# 12c Unit staging chmod fails: cleanup still runs, no mv.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*chmod 644 /etc/systemd/system/.chell-cdclk.tmp.*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "12c staging chmod failure aborts"
assert_run_contains "Failed to write /etc/systemd/system/chell-cdclk-fix.service" "12c staging chmod failure wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "12c no success after chmod failure"
assert_stub_contains_re 'chmod 644 /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+' "12c staging chmod attempted"
assert_stub_contains_re 'rm -f /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+$' "12c staging cleanup after chmod failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "12c no unit mv after chmod failure"
assert_stub_not_contains "systemctl daemon-reload" "12c no daemon-reload after chmod failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "12c no enable after chmod failure"

# 12d Worker final mv fails: worker staging cleaned, unit never touched.
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*mv -fT * /usr/local/bin/chell-cdclk-fix.sh' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "12d worker mv failure aborts"
assert_run_contains "Failed to install /usr/local/bin/chell-cdclk-fix.sh" "12d worker mv failure wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "12d no success after worker mv failure"
assert_stub_contains_re "$WORKER_MV_RE" "12d worker mv attempted"
assert_stub_contains_re 'rm -f /usr/local/bin/\.chell-cdclk\.tmp\.[0-9]+$' "12d worker staging cleanup after mv failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "12d no unit install after worker mv failure"
assert_stub_not_contains "systemctl daemon-reload" "12d no daemon-reload after worker mv failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "12d no enable after worker mv failure"

# 12e Unit directory creation fails: abort before any staging write
#     (no staging file was created, so no cleanup line is expected).
reset_install_state
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*mkdir -p /etc/systemd/system*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "12e unit mkdir failure aborts"
assert_run_contains "Failed to write /etc/systemd/system/chell-cdclk-fix.service" "12e unit mkdir failure wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "12e no success after mkdir failure"
assert_stub_contains "mkdir -p /etc/systemd/system" "12e unit dir creation attempted"
assert_stub_not_contains_re "tee -- /etc/systemd/system/\.chell-cdclk\.tmp\.[0-9]+" "12e no staging write after mkdir failure"
assert_stub_not_contains_re "$UNIT_MV_RE" "12e no unit mv after mkdir failure"
assert_stub_not_contains "systemctl daemon-reload" "12e no daemon-reload after mkdir failure"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "12e no enable after mkdir failure"

# 12f Static structure pins for the locked design (R2 + Stage B).
assert_file_contains 'mv -fT "$tmp" "$dest"' "$GRAPHICS_SCRIPT" "R2/Stage B atomic rename via mv -fT staging to dest"
assert_file_not_contains 'sudo mv -f "' "$GRAPHICS_SCRIPT" "Stage B no non-T sudo mv remains"
assert_file_contains '[ -L "$path" ] && [ -d "$path" ]' "$GRAPHICS_SCRIPT" "Stage B directory-symlink refusal predicate"
assert_file_contains 'not a regular file after atomic replace' "$GRAPHICS_SCRIPT" "Stage B post-install verification wording"
assert_file_contains '.chell-cdclk.tmp.$$' "$GRAPHICS_SCRIPT" "R2 deterministic PID-staged tmp name"
assert_file_contains 'graphics_refuse_nonregular "$installed_script"' "$GRAPHICS_SCRIPT" "R2 worker non-regular refusal"
assert_file_contains 'graphics_refuse_nonregular "$service_file"' "$GRAPHICS_SCRIPT" "R2 unit non-regular refusal"
assert_file_contains 'graphics_refuse_nonregular "$MODPROBE_CONF"' "$GRAPHICS_SCRIPT" "R2 modprobe non-regular refusal"
assert_file_contains 'graphics_backup_checked' "$GRAPHICS_SCRIPT" "R2 backup verification helper present"
assert_file_not_contains "cat > '\$service_file'" "$GRAPHICS_SCRIPT" "R2 no direct unit cat write"
assert_file_not_contains "cat > '\$MODPROBE_CONF'" "$GRAPHICS_SCRIPT" "R2 no direct modprobe cat write"
assert_file_not_contains "chmod 644 \"\$service_file\"" "$GRAPHICS_SCRIPT" "R2 no separate unit chmod"
assert_file_not_contains "chmod 644 \"\$MODPROBE_CONF\"" "$GRAPHICS_SCRIPT" "R2 no separate modprobe chmod"
assert_file_not_contains "\"\$SCRIPT_DIR/fix-graphics.sh\" \"\$installed_script\"" "$GRAPHICS_SCRIPT" "R2 no direct worker install into destination"

atomic_mv_count="$(grep -c 'sudo mv -fT' "$GRAPHICS_SCRIPT")"
if [ "$atomic_mv_count" -eq 6 ]; then
    ok
else
    fail "Stage B expected 6 sudo mv -fT call sites (2 atomic writers + 4 journal/marker/provenance sudo branches), got $atomic_mv_count"
fi
# Journal/marker writers (Stage 3): every pending rename is -fT (2
# direct + 2 sudo) so a directory-symlink destination is replaced
# itself, never entered; no plain pending rename remains. The pin
# patterns match code lines only (no comment carries these strings).
pending_mv_count="$(grep -cF 'mv -fT "$pending_tmp" "$pending_file"' "$GRAPHICS_SCRIPT")"
if [ "$pending_mv_count" -eq 4 ]; then
    ok
else
    fail "Stage 3 expected 4 pending mv -fT call sites (2 direct + 2 sudo), got $pending_mv_count"
fi
pending_plain_mv_count="$(grep -cF 'mv "$pending_tmp"' "$GRAPHICS_SCRIPT" || true)"
if [ "$pending_plain_mv_count" -eq 0 ]; then
    ok
else
    fail "Stage 3 expected 0 plain pending mv call sites, got $pending_plain_mv_count"
fi
# Root-only directories hide both absent and present recovery files.
# Simulate privileged access in a subshell, restoring permissions before
# leaving. No real sudo, systemctl, or installed paths are used here.
if [ "$(id -u)" -ne 0 ]; then
    hidden_dir="$SANDBOX/hidden-manifest"
    mkdir -p "$hidden_dir"
    sed '/^# Parse CLI arguments/,$d' "$RC2_BIN" > "$RC2_ROOT/scripts/recovery-helpers.sh"
    if (
        set +e
        export CROS_ENABLEMENT_MANIFEST_DIR="$hidden_dir"
        # shellcheck disable=SC1091
        source "$RC2_ROOT/scripts/recovery-helpers.sh"
        set +e
        sudo() {
            local status=0
            if [ "${1:-}" = "-n" ]; then shift; fi
            case "$1" in
                true) return 0 ;;
                python3 | rm) ;;
                *) return 1 ;;
            esac
            if [ "$1" = rm ] && [ "${LEAVE_MARKER:-0}" = 1 ]; then
                return 0
            fi
            chmod 700 "$hidden_dir" || return 1
            "$@" || status=$?
            chmod 000 "$hidden_dir" || return 1
            return "$status"
        }
        touch "$(graphics_pending_regen_file)" "$(graphics_uninstall_provenance_file)"
        chmod 000 "$hidden_dir"
        graphics_check_uninstall_journal || exit 1
        graphics_uninstall_provenance_exists || exit 2
        graphics_pending_regen_exists || exit 3
        graphics_pending_regen_clear
        if graphics_pending_regen_exists; then exit 4; fi
        chmod 700 "$hidden_dir"
        ln -s missing "$(graphics_pending_service_state_file)"
        chmod 000 "$hidden_dir"
        if graphics_check_uninstall_journal; then exit 5; fi
        if LEAVE_MARKER=1 CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 graphics_check_uninstall_journal; then exit 6; fi
        CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 graphics_check_uninstall_journal || exit 7
        if graphics_pending_service_state_exists; then exit 8; fi
        exit 0
    ) > "$SANDBOX/hidden.log" 2>&1; then
        ok
    else
        fail "hidden recovery files (step $?): $(cat "$SANDBOX/hidden.log")"
    fi
    chmod 700 "$hidden_dir"
else
    echo "SKIP: hidden recovery files (root bypasses DAC)"
fi
# Capture, detector, journal and marker probes must still use lstat.
lstat_count="$(grep -F 'os.lstat' "$GRAPHICS_SCRIPT" | grep -cvE '^[[:space:]]*#' || true)"
if [ "$lstat_count" -ge 4 ]; then
    ok
else
    fail "expected lstat guards for all four recovery readers, got $lstat_count"
fi
postcheck_count="$(grep -c 'not a regular file after atomic replace' "$GRAPHICS_SCRIPT")"
if [ "$postcheck_count" -eq 2 ]; then
    ok
else
    fail "Stage B expected 2 post-install verification messages, got $postcheck_count"
fi
modprobe_refuse_count="$(grep -cF 'graphics_refuse_nonregular "$MODPROBE_CONF"' "$GRAPHICS_SCRIPT")"
if [ "$modprobe_refuse_count" -eq 2 ]; then
    ok
else
    fail "Stage B expected 2 modprobe non-regular refusals (upfront + per-site), got $modprobe_refuse_count"
fi
# The UPFRONT default-path refusal must precede the GRUB sed (the later
# per-site modprobe refusal sits after it, so compare FIRST occurrences).
modprobe_refuse_line="$(grep -nF 'graphics_refuse_nonregular "$MODPROBE_CONF"' "$GRAPHICS_SCRIPT" 2> /dev/null | head -1 | cut -d: -f1)"
grub_sed_line="$(grep -nF 'sudo sed -i ' "$GRAPHICS_SCRIPT" 2> /dev/null | head -1 | cut -d: -f1)"
if [ -n "$modprobe_refuse_line" ] && [ -n "$grub_sed_line" ] && [ "$modprobe_refuse_line" -lt "$grub_sed_line" ]; then
    ok
else
    fail "Stage B first modprobe refusal (line '$modprobe_refuse_line') must precede the GRUB sed (line '$grub_sed_line')"
fi
backup_checked_count="$(grep -c 'graphics_backup_checked "' "$GRAPHICS_SCRIPT")"
if [ "$backup_checked_count" -eq 4 ]; then
    ok
else
    fail "R2 expected 4 graphics_backup_checked call sites, got $backup_checked_count"
fi
backup_lib_count="$(grep -c 'backup_file_manifest_aware "' "$GRAPHICS_SCRIPT")"
if [ "$backup_lib_count" -eq 1 ]; then
    ok
else
    fail "R2 expected 1 direct backup_file_manifest_aware call (inside the helper), got $backup_lib_count"
fi
# Dangling-unit routing: post-apply selection must route on test -e
# ONLY (a dangling symlink is not a loadable unit; with no loadable
# file the manager queries decide present-vs-absent), and the
# quiesce absent proof must require ! -e without ! -L (a dangling
# link has no loadable referent, so the absent pair can still prove
# absence). The positive pins match the exact code lines only: the
# install-time existed_service test is '-e ... || -L ...' and
# matches neither. The -L count pin counts code lines only
# (comments excluded, as for the runner probes above) and must stay
# at exactly 1 -- the install existed_service test, whose
# backup/replace semantics intentionally treat a dangling link as
# pre-existing. Re-adding -L routing to selection or quiesce raises
# the count and fails here.
svc_present_e_count="$(grep -cE 'if \[ -e "\$service_file" \]; then' "$GRAPHICS_SCRIPT" || true)"
if [ "$svc_present_e_count" -eq 1 ]; then
    ok
else
    fail "selection: expected exactly 1 'if [ -e \"\$service_file\" ]; then' present test (dangling falls through to manager queries), got $svc_present_e_count"
fi
quiesce_absent_e_count="$(grep -cF 'if [ ! -e "$service_file" ] && [ "$quiesce_en_state" = "absent" ]' "$GRAPHICS_SCRIPT" || true)"
if [ "$quiesce_absent_e_count" -eq 1 ]; then
    ok
else
    fail "quiesce: expected exactly 1 absent-file and manager-state proof (dangling allowed), got $quiesce_absent_e_count"
fi
service_file_l_count="$(grep -F '[ -L "$service_file" ]' "$GRAPHICS_SCRIPT" | grep -cvE '^[[:space:]]*#' || true)"
if [ "$service_file_l_count" -eq 1 ]; then
    ok
else
    fail "expected exactly 1 code-line '[ -L \"\$service_file\" ]' (install existed_service only; selection/quiesce must not route on -L), got $service_file_l_count"
fi

# ---------------------------------------------------------------------------
# 13. Stage A round-4 finding 1: install paths fail closed on a pending
#     uninstall journal (written only by an interrupted uninstall). A valid
#     or malformed journal refuses before any mutation; --dry-run only
#     previews; and CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 is the sole
#     explicit, logged mutation (rm). The restored true/true baseline must
#     survive so uninstall still converges to the ORIGINAL enabled/active.
# ---------------------------------------------------------------------------

assert_journal_byte_identical() {
    # $1=saved copy $2=label
    if cmp -s "$1" "$JOURNAL_FILE"; then
        ok
    else
        fail "$2: journal changed (expected byte-identical)"
    fi
}

# 13a Valid journal + --install-service: refuse, no mutation, journal intact.
reset_install_state
seed_journal 0 0 manifest-service-record 0
cp "$JOURNAL_FILE" "$SANDBOX/journal-13a.saved"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "13a install refuses a pending valid journal"
assert_run_contains "pending uninstall journal exists" "13a refusal wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "13a no success claim"
assert_stub_absent "13a no sudo/mutation"
assert_journal_byte_identical "$SANDBOX/journal-13a.saved" "13a journal byte-identical"

# 13b Same journal + default path (no subcommand): refuse before the
#     diagnosis section / GRUB sed, no mutation, journal intact.
reset_install_state
seed_journal 0 0 manifest-service-record 0
cp "$JOURNAL_FILE" "$SANDBOX/journal-13b.saved"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" 2>&1)"
RUN_RC=$?
assert_run_rc 1 "13b default install refuses a pending valid journal"
assert_run_contains "pending uninstall journal exists" "13b refusal wording"
assert_run_not_contains "Graphics & Display Pipeline Diagnosis" "13b gate before diagnosis/GRUB"
assert_stub_absent "13b no sudo/mutation (GRUB/backup untouched)"
assert_journal_byte_identical "$SANDBOX/journal-13b.saved" "13b journal byte-identical"

# 13c Malformed journal (garbage, then wrong JSON types): rc1,
#     "unreadable/malformed", no mutation, journal left untouched.
reset_install_state
printf 'not json at all\n' > "$JOURNAL_FILE"
cp "$JOURNAL_FILE" "$SANDBOX/journal-13c1.saved"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "13c garbage journal refuses"
assert_run_contains "unreadable/malformed" "13c garbage refusal wording"
assert_stub_absent "13c garbage no sudo/mutation"
assert_journal_byte_identical "$SANDBOX/journal-13c1.saved" "13c garbage journal intact"

reset_install_state
cat > "$JOURNAL_FILE" << 'EOF'
{"version":1,"unit":"chell-cdclk-fix.service","desired_enabled":"false","desired_active":false,"source":"manifest-service-record","sanitize_delete":false}
EOF
cp "$JOURNAL_FILE" "$SANDBOX/journal-13c2.saved"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "13c type-wrong journal refuses"
assert_run_contains "unreadable/malformed" "13c type-wrong refusal wording"
assert_run_contains "read rc=2" "13c type-wrong read rc reported"
assert_stub_absent "13c type-wrong no sudo/mutation"
assert_journal_byte_identical "$SANDBOX/journal-13c2.saved" "13c type-wrong journal intact"

# 13d Dry-run preview: rc0, "Would refuse install", journal intact, no sudo.
reset_install_state
seed_journal 0 0 manifest-service-record 0
cp "$JOURNAL_FILE" "$SANDBOX/journal-13d.saved"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13d dry-run preview rc0"
assert_run_contains "Would refuse install" "13d preview wording"
assert_journal_byte_identical "$SANDBOX/journal-13d.saved" "13d journal byte-identical"
assert_stub_absent "13d dry-run no sudo"
# Discard env is ignored by the preview: journal must still exist.
RUN_OUT="$(CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13d dry-run with discard env rc0"
assert_journal_exists "13d discard ignored in dry-run"
assert_journal_byte_identical "$SANDBOX/journal-13d.saved" "13d discard-env journal byte-identical"
assert_stub_absent "13d discard-env dry-run no sudo"

# 13e Explicit discard with a legit true/true baseline: install proceeds,
#     journal removed, the single true/true service record is kept (the
#     baseline short-circuits), and uninstall restores enabled+active.
reset_install_state
seed_systemctl_state enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": true, "was_active": true}
  ],
  "groups": []
}
JSON
seed_journal 0 0 fresh-install-default 1
RUN_OUT="$(CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13e discard install proceeds"
assert_run_contains "Explicitly discarding" "13e explicit discard warning"
assert_journal_absent "13e journal discarded"
assert_manifest_svc_record true true "13e one true/true svc record kept"
assert_stub_contains "install -Dm755" "13e install lines in stub log"
assert_stub_contains "systemctl enable chell-cdclk-fix.service" "13e enable in stub log"
reset_stub_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13e uninstall rc0"
assert_stub_contains "systemctl enable chell-cdclk-fix.service" "13e uninstall restores enabled"
assert_stub_contains "systemctl start chell-cdclk-fix.service" "13e uninstall restores active"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "13e uninstall must end enabled+active"
fi
assert_manifest_svc_absent "13e svc record consumed by uninstall"
assert_journal_absent "13e journal absent after uninstall"

# 13f Full replay: a real after-consume kill writes a journal; stale it to
#     false/false, install a fresh true/true baseline, and prove refuse ->
#     discard -> uninstall keeps the new baseline and stays idle.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
RUN_OUT="$(STUB_ROLLBACK_KILL=after-consume MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 137 "13f interrupted uninstall killed after consume"
assert_journal_values true true manifest-service-record false "13f journal from real kill"
reset_stub_log
reset_rollback_log
# Stale journal vs a newly installed true/true baseline.
seed_journal 0 0 fresh-install-default 1
seed_systemctl_state enabled active
seed_manifest_graphics_active
cp "$JOURNAL_FILE" "$SANDBOX/journal-13f.saved"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "13f stale journal blocks reinstall"
assert_run_contains "pending uninstall journal exists" "13f refusal wording"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "13f no install success"
assert_stub_absent "13f no mutation while refusing"
assert_journal_byte_identical "$SANDBOX/journal-13f.saved" "13f stale journal intact"
assert_manifest_svc_record true true "13f baseline untouched while refusing"
reset_stub_log
RUN_OUT="$(CROS_GRAPHICS_DISCARD_UNINSTALL_JOURNAL=1 CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13f discard re-run install proceeds"
assert_journal_absent "13f journal discarded on re-run"
assert_manifest_svc_record true true "13f true/true baseline preserved after discard"
assert_stub_contains "install -Dm755" "13f install lines on re-run"
reset_stub_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13f uninstall rc0"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "13f uninstall must end enabled+active from the true/true baseline"
fi
assert_manifest_svc_absent "13f svc consumed"
assert_journal_absent "13f journal absent after uninstall"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "13f second uninstall idle rc0"
assert_no_service_mutations "13f second uninstall idle: no service mutations"
assert_stub_not_contains "rm -f" "13f second uninstall idle: no rm"
assert_stub_not_contains "update-grub" "13f second uninstall idle: no regen"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "13f second uninstall idle must leave enabled+active intact"
fi
assert_manifest_svc_absent "13f second uninstall idle: svc still absent"
assert_journal_absent "13f second uninstall idle: no journal"

# ---------------------------------------------------------------------------
# 14. Strict baseline capture (round 5 finding 1): the install-time
#     baseline comes from manifest_add_service's rc+token contract
#     (stub lib, section 6), never from rc-only probes. Unknown
#     query state aborts BEFORE any worker/unit write with no
#     new baseline written by this call, and a recovered retry
#     records the true state; rc0 static/indirect and rc1 masked/linked
#     tokens classify as disabled, a confirmed absent pair as
#     false/false. Every case is flag-seeded (reset helpers), so
#     PASS counts are identical on a polluted dev host (real /etc
#     unit present) and a clean host: manager visibility is only
#     ever the stub flags. Hermetic note: the log-only sudo stub
#     never materialises worker/unit files, so "not installed /
#     unchanged" is proven by the absence of install/mv stub-log
#     lines, the section 8 pattern.
# ---------------------------------------------------------------------------

# 14a Query bus error aborts, then recovers: seeded enabled+active
#     with both queries failing (rc1, empty stdout) must abort
#     with no service record and no worker/unit writes; clearing
#     the errors lets the retry record true/true, and uninstall
#     then restores enabled+active. The seeded was_existing=true
#     unit/worker records model the pre-existing unit backup
#     (preserved first-wins through the install backups) so the
#     uninstall derivation is svc-record precedence on any host.
reset_install_state
seed_systemctl_state enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
seed_systemctl_state query-error-is-enabled query-error-is-active
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_nonzero "14a query-error install aborts"
assert_run_contains "aborting before writing worker/unit; no new baseline written by this call (any pre-existing or legacy-proven record is untouched)" "14a abort wording (no new baseline by this call)"
assert_manifest_svc_absent "14a no service record persisted on query error"
assert_stub_contains "manifest_add_service chell-cdclk-fix.service" "14a strict capture attempted"
assert_stub_not_contains "install -Dm755" "14a worker NOT installed on query error"
assert_stub_not_contains_re "$WORKER_MV_RE" "14a no worker mv on query error"
assert_stub_not_contains_re "$UNIT_MV_RE" "14a no unit mv on query error"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "14a no enable on query error"
rm -f "$STUB_SYSTEMCTL_STATE/query-error-is-enabled" "$STUB_SYSTEMCTL_STATE/query-error-is-active"
reset_stub_log
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14a recovered retry install"
assert_manifest_svc_record true true "14a recovered retry records true/true"
assert_stub_contains "systemctl enable chell-cdclk-fix.service" "14a recovered retry enables"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14a uninstall restores original state"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14a uninstall must end enabled+active"
fi
assert_journal_absent "14a journal absent after uninstall"
assert_manifest_svc_absent "14a svc record consumed by uninstall"

# 14b One query failing is enough: query-error-is-enabled alone
#     (is-active still answers active) aborts with no record.
reset_install_state
seed_systemctl_state enabled active query-error-is-enabled
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_nonzero "14b one-query-error install aborts"
assert_manifest_svc_absent "14b no service record persisted on single query error"
assert_stub_not_contains "install -Dm755" "14b worker NOT installed on single query error"

# 14c Token classification: rc0 static/indirect and rc1
#     masked/masked-runtime/linked/linked-runtime are DISABLED
#     (never enabled), with was_active from the seeded active
#     flag; rc0 enabled-runtime/alias/generated/transient are
#     enabled. A reinstall seeded enabled must not overwrite
#     the first record in either loop (first-wins).
for svc_token_14c in static indirect masked masked-runtime linked linked-runtime; do
    reset_install_state
    rm -f "$STUB_SYSTEMCTL_STATE/enabled"
    seed_systemctl_state active "$svc_token_14c"
    RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "14c token=$svc_token_14c install"
    assert_manifest_svc_record false true "14c token=$svc_token_14c records was_enabled=false was_active=true"
    rm -f "$STUB_SYSTEMCTL_STATE/$svc_token_14c"
    seed_systemctl_state enabled active
    reset_stub_log
    RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "14c token=$svc_token_14c reinstall with enabled seed"
    assert_manifest_svc_record false true "14c token=$svc_token_14c record unchanged on reinstall (first-wins)"
done
for svc_token_14c in enabled-runtime alias generated transient; do
    reset_install_state
    rm -f "$STUB_SYSTEMCTL_STATE/enabled"
    seed_systemctl_state active "$svc_token_14c"
    RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "14c token=$svc_token_14c install"
    assert_manifest_svc_record true true "14c token=$svc_token_14c records was_enabled=true was_active=true"
    rm -f "$STUB_SYSTEMCTL_STATE/$svc_token_14c"
    seed_systemctl_state enabled active
    reset_stub_log
    RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "14c token=$svc_token_14c reinstall with enabled seed"
    assert_manifest_svc_record true true "14c token=$svc_token_14c record unchanged on reinstall (first-wins)"
done

# 14d Strict absent pair proceeds: no unit-exists and no
#     enabled/active flags give the canonical absent tokens
#     (is-enabled not-found rc4, is-active inactive rc4), which
#     lock false/false -- absent is known, not unknown.
reset_install_state
rm -f "$STUB_SYSTEMCTL_STATE/unit-exists" "$STUB_SYSTEMCTL_STATE/enabled" "$STUB_SYSTEMCTL_STATE/active"
seed_systemctl_state unit-exists-on-enable
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14d strict-absent install proceeds"
assert_manifest_svc_record false false "14d absent-pair records false/false (not unknown)"

# 14e Wrong rc+token pairing is unknown: the generic token
#     override answers "enabled" with rc1, which the strict
#     contract does not accept as enabled, so the install aborts
#     with no new baseline written by this call.
reset_install_state
seed_systemctl_state enabled active
printf 'enabled\n1\n' > "$STUB_SYSTEMCTL_STATE/token-is-enabled"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_nonzero "14e wrong rc+token pair aborts"
assert_manifest_svc_absent "14e no service record persisted on wrong-token pair"
assert_stub_not_contains "install -Dm755" "14e worker NOT installed on wrong-token pair"

# ---------------------------------------------------------------------------
# 14f-i. Strict post-apply verification (round 5 finding 2): after
#     the mutation calls succeed, verification re-queries via the
#     bounded rc+token classification (systemctl_query_state in
#     the stub lib). An unknown/wrong-token/timed-out classification
#     must fail the uninstall, retain the pending journal with the
#     desired values, and never claim success; clearing the
#     injection lets the retry converge and clear the journal.
#     Every case is flag-seeded like sections 9/14a-e
#     (seed_manifest_graphics_active / was_existing=true records,
#     so derivation is svc-record precedence on any host). The
#     script's present/absent selection probes the real /etc unit
#     path first, so on a host with that file present the
#     injected errors surface at post-apply verification, while on
#     a clean host they surface at the selection pre-query (the
#     quiesce stop already touched action-seen): both paths fail
#     closed with journal retained, and the assertions below only
#     pin that common contract.
# ---------------------------------------------------------------------------

# 14f Post-apply query error, desired true/true: enable/start
#     succeed, then both verification queries error (rc1, empty).
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
seed_systemctl_state query-error-after-action-is-enabled query-error-after-action-is-active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14f postapply-query-error-present uninstall fails"
assert_run_contains "state='unknown'" "14f unknown classification logged"
assert_run_not_contains "Graphics fix uninstalled" "14f no success claim on unknown verification"
assert_journal_exists "14f journal retained on unknown post-apply verification"
assert_journal_values true true manifest-service-record false "14f journal retained with true/true"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then
    ok
else
    fail "14f enabled flag must still be present (enable succeeded / never disabled)"
fi
rm -f "$STUB_SYSTEMCTL_STATE/query-error-after-action-is-enabled" "$STUB_SYSTEMCTL_STATE/query-error-after-action-is-active"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14f recovered retry uninstall"
assert_journal_absent "14f journal cleared after recovered retry"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14f retry must end enabled+active"
fi
assert_manifest_svc_absent "14f svc record consumed and not reinserted after retry"

# 14g Post-apply query error, desired false/false: disable/stop
#     succeed, then both verification queries error. The old
#     rc-only predicates accepted any nonzero result as the
#     desired disabled/inactive state; the strict classification
#     must instead retain the journal.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
seed_systemctl_state query-error-after-action-is-enabled query-error-after-action-is-active
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14g postapply-query-error-desired00 uninstall fails"
assert_run_contains "state='unknown'" "14g unknown classification logged"
assert_run_not_contains "Graphics fix uninstalled" "14g no success claim on unknown verification"
assert_journal_exists "14g journal retained on unknown post-apply verification"
assert_journal_values false false manifest-service-record false "14g journal retained with false/false"
if [ ! -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14g enabled/active flags must stay absent (desired disabled/inactive)"
fi
rm -f "$STUB_SYSTEMCTL_STATE/query-error-after-action-is-enabled" "$STUB_SYSTEMCTL_STATE/query-error-after-action-is-active"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14g recovered retry uninstall"
assert_journal_absent "14g journal cleared after recovered retry"
if [ ! -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ ! -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14g retry must end disabled+inactive (flags absent)"
fi
assert_manifest_svc_absent "14g svc record consumed and not reinserted after retry"

# 14h Wrong-token rc0: is-enabled answers "disabled" with rc0.
#     Pre-quiesce verification classifies that pair as unknown and
#     refuses mutation while retaining the service journal.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
printf 'disabled\n0\n' > "$STUB_SYSTEMCTL_STATE/token-is-enabled"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14h postapply-wrong-token-rc0 uninstall fails"
assert_run_contains "is-enabled=unknown" "14h unknown classification logged for wrong rc+token pair"
assert_rollback_absent "14h unknown pre-quiesce state prevents rollback"
assert_run_not_contains "Graphics fix uninstalled" "14h no success claim on wrong-token verification"
assert_journal_exists "14h journal retained on wrong-token verification"
assert_journal_values true true manifest-service-record false "14h journal retained with true/true"
rm -f "$STUB_SYSTEMCTL_STATE/token-is-enabled"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14h recovered retry uninstall"
assert_journal_absent "14h journal cleared after recovered retry"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14h retry must end enabled+active"
fi

# 14i Post-apply query timeout is bounded: is-enabled sleeps 5s
#     after the actions; with CROS_SYSTEMCTL_QUERY_TIMEOUT=1 the
#     bounded query classification is unknown, the uninstall
#     fails with the journal retained, and a retry without the
#     env var (sleep flag cleared) converges. Boundedness is
#     pinned by timing a direct bounded query below, NOT by
#     timing the whole uninstall run: whole-run wall-clock
#     includes unrelated harness overhead (seconds on some
#     hosts) and flakes at any tight integer-second bound.
#     Discrimination: the old rc-only script fails this case
#     via the rc/journal/no-success-claim asserts anyway
#     (sleep-then-exit0-empty passes its rc0 check, claims
#     success and clears the journal); the direct-query timing
#     pins boundedness itself.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
seed_systemctl_state query-sleep-after-action-is-enabled
RUN_OUT="$(CROS_SYSTEMCTL_QUERY_TIMEOUT=1 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14i postapply-query-timeout uninstall fails"
assert_run_contains "state='unknown'" "14i unknown classification logged for timed-out query"
assert_run_not_contains "Graphics fix uninstalled" "14i no success claim on timed-out verification"
assert_journal_exists "14i journal retained on timed-out verification"
assert_journal_values true true manifest-service-record false "14i journal retained with true/true"
# Direct bounded-query timing, isolated from whole-run overhead:
# run the stub lib's systemctl_query_state copy -- the same code
# RC2_BIN uses -- against the sleep-after-action stub state.
# action-seen already exists from run1's stub actions; seed it
# explicitly so the timed query does not depend on which
# post-action path run1 took. The stubbin systemctl stub must
# resolve first in PATH.
seed_systemctl_state action-seen
svc_query_start_ns="$(date +%s%N)"
svc_query_state="$(CROS_SYSTEMCTL_QUERY_TIMEOUT=1 PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash -c 'source "$1"; systemctl_query_state is-enabled chell-cdclk-fix.service' _ "$RC2_ROOT/lib/backup.sh")"
svc_query_end_ns="$(date +%s%N)"
svc_query_elapsed_s="$(python3 -c 'import sys; print((int(sys.argv[2]) - int(sys.argv[1])) / 1000000000)' "$svc_query_start_ns" "$svc_query_end_ns")"
if [ "$svc_query_state" = "unknown" ] && python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 3 else 1)' "$svc_query_elapsed_s"; then
    ok
else
    fail "14i bounded direct query (timeout=1) must classify unknown in <3s, got state='$svc_query_state' elapsed=${svc_query_elapsed_s}s"
fi
rm -f "$STUB_SYSTEMCTL_STATE/query-sleep-after-action-is-enabled"
reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14i recovered retry uninstall"
assert_journal_absent "14i journal cleared after recovered retry"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14i retry must end enabled+active"
fi

# ---------------------------------------------------------------------------
# 14j-m. Stage 3 (round 6): vendor-unit exclusion from derivation
#     branch (b), journal/marker destination hardening, and bounded
#     non-regular reads. Flag-seeded like sections 9/10/14a-i, so
#     every case is host-independent. Note on reachability: the
#     uninstall journal READ runs before any write, so a directory
#     or directory-symlink at the journal path aborts at the F3a
#     read guard (malformed, rc 2) and a symlink to a regular file
#     holding valid journal JSON loads authoritatively (the writer
#     is skipped on journal-loaded runs). The writer-side refuse /
#     rename-replacement is therefore pinned hermetically through
#     the marker writer (which has no read intercept) in 14l(iii-iv)
#     and statically in section 12f; the journal writer refuse is
#     defence in depth for a path swapped between read and write.
# ---------------------------------------------------------------------------

# 14j Vendor derivation (b) unowned: a vendor unit present plus a
#     was_existing=0 unit record and NO service record must NOT be
#     derived installer-created (section 10d pins the vendor+svc
#     record precedence path, unchanged). The service is left
#     completely untouched (no stop/disable, no journal), while
#     rollback and regeneration still run and consume the records.
reset_rc2_state
mkdir -p "$SANDBOX/vendor-systemd"
printf '[Unit]\nDescription=vendor fixture\n' > "$SANDBOX/vendor-systemd/chell-cdclk-fix.service"
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": false, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
RUN_OUT="$(CROS_GRAPHICS_VENDOR_UNIT_DIRS="$SANDBOX/vendor-systemd" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14j vendor-unit was_existing=0 no-svc-record uninstall"
assert_run_contains "no captured original service state" "14j unowned warning present"
assert_run_contains "verify manually with 'systemctl is-enabled/is-active chell-cdclk-fix.service'" "14j manual-verify wording"
assert_no_service_mutations "14j vendor unit falls through branch (b) unowned: no stop/disable"
assert_journal_absent "14j unowned service never gets a journal"
assert_rollback_called "14j rollback still performed"
assert_manifest_graphics_clean "14j records consumed by rollback"
assert_pending_marker_absent "14j marker cleared after regen success"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14j enabled+active flags must survive untouched (unowned vendor unit)"
fi

# 14k Journal destination is a directory: the uninstall aborts rc 1
#     before marker/quiesce/rollback, writes nothing into the
#     directory, and leaves the svc record intact. (The F3a read
#     guard classifies a directory journal as malformed before the
#     writer is reached; see the block note above.)
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
mkdir "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14k journal-path-directory uninstall aborts"
assert_run_contains "pending service-state journal" "14k journal problem wording"
assert_run_contains "is malformed" "14k journal directory read-malformed wording"
assert_run_contains "Aborting before any rollback/removal/regeneration" "14k abort-before-mutation wording"
if [ -d "$JOURNAL_FILE" ] && [ -z "$(find "$JOURNAL_FILE" -mindepth 1 -print -quit)" ]; then
    ok
else
    fail "14k journal directory destination must stay empty"
fi
assert_no_service_mutations "14k no stop/disable on journal directory"
assert_rollback_absent "14k no rollback on journal directory"
assert_manifest_svc_record true true "14k svc record intact on journal directory abort"
assert_pending_marker_absent "14k read abort precedes the marker write"
rmdir "$JOURNAL_FILE"

# 14k (marker) Marker destination is a directory: the marker writer
#     refuses upfront, records nothing inside the directory, and
#     aborts rc 1 before capture/rollback with records intact. The
#     old plain rename moved the stage INTO the directory and then
#     reported success on its existence.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
mkdir "$PENDING_REGEN_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14k marker-path-directory uninstall aborts"
assert_run_contains "Refusing to replace" "14k marker directory refusal wording"
assert_run_contains "Failed to record pending GRUB/boot regeneration in $PENDING_REGEN_FILE; aborting before editing the boot configuration." "14k marker not-recorded wording"
if [ -d "$PENDING_REGEN_FILE" ] && [ -z "$(find "$PENDING_REGEN_FILE" -mindepth 1 -print -quit)" ]; then
    ok
else
    fail "14k marker directory destination must stay empty"
fi
assert_no_service_mutations "14k marker directory: no stop/disable"
assert_rollback_absent "14k marker directory: no rollback"
assert_manifest_svc_record true true "14k marker directory: svc record intact"
assert_journal_absent "14k marker directory abort precedes derivation/journal write"
rmdir "$PENDING_REGEN_FILE"

# 14l(i) Journal symlink to a directory: read-malformed rc 1 abort,
#     referent directory untouched and empty, no mutation.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
mkdir -p "$SANDBOX/journal-referent-dir"
ln -s "$SANDBOX/journal-referent-dir" "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14l(i) journal symlink-to-directory uninstall aborts"
assert_run_contains "is malformed" "14l(i) journal symlink-to-directory read-malformed wording"
if [ -d "$SANDBOX/journal-referent-dir" ] && [ -z "$(find "$SANDBOX/journal-referent-dir" -mindepth 1 -print -quit)" ]; then
    ok
else
    fail "14l(i) referent directory must stay empty"
fi
assert_no_service_mutations "14l(i) no stop/disable on journal symlink-to-directory"
assert_rollback_absent "14l(i) no rollback on journal symlink-to-directory"
assert_manifest_svc_record true true "14l(i) svc record intact"
assert_pending_marker_absent "14l(i) read abort precedes the marker write"
rm -f "$JOURNAL_FILE"

# 14l(ii) Journal symlink to a victim regular file holding valid
#     journal JSON: the read loads it authoritatively through the
#     link (writer skipped on a journal-loaded run), the §9k-shaped
#     flow proceeds rc0, the clear at the end removes the LINK (not
#     the referent), and the victim bytes are unchanged.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
printf '%s\n' '{"version":1,"unit":"chell-cdclk-fix.service","desired_enabled":true,"desired_active":true,"source":"manifest-service-record","sanitize_delete":false}' > "$SANDBOX/journal-victim"
cp "$SANDBOX/journal-victim" "$SANDBOX/journal-victim.saved"
ln -s "$SANDBOX/journal-victim" "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14l(ii) journal symlink-to-victim-valid uninstall proceeds"
assert_run_contains "Resuming interrupted uninstall from pending service-state journal" "14l(ii) valid journal loaded through the symlink"
if cmp -s "$SANDBOX/journal-victim" "$SANDBOX/journal-victim.saved"; then
    ok
else
    fail "14l(ii) victim content must be byte-unchanged"
fi
if [ ! -e "$JOURNAL_FILE" ] && [ ! -L "$JOURNAL_FILE" ]; then
    ok
else
    fail "14l(ii) journal link must be cleared at end (link removed, not left as a symlink)"
fi
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ] && [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then
    ok
else
    fail "14l(ii) must end enabled+active"
fi
assert_manifest_svc_absent "14l(ii) svc record consumed"

# 14l(iii) Marker symlink to a victim regular file: the marker
#     writer replaces the LINK itself (regular file, content
#     "pending") and never writes through to the victim. Run 1
#     injects a regen failure so the marker is retained for
#     inspection; the retry regenerates and clears it.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
printf 'victim-sentinel\n' > "$SANDBOX/marker-victim"
cp "$SANDBOX/marker-victim" "$SANDBOX/marker-victim.saved"
ln -s "$SANDBOX/marker-victim" "$PENDING_REGEN_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_SUDO_FAIL_PATTERN='*grub*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14l(iii) marker symlink-to-victim regen-fail uninstall"
if [ -f "$PENDING_REGEN_FILE" ] && [ ! -L "$PENDING_REGEN_FILE" ]; then
    ok
else
    fail "14l(iii) marker must be a regular file (link replaced), not the planted symlink"
fi
assert_pending_marker_content "pending" "14l(iii) marker content after symlink replacement"
if cmp -s "$SANDBOX/marker-victim" "$SANDBOX/marker-victim.saved"; then
    ok
else
    fail "14l(iii) victim content must be byte-unchanged (no write-through)"
fi
assert_rollback_called "14l(iii) rollback performed after marker symlink replacement"
reset_stub_log
reset_rollback_log
RUN_OUT="$(STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "14l(iii) retry uninstall regenerates and clears"
assert_pending_marker_absent "14l(iii) retry clears marker"
if cmp -s "$SANDBOX/marker-victim" "$SANDBOX/marker-victim.saved"; then
    ok
else
    fail "14l(iii) victim content must stay byte-unchanged after retry"
fi

# 14l(iv) Marker symlink to a directory: the writer refuses upfront
#     rc 1 before rollback, the referent stays empty, and records
#     are intact. (Old plain rename moved the stage into the
#     referent and reported success.)
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
mkdir -p "$SANDBOX/marker-referent-dir"
ln -s "$SANDBOX/marker-referent-dir" "$PENDING_REGEN_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14l(iv) marker symlink-to-directory uninstall aborts"
assert_run_contains "Refusing to replace" "14l(iv) marker symlink-to-directory refusal wording"
assert_run_contains "Failed to record pending GRUB/boot regeneration" "14l(iv) marker not-recorded wording"
if [ -d "$SANDBOX/marker-referent-dir" ] && [ -z "$(find "$SANDBOX/marker-referent-dir" -mindepth 1 -print -quit)" ]; then
    ok
else
    fail "14l(iv) referent directory must stay empty"
fi
assert_no_service_mutations "14l(iv) no stop/disable"
assert_rollback_absent "14l(iv) no rollback"
assert_manifest_svc_record true true "14l(iv) svc record intact"
assert_journal_absent "14l(iv) abort precedes derivation/journal write"
rm -f "$PENDING_REGEN_FILE"

# 14m Journal FIFO: the read must refuse before open() (bounded
#     rc 1 abort, never a hang -- timeout 124 would fail rc pin).
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
mkfifo "$JOURNAL_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14m journal FIFO uninstall aborts bounded rc1 (not timeout)"
assert_run_contains "is malformed" "14m journal FIFO read-malformed wording"
assert_stub_not_contains "systemctl stop chell-cdclk-fix.service" "14m no stop on journal FIFO"
assert_rollback_absent "14m no rollback on journal FIFO"
assert_manifest_svc_record true true "14m svc record intact on journal FIFO abort"
assert_pending_marker_absent "14m read abort precedes the marker write"
rm -f "$JOURNAL_FILE"

# 14m2 Manifest FIFO on install: the stub probe short-circuits on
#     MANIFEST_HAS_TARGET_RC=1 without opening the manifest, so the
#     script preflight capture guard (lstat/isfile, exit 3) is
#     what must abort rc 1 bounded before any worker/unit write
#     instead of opening the FIFO and hanging. MANIFEST_HAS_TARGET_RC=1
#     passes the probe gate (only rc > 1 aborts there); the abort here
#     is the capture-rc3 preflight. The non-regular guard for the
#     manifest writers lives in the stub manifest_add_service's first
#     python (exit 2 on lexists-but-not-isfile), mirroring the real
#     lib manifest_service_record_state -> manifest_state
#     classification; the stub manifest_has_target itself has no
#     python (env RCs by design). That writer guard is
#     defence-in-depth unreachable in hermetic runs because the
#     script capture preflight (exit 3) intercepts non-regular
#     manifests before manifest_add_service; 14m2 does not exercise it.
#     The stub writer's second-python write failure is likewise not
#     propagated (unconditional return 0 vs the real lib's return 1 on
#     write failure): unreachable in the harness because the
#     first-python pre-check validated the same file just before, and
#     ADD_SERVICE_RC is the designed lib-failure injection.
reset_install_state
seed_systemctl_state enabled active
rm -f "$MANIFEST_JSON_FILE"
mkfifo "$MANIFEST_JSON_FILE"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14m2 manifest FIFO install aborts bounded rc1 (not timeout)"
assert_run_contains "manifest corrupt/unreadable" "14m2 manifest FIFO capture-rc3 preflight wording"
assert_stub_not_contains "install -Dm755" "14m2 manifest FIFO worker NOT installed"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "14m2 manifest FIFO no success claim"
rm -f "$MANIFEST_JSON_FILE"

# 14m3 Manifest FIFO at uninstall detector snapshot: the stub tracked
#     gate does not open the manifest, so the script detector
#     snapshot's lstat/isfile guard is what must refuse (rc2)
#     bounded instead of opening the FIFO and hanging.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
rm -f "$MANIFEST_JSON_FILE"
mkfifo "$MANIFEST_JSON_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14m3 manifest FIFO uninstall detector snapshot aborts bounded rc1 (not timeout)"
assert_run_contains "cannot verify whether graphics records are present at uninstall start" "14m3 manifest FIFO detector rc2 wording (snapshot precedes marker/capture)"
assert_run_contains "detector rc=2" "14m3 manifest FIFO detector rc reported"
assert_rollback_absent "14m3 manifest FIFO: no rollback"
assert_pending_marker_absent "14m3 detector abort precedes the marker write"
assert_journal_absent "14m3 detector abort precedes journal write"
rm -f "$MANIFEST_JSON_FILE"

# 14m4 Journal dangling symlink on owned uninstall: the read must
#     classify a lexisting non-regular journal (symlink to a
#     nonexistent target) as malformed (exit 2) bounded, never as
#     absent (exit 1) and never clear it on the failed read. The
#     readable sandbox dir makes the direct-python fallback reach
#     lstat/isfile; STUB_SUDO_FAIL_PATTERN='-n true*' forces that
#     fallback hermetically because the stub sudo is log-only/no-exec
#     (a successful -n probe would select a no-op sudo python3). On a
#     real system working sudo python3 classifies it identically;
#     the runner test -L arm itself is pinned statically in 12f
#     because a readable-dir hermetic run cannot distinguish it.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_graphics_active
rm -f "$SANDBOX/no-such-journal-target"
ln -s "$SANDBOX/no-such-journal-target" "$JOURNAL_FILE"
RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14m4 journal dangling-symlink uninstall aborts bounded rc1 (not timeout)"
assert_run_contains "is malformed" "14m4 journal dangling-symlink read-malformed (rc2) wording"
assert_stub_not_contains "systemctl stop chell-cdclk-fix.service" "14m4 no stop on journal dangling symlink"
assert_rollback_absent "14m4 no rollback on journal dangling symlink"
assert_manifest_svc_record true true "14m4 svc record intact on journal dangling-symlink abort"
assert_pending_marker_absent "14m4 read abort precedes the marker write"
if [ -L "$JOURNAL_FILE" ]; then
    ok
else
    fail "14m4 journal dangling link must still be present (not cleared by the failed read)"
fi
rm -f "$JOURNAL_FILE"

# 14m5 Manifest dangling symlink on install: as in 14m2 the stub
#     probe short-circuits on MANIFEST_HAS_TARGET_RC=1 (passes the
#     probe gate; abort layer is the capture preflight, not the
#     probe and not the stub manifest_add_service writer guard), so
#     the script capture guard (lstat/isfile, exit 3) must abort
#     rc 1 bounded before any worker write. Discriminant vs an old
#     exists-based capture: os.path.exists(dangling)=False would
#     print absent rc0 and proceed. STUB_SUDO_FAIL_PATTERN='-n true*'
#     forces the direct-python fallback hermetically for the same
#     log-only stub sudo reason as 14m4; the runner test -L arm is
#     pinned statically in 12f.
reset_install_state
seed_systemctl_state enabled active
rm -f "$MANIFEST_JSON_FILE" "$SANDBOX/no-such-manifest-target"
ln -s "$SANDBOX/no-such-manifest-target" "$MANIFEST_JSON_FILE"
RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "14m5 manifest dangling-symlink install aborts bounded rc1 (not timeout)"
assert_run_contains "manifest corrupt/unreadable" "14m5 manifest dangling-symlink capture-rc3 preflight wording"
assert_run_contains "capture rc=3" "14m5 manifest dangling-symlink abort is the capture layer"
assert_stub_not_contains "install -Dm755" "14m5 manifest dangling-symlink worker NOT installed"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "14m5 manifest dangling-symlink no success claim"
if [ -L "$MANIFEST_JSON_FILE" ]; then
    ok
else
    fail "14m5 manifest dangling link must still be present (not cleared by the failed capture)"
fi
rm -f "$MANIFEST_JSON_FILE"

# ---------------------------------------------------------------------------
# 15. Scope-skipped retained records after rollback rc0 (Stage R6-2,
#     round-6 P2): the real lib keeps out-of-scope graphics file
#     records verbatim and can still return 0 when no deferred
#     positive service actions remain, so graphics must distinguish a
#     retained graphics record (and a fail-closed unverifiable
#     manifest) from complete rollback. The stub models the lib
#     retention via STUB_ROLLBACK_RETAIN_TARGETS (see the stub
#     rollback_component fidelity comment): retained seeds here are
#     sanitized false/false with ROLLBACK_RC=0, the exact shape in
#     which the real lib returns 0 despite the skip (exceptions:
#     15f precedence with ROLLBACK_RC=1, 15g dry-run, and 15h
#     corrupt-after-rollback, each explained in its own label
#     below). Probes are rc0
#     (all three targets tracked) and the manager knows the unit
#     (unit-exists seeded, no enabled/active flags), so quiesce
#     stop/disable may run pre-rollback while every post-apply/regen
#     action must stay absent on every retained abort below.
# ---------------------------------------------------------------------------

seed_manifest_section15() {
    seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
}

# 15a Skipped worker: the retained worker record alone must abort
#     the uninstall rc1 with precise guidance, retaining the journal
#     and marker and every recovery record, with no post-apply,
#     daemon-reload or regeneration.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/usr/local/bin/chell-cdclk-fix.sh" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "15a skipped-worker uninstall fails"
assert_run_contains "graphics file record(s) outside the rollback scope" "15a retained wording"
assert_run_contains "/usr/local/bin/chell-cdclk-fix.sh" "15a retained wording lists the worker target"
assert_run_contains "CROS_ENABLEMENT_ALLOWED_PREFIXES" "15a retained wording names the scope env var"
assert_run_not_contains "Graphics fix uninstalled" "15a retained abort must not claim success"
assert_rollback_called "15a rollback ran before the retained abort"
assert_stub_not_contains "daemon-reload" "15a retained abort precedes daemon-reload"
assert_stub_not_contains "update-grub" "15a retained abort precedes GRUB regeneration"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "15a retained abort precedes post-apply enable"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "15a retained abort precedes post-apply start"
assert_journal_exists "15a journal retained for retry"
assert_journal_values false false manifest-service-record false "15a journal values false/false"
assert_pending_marker_exists "15a pending-regeneration marker retained"
assert_manifest_record_present "/usr/local/bin/chell-cdclk-fix.sh" graphics "15a worker record kept verbatim"
assert_manifest_record_absent "/etc/systemd/system/chell-cdclk-fix.service" graphics "15a unit record consumed by rollback"
assert_manifest_record_absent "/etc/default/grub" graphics "15a grub record consumed by rollback"
assert_manifest_svc_record false false "15a svc exactly one false/false (failure-block upsert append after stub consumed it)"

# 15b Skipped GRUB: the retained grub record aborts rc1 listing the
#     grub target; the marker stays pending (never regenerated or
#     cleared) and the journal is retained.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/etc/default/grub" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "15b skipped-grub uninstall fails"
assert_run_contains "graphics file record(s) outside the rollback scope" "15b retained wording"
assert_run_contains "/etc/default/grub" "15b retained wording lists the grub target"
assert_run_not_contains "Graphics fix uninstalled" "15b retained abort must not claim success"
assert_stub_not_contains "update-grub" "15b retained grub must not be regenerated"
assert_stub_not_contains "daemon-reload" "15b retained abort precedes daemon-reload"
assert_pending_marker_exists "15b marker retained"
assert_pending_marker_content "pending" "15b marker content stays pending"
assert_journal_exists "15b journal retained for retry"
assert_journal_values false false manifest-service-record false "15b journal values false/false"
assert_manifest_record_present "/etc/default/grub" graphics "15b grub record kept verbatim"
assert_manifest_record_absent "/usr/local/bin/chell-cdclk-fix.sh" graphics "15b worker record consumed by rollback"
assert_manifest_record_absent "/etc/systemd/system/chell-cdclk-fix.service" graphics "15b unit record consumed by rollback"
assert_manifest_svc_record false false "15b svc exactly one false/false after failure-block upsert"

# 15c Skipped unit: the retained unit record aborts rc1 before any
#     post-apply could act on the (unrestored) installer unit.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/etc/systemd/system/chell-cdclk-fix.service" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "15c skipped-unit uninstall fails"
assert_run_contains "graphics file record(s) outside the rollback scope" "15c retained wording"
assert_run_contains "/etc/systemd/system/chell-cdclk-fix.service" "15c retained wording lists the unit target"
assert_run_not_contains "Graphics fix uninstalled" "15c retained abort must not claim success"
assert_stub_not_contains "daemon-reload" "15c retained abort precedes daemon-reload"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "15c post-apply must not act on the installer unit (no enable)"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "15c post-apply must not act on the installer unit (no start)"
assert_stub_not_contains "update-grub" "15c retained abort precedes GRUB regeneration"
assert_journal_exists "15c journal retained for retry"
assert_journal_values false false manifest-service-record false "15c journal values false/false"
assert_manifest_record_present "/etc/systemd/system/chell-cdclk-fix.service" graphics "15c unit record kept verbatim"
assert_manifest_record_absent "/usr/local/bin/chell-cdclk-fix.sh" graphics "15c worker record consumed by rollback"
assert_manifest_record_absent "/etc/default/grub" graphics "15c grub record consumed by rollback"
assert_manifest_svc_record false false "15c svc exactly one false/false after failure-block upsert"

# 15d Other-component retained record: an audio record kept by the
#     stub (the lib keeps other components' records) must NOT count
#     as a graphics failure -- the uninstall completes normally.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/default/grub", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/usr/share/audio/audio-fixture.conf", "component": "audio", "was_existing": true, "backup_path": ""}
  ],
  "services": [
    {"name": "chell-cdclk-fix.service", "component": "graphics", "was_enabled": false, "was_active": false}
  ],
  "groups": []
}
JSON
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/usr/share/audio/audio-fixture.conf" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "15d other-component retained record does not fail graphics"
assert_run_contains "Graphics fix uninstalled" "15d success despite retained audio record"
assert_run_not_contains "outside the rollback scope" "15d no retained-graphics wording for an audio record"
assert_stub_contains "daemon-reload" "15d daemon-reload runs on complete rollback"
assert_journal_absent "15d journal cleared on success"
assert_pending_marker_absent "15d marker cleared on success"
assert_manifest_record_present "/usr/share/audio/audio-fixture.conf" audio "15d audio record remains untouched"
assert_manifest_record_absent "/usr/local/bin/chell-cdclk-fix.sh" graphics "15d worker record consumed"
assert_manifest_record_absent "/etc/systemd/system/chell-cdclk-fix.service" graphics "15d unit record consumed"
assert_manifest_record_absent "/etc/default/grub" graphics "15d grub record consumed"
assert_manifest_svc_absent "15d graphics svc record consumed on success"

# 15e Retain-nonexistent: a retain target matching no record leaves
#     the rc0 success path completely unchanged.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/nonexistent/target" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "15e retain-nonexistent uninstall succeeds unchanged"
assert_run_contains "Graphics fix uninstalled" "15e success"
assert_run_not_contains "outside the rollback scope" "15e no retained wording when nothing is retained"
assert_stub_contains "daemon-reload" "15e daemon-reload runs"
assert_journal_absent "15e journal cleared on success"
assert_pending_marker_absent "15e marker cleared on success"
assert_manifest_graphics_clean "15e graphics records+services consumed"
assert_manifest_svc_absent "15e svc record consumed on success"

# 15f Rollback-fail precedence: with ROLLBACK_RC=1 the existing
#     rollback-failed wording governs and the retained wording must
#     not appear (the detector only runs on an rc0 rollback).
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/usr/local/bin/chell-cdclk-fix.sh" ROLLBACK_RC=1 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "15f rollback-fail precedence uninstall fails"
assert_run_contains "Rollback of the graphics component failed" "15f existing rollback-failed wording governs"
assert_run_not_contains "outside the rollback scope" "15f retained wording must not appear on rollback failure"
assert_run_not_contains "Graphics fix uninstalled" "15f no success claim on rollback failure"
assert_rollback_called "15f rollback attempted"
assert_stub_not_contains "daemon-reload" "15f rollback failure precedes daemon-reload"
assert_stub_not_contains "update-grub" "15f rollback failure precedes regeneration"
assert_journal_exists "15f journal retained on rollback failure"
assert_journal_values false false manifest-service-record false "15f journal values false/false"

# 15g Dry-run: the detector sits below the dry-run return, so a
#     retained seed previews rc0 with no rollback, no retained error
#     and the pre-seeded marker byte-unchanged.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
printf 'keep-me\n' > "$PENDING_REGEN_FILE"
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/usr/local/bin/chell-cdclk-fix.sh" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "15g dry-run with retained seed previews rc0"
assert_run_not_contains "outside the rollback scope" "15g no retained error in dry-run"
assert_rollback_absent "15g dry-run never invokes rollback"
assert_stub_absent "15g dry-run invoked stubbed sudo"
assert_pending_marker_content "keep-me" "15g marker content unchanged by dry-run"
assert_journal_absent "15g dry-run writes no journal"

# 15h Corrupt-after-rollback: the stub writes garbage instead of the
#     filtered JSON, so the retained check cannot trust the manifest
#     and must fail closed rc1 ("could not be verified") with the
#     journal retained and no completion actions.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_CORRUPT_AFTER=1 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "15h corrupt-after-rollback uninstall fails closed"
assert_run_contains "could not be verified" "15h unverifiable wording"
assert_run_not_contains "Graphics fix uninstalled" "15h no success claim on unverifiable manifest"
assert_run_not_contains "graphics file record(s) outside the rollback scope" "15h unverifiable path must not use the retained wording"
assert_rollback_called "15h rollback ran before the corrupt write"
assert_stub_not_contains "daemon-reload" "15h abort precedes daemon-reload"
assert_stub_not_contains "update-grub" "15h abort precedes regeneration"
assert_journal_exists "15h journal retained for retry"
assert_journal_values false false manifest-service-record false "15h journal values false/false"

# 15i Multi-target retained list: with both the worker and grub
#     records retained, the guidance must join them with a uniform
#     ", " in manifest order (the paste -sd ', ' delimiter cycling
#     rendered "worker,grub" without the space).
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/usr/local/bin/chell-cdclk-fix.sh /etc/default/grub" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "15i multi-target retained uninstall fails"
assert_run_contains "/usr/local/bin/chell-cdclk-fix.sh, /etc/default/grub" "15i retained wording lists worker, grub joined exactly"
assert_journal_exists "15i journal retained for retry"
assert_pending_marker_exists "15i pending-regeneration marker retained"
assert_manifest_record_present "/usr/local/bin/chell-cdclk-fix.sh" graphics "15i worker record kept verbatim"
assert_manifest_record_present "/etc/default/grub" graphics "15i grub record kept verbatim"
assert_manifest_record_absent "/etc/systemd/system/chell-cdclk-fix.service" graphics "15i unit record consumed by rollback"
assert_stub_not_contains "daemon-reload" "15i retained abort precedes daemon-reload"

# ---------------------------------------------------------------------------
# 15j-n. EACCES fail-closed readers (round 7): when sudo cannot
#     confirm existence (STUB_SUDO_FAIL_PATTERN='-n true*' forces the
#     direct-python fallback), an inaccessible manifest dir must not
#     read as absent. Only an lstat FileNotFoundError proves absence;
#     PermissionError/other OSError maps to the corrupt code for each
#     reader (detector 2, journal 2, capture 3). Snapshots live
#     outside the manifest dir and the mode is restored IMMEDIATELY
#     after capturing rc/output, before any filesystem assert. Root
#     bypasses DAC, so each case is skipped wholesale under root.
# ---------------------------------------------------------------------------

# 15j Detector EACCES + recovered retry: the stub consumes the
#     graphics records in rollback, then chmods the manifest dir 000
#     (STUB_ROLLBACK_CHMOD_MANIFEST_DIR hook), so the retained
#     detector's lstat gets PermissionError -> rc2 -> unverifiable
#     abort with journal and marker retained. The retry (no
#     chmod/pattern) resumes from the retained journal: the consumed
#     stub reports untracked, but the journal false/false still owns
#     the service, so the uninstall completes and clears both files.
if [ "$(id -u)" -ne 0 ]; then
    reset_rc2_state
    seed_systemctl_state unit-exists
    seed_manifest_section15
    RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' STUB_ROLLBACK_CHMOD_MANIFEST_DIR=000 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --uninstall 2>&1)"
    RUN_RC=$?
    chmod 755 "$CROS_ENABLEMENT_MANIFEST_DIR"
    assert_run_rc 1 "15j detector EACCES uninstall fails"
    assert_run_contains "could not be verified" "15j detector rc2 unverifiable wording"
    assert_run_contains "detector rc=2" "15j detector rc reported"
    assert_run_not_contains "Graphics fix uninstalled" "15j no success claim on unverifiable manifest"
    assert_run_not_contains "outside the rollback scope" "15j unverifiable path must not use the retained wording"
    assert_rollback_called "15j rollback ran before detector EACCES"
    assert_stub_not_contains "daemon-reload" "15j abort precedes daemon-reload"
    assert_stub_not_contains "update-grub" "15j abort precedes regeneration"
    assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "15j abort precedes post-apply enable"
    assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "15j abort precedes post-apply start"
    assert_journal_exists "15j journal retained for retry"
    assert_journal_values false false manifest-service-record false "15j journal values false/false"
    assert_pending_marker_exists "15j marker retained"
    assert_pending_marker_content "pending" "15j marker content stays pending"
    assert_manifest_graphics_clean "15j graphics records consumed before chmod (post-restore read)"
    reset_stub_log
    reset_rollback_log
    RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "15j retry succeeds after EACCES clears"
    assert_run_contains "Graphics fix uninstalled" "15j retry success"
    assert_run_not_contains "could not be verified" "15j retry no unverifiable wording"
    assert_stub_contains "daemon-reload" "15j retry daemon-reload runs"
    assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "15j retry preserves untracked worker (no rm)"
    assert_journal_absent "15j retry clears journal on success"
    assert_pending_marker_absent "15j retry clears marker on success"
else
    echo "SKIP: 15j detector EACCES (root bypasses DAC)"
fi

# 15k Journal EACCES on uninstall: the journal read is the first
#     gate, so an inaccessible manifest dir (journal lstat
#     PermissionError -> rc2) aborts as malformed before the tracked
#     gate, marker write, precapture or any stop/rollback.
if [ "$(id -u)" -ne 0 ]; then
    reset_rc2_state
    seed_systemctl_state unit-exists enabled active
    seed_manifest_graphics_active
    seed_journal 1 1 manifest-service-record 0
    cp "$MANIFEST_JSON_FILE" "$SANDBOX/snap-15k-manifest.json"
    cp "$JOURNAL_FILE" "$SANDBOX/snap-15k-journal.json"
    chmod 000 "$CROS_ENABLEMENT_MANIFEST_DIR"
    RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --uninstall 2>&1)"
    RUN_RC=$?
    chmod 755 "$CROS_ENABLEMENT_MANIFEST_DIR"
    assert_run_rc 1 "15k journal EACCES uninstall fails"
    assert_run_contains "is malformed" "15k journal rc2 malformed wording"
    assert_rollback_absent "15k no rollback on journal EACCES"
    assert_stub_not_contains "systemctl stop" "15k no stop on journal EACCES"
    assert_pending_marker_absent "15k read abort precedes marker write"
    if cmp -s "$SANDBOX/snap-15k-manifest.json" "$MANIFEST_JSON_FILE"; then
        ok
    else
        fail "15k manifest bytes unchanged"
    fi
    assert_journal_byte_identical "$SANDBOX/snap-15k-journal.json" "15k journal bytes unchanged"
    assert_manifest_svc_record true true "15k svc record intact true/true"
else
    echo "SKIP: 15k journal EACCES uninstall (root bypasses DAC)"
fi

# 15l Journal EACCES on the install gate: --install-service must
#     refuse (read rc=2) before any worker install when the pending
#     journal in an inaccessible dir cannot be proven absent.
if [ "$(id -u)" -ne 0 ]; then
    reset_rc2_state
    seed_systemctl_state unit-exists enabled active
    seed_manifest_graphics_active
    seed_journal 1 1 manifest-service-record 0
    cp "$JOURNAL_FILE" "$SANDBOX/snap-15l-journal.json"
    chmod 000 "$CROS_ENABLEMENT_MANIFEST_DIR"
    RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --install-service 2>&1)"
    RUN_RC=$?
    chmod 755 "$CROS_ENABLEMENT_MANIFEST_DIR"
    assert_run_rc 1 "15l journal EACCES install gate fails"
    assert_run_contains "unreadable/malformed (read rc=2)" "15l journal rc2 install-gate wording"
    assert_run_contains "refusing to install" "15l install refused on unreadable journal"
    assert_stub_not_contains "install -Dm755" "15l journal EACCES worker NOT installed"
    assert_journal_byte_identical "$SANDBOX/snap-15l-journal.json" "15l journal bytes unchanged"
else
    echo "SKIP: 15l journal EACCES install gate (root bypasses DAC)"
fi

# 15m Capture EACCES on the default path: the default preflight
#     capture runs before the journal gate, so an inaccessible
#     manifest dir (manifest lstat PermissionError -> capture rc3)
#     aborts the bare default install before any mutation.
if [ "$(id -u)" -ne 0 ]; then
    reset_install_state
    printf '%s\n' '{"version":"2.0","records":[],"services":[],"groups":[]}' > "$MANIFEST_JSON_FILE"
    cp "$MANIFEST_JSON_FILE" "$SANDBOX/snap-15m-manifest.json"
    chmod 000 "$CROS_ENABLEMENT_MANIFEST_DIR"
    RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" 2>&1)"
    RUN_RC=$?
    chmod 755 "$CROS_ENABLEMENT_MANIFEST_DIR"
    assert_run_rc 1 "15m capture EACCES default install fails"
    assert_run_contains "manifest corrupt/unreadable" "15m capture rc3 preflight wording"
    assert_run_contains "capture rc=3" "15m capture rc reported"
    assert_stub_not_contains "install -Dm755" "15m capture EACCES worker NOT installed"
    if cmp -s "$SANDBOX/snap-15m-manifest.json" "$MANIFEST_JSON_FILE"; then
        ok
    else
        fail "15m manifest bytes unchanged"
    fi
else
    echo "SKIP: 15m capture EACCES default path (root bypasses DAC)"
fi

# 15n Capture open-arm: the manifest FILE is chmod 000 in a
#     searchable dir, so lstat succeeds and the open arm must exit
#     capture rc3 (the pre-existing pin, cf. 14m5) before any worker
#     install. Restores the file mode immediately after the run.
if [ "$(id -u)" -ne 0 ]; then
    reset_install_state
    printf '%s\n' '{"version":"2.0","records":[],"services":[],"groups":[]}' > "$MANIFEST_JSON_FILE"
    cp "$MANIFEST_JSON_FILE" "$SANDBOX/snap-15n-manifest.json"
    chmod 000 "$MANIFEST_JSON_FILE"
    RUN_OUT="$(STUB_SUDO_FAIL_PATTERN='-n true*' CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" timeout 15 bash "$RC2_BIN" --install-service 2>&1)"
    RUN_RC=$?
    chmod 644 "$MANIFEST_JSON_FILE"
    assert_run_rc 1 "15n capture open-arm install fails"
    assert_run_contains "manifest corrupt/unreadable" "15n capture rc3 preflight wording"
    assert_run_contains "capture rc=3" "15n capture rc reported"
    assert_stub_not_contains "install -Dm755" "15n capture open-arm worker NOT installed"
    if cmp -s "$SANDBOX/snap-15n-manifest.json" "$MANIFEST_JSON_FILE"; then
        ok
    else
        fail "15n manifest content unchanged"
    fi
else
    echo "SKIP: 15n capture open-arm (root bypasses DAC)"
fi

# ---------------------------------------------------------------------------
# 16. Uninstall provenance tombstone + legacy-cleanup eligibility
#     (round-7 P2): a partial rollback can restore an original
#     worker/unit and consume its record while a sibling graphics
#     record remains, so a retry with
#     CROS_GRAPHICS_REMOVE_UNTRACKED=1 must never delete the restored
#     originals or newly own/quiesce the restored unit. The
#     tombstone (graphics-uninstall-provenance.pending) is written
#     before rollback on any managed uninstall, is never cleared by
#     an uninstall, and gates the opt-in to positively identified
#     legacy-only first uninstalls only. Genuine legacy cases (7c
#     opt-in, 9n opt-in, 7f) gained assert_provenance_absent pins in
#     place (no standalone 16e section); 11f gained an exists pin.
# ---------------------------------------------------------------------------

# 16a Owned/journal retry: attempt 1 retains the grub record (the
#     §15 seed shape), aborting rc1 after worker/unit records were
#     consumed; attempt 2 (retain cleared, opt-in set on both) must
#     complete via the journal without rm-ing the restored files.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_ROLLBACK_RETAIN_TARGETS="/etc/default/grub" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "16a attempt1 retained-grub uninstall fails"
assert_run_contains "graphics file record(s) outside the rollback scope" "16a attempt1 retained wording"
assert_run_not_contains "Graphics fix uninstalled" "16a attempt1 no success claim"
assert_provenance_exists "16a attempt1 provenance tombstone written before rollback"
assert_journal_exists "16a attempt1 journal retained for retry"
assert_journal_values false false manifest-service-record false "16a attempt1 journal values false/false"
assert_pending_marker_exists "16a attempt1 marker retained"
assert_manifest_record_present "/etc/default/grub" graphics "16a attempt1 grub record retained (manifest grub only)"
assert_manifest_record_absent "/usr/local/bin/chell-cdclk-fix.sh" graphics "16a attempt1 worker record consumed"
assert_manifest_record_absent "/etc/systemd/system/chell-cdclk-fix.service" graphics "16a attempt1 unit record consumed"
assert_manifest_svc_record false false "16a attempt1 svc restored false/false for retry"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16a attempt1 no targeted worker rm"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16a attempt1 no targeted unit rm"
assert_stub_not_contains "daemon-reload" "16a attempt1 retained abort precedes daemon-reload"
assert_stub_not_contains "update-grub" "16a attempt1 retained abort precedes GRUB regeneration"

reset_stub_log
reset_rollback_log
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16a attempt2 retry with opt-in succeeds"
assert_run_contains "Graphics fix uninstalled" "16a attempt2 success"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16a attempt2 opt-in must not delete restored worker"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16a attempt2 opt-in must not delete restored unit"
assert_stub_not_contains "systemctl enable chell-cdclk-fix.service" "16a attempt2 no enable"
assert_stub_not_contains "systemctl start chell-cdclk-fix.service" "16a attempt2 no start"
assert_journal_absent "16a attempt2 journal cleared on success"
assert_pending_marker_absent "16a attempt2 marker cleared on regen success"
assert_provenance_exists "16a attempt2 provenance tombstone STILL present (never cleared by uninstall)"
assert_manifest_record_absent "/etc/default/grub" graphics "16a attempt2 grub record consumed"
assert_manifest_svc_absent "16a attempt2 svc consumed on success"
assert_run_contains "they may be originals restored by manifest rollback" "16a attempt2 manual-only guidance"
assert_run_not_contains "re-run uninstall with CROS_GRAPHICS_REMOVE_UNTRACKED=1" "16a attempt2 must not suggest the opt-in for preserved paths"

# 16b Unowned/file-only retry (no journal, no marker): worker+unit+
#     modprobe records was_existing=true, no service record. The
#     retained modprobe record aborts attempt 1; attempt 2 with the
#     opt-in must preserve both files and leave the enabled/active
#     service completely untouched (derivation (c) blocked).
seed_manifest_section16b() {
    seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [
    {"target": "/usr/local/bin/chell-cdclk-fix.sh", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/systemd/system/chell-cdclk-fix.service", "component": "graphics", "was_existing": true, "backup_path": ""},
    {"target": "/etc/modprobe.d/99-hp-chell-power.conf", "component": "graphics", "was_existing": true, "backup_path": ""}
  ],
  "services": [],
  "groups": []
}
JSON
}

reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_section16b
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_ROLLBACK_RETAIN_TARGETS="/etc/modprobe.d/99-hp-chell-power.conf" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "16b attempt1 retained-modprobe uninstall fails"
assert_run_contains "graphics file record(s) outside the rollback scope" "16b attempt1 retained wording"
assert_run_not_contains "Graphics fix uninstalled" "16b attempt1 no success claim"
assert_provenance_exists "16b attempt1 provenance tombstone written"
assert_journal_absent "16b attempt1 unowned: no journal written"
assert_pending_marker_absent "16b attempt1 no grub record/marker"
assert_manifest_svc_absent "16b attempt1 no svc synthesized"
assert_manifest_record_present "/etc/modprobe.d/99-hp-chell-power.conf" graphics "16b attempt1 modprobe record retained"
assert_manifest_record_absent "/usr/local/bin/chell-cdclk-fix.sh" graphics "16b attempt1 worker record consumed"
assert_manifest_record_absent "/etc/systemd/system/chell-cdclk-fix.service" graphics "16b attempt1 unit record consumed"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16b attempt1 no targeted worker rm"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16b attempt1 no targeted unit rm"
assert_stub_not_contains "daemon-reload" "16b attempt1 retained abort precedes daemon-reload"
assert_stub_not_contains "update-grub" "16b attempt1 retained abort precedes regeneration"
assert_no_service_mutations "16b attempt1 unowned must not mutate service"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then ok; else fail "16b attempt1 enabled flag must be intact"; fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then ok; else fail "16b attempt1 active flag must be intact"; fi

reset_stub_log
reset_rollback_log
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16b attempt2 retry with opt-in succeeds"
assert_run_contains "Graphics fix uninstalled" "16b attempt2 success"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16b attempt2 opt-in must not delete restored worker"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16b attempt2 opt-in must not delete restored unit"
assert_no_service_mutations "16b attempt2 derivation (c) blocked by eligibility: no service mutations"
assert_stub_not_contains "update-grub" "16b attempt2 must not regenerate GRUB (no grub record/marker)"
assert_journal_absent "16b attempt2 unowned retry never creates a journal"
assert_pending_marker_absent "16b attempt2 no marker"
assert_provenance_exists "16b attempt2 provenance tombstone retained"
assert_manifest_svc_absent "16b attempt2 no svc synthesized"
assert_run_contains "they may be originals restored by manifest rollback" "16b attempt2 manual-only guidance"
assert_run_not_contains "re-run uninstall with CROS_GRAPHICS_REMOVE_UNTRACKED=1" "16b attempt2 must not suggest the opt-in"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then ok; else fail "16b attempt2 enabled flag must be intact"; fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then ok; else fail "16b attempt2 active flag must be intact"; fi

# 16b-retry-optin subvariant: opt-in absent on attempt 1, added only
# on the retry -- same preserved/no-mutation outcome.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_section16b
RUN_OUT="$(STUB_ROLLBACK_RETAIN_TARGETS="/etc/modprobe.d/99-hp-chell-power.conf" MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "16b-retry-optin attempt1 without opt-in fails retained"
assert_provenance_exists "16b-retry-optin attempt1 provenance tombstone written"
assert_journal_absent "16b-retry-optin attempt1 no journal"
assert_pending_marker_absent "16b-retry-optin attempt1 no marker"

reset_stub_log
reset_rollback_log
RUN_OUT="$(CROS_GRAPHICS_REMOVE_UNTRACKED=1 MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16b-retry-optin attempt2 with opt-in succeeds"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16b-retry-optin must not delete restored worker"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16b-retry-optin must not delete restored unit"
assert_no_service_mutations "16b-retry-optin derivation (c) blocked: no service mutations"
assert_stub_not_contains "update-grub" "16b-retry-optin must not regenerate GRUB"
assert_provenance_exists "16b-retry-optin provenance retained"
assert_manifest_svc_absent "16b-retry-optin no svc synthesized"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then ok; else fail "16b-retry-optin enabled flag must be intact"; fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then ok; else fail "16b-retry-optin active flag must be intact"; fi

# 16c Kill-after-consume direct seed: consumed state, empty manifest,
#     tombstone seeded, no journal/marker -- a single opt-in run must
#     preserve everything (the post-partial-rollback retry shape).
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
JSON
touch "$RC2_STATE_DIR/consumed"
seed_provenance
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16c consumed+provenance opt-in uninstall succeeds preserved"
assert_run_contains "Graphics fix uninstalled" "16c success"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16c no targeted worker rm"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16c no targeted unit rm"
assert_no_service_mutations "16c derivation (c) blocked: no service mutations"
assert_provenance_exists "16c provenance retained after success"
assert_journal_absent "16c no journal"
assert_pending_marker_absent "16c no marker"
assert_run_contains "they may be originals restored by manifest rollback" "16c manual-only guidance"
assert_run_not_contains "re-run uninstall with CROS_GRAPHICS_REMOVE_UNTRACKED=1" "16c must not suggest the opt-in"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then ok; else fail "16c enabled flag must be intact"; fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then ok; else fail "16c active flag must be intact"; fi

# 16d Post-success second uninstall (direct-seed shape): two
#     sequential opt-in runs over empty records + tombstone + consumed
#     must both preserve with no mutations; the second run pins the
#     never-clear-on-uninstall-success rule.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
JSON
touch "$RC2_STATE_DIR/consumed"
seed_provenance
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16d first post-success opt-in uninstall succeeds preserved"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16d run1 no targeted worker rm"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16d run1 no targeted unit rm"
assert_no_service_mutations "16d run1 no service mutations"
assert_provenance_exists "16d run1 provenance retained (not cleared on success)"

reset_stub_log
reset_rollback_log
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16d second post-success opt-in uninstall succeeds preserved"
assert_run_contains "Graphics fix uninstalled" "16d run2 success"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16d run2 no targeted worker rm (never-clear pin)"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16d run2 no targeted unit rm (never-clear pin)"
assert_no_service_mutations "16d run2 no service mutations"
assert_provenance_exists "16d run2 provenance still retained"
assert_run_contains "they may be originals restored by manifest rollback" "16d run2 manual-only guidance"
if [ -f "$STUB_SYSTEMCTL_STATE/enabled" ]; then ok; else fail "16d run2 enabled flag must be intact"; fi
if [ -f "$STUB_SYSTEMCTL_STATE/active" ]; then ok; else fail "16d run2 active flag must be intact"; fi

# 16f Provenance write failure: the tombstone path pre-created as a
#     DIRECTORY must abort rc1 before the marker write and before
#     rollback (write-before-marker order), with no stub activity.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_section15
mkdir -p "$PROVENANCE_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 1 "16f provenance-directory uninstall aborts"
assert_run_contains "Refusing to replace" "16f provenance directory refused as non-regular"
assert_run_contains "Failed to record uninstall provenance" "16f failed-to-record wording"
assert_run_not_contains "Graphics fix uninstalled" "16f no success claim"
assert_rollback_absent "16f abort precedes rollback"
assert_stub_absent "16f abort precedes any stubbed sudo call"
assert_pending_marker_absent "16f provenance write precedes the marker write"
assert_journal_absent "16f abort precedes derivation/journal write"
assert_manifest_svc_record false false "16f manifest svc record intact"
if [ -d "$PROVENANCE_FILE" ]; then ok; else fail "16f provenance directory must remain (refused, not replaced)"; fi
rm -rf "$PROVENANCE_FILE"

# 16f-dangling (cheap subvariant): a dangling symlink at the
#     tombstone path counts as pre-existing provenance (ineligible),
#     skips the writer, and the run proceeds preserved.
reset_rc2_state
seed_systemctl_state unit-exists enabled active
seed_manifest_json << 'JSON'
{
  "version": "2.0",
  "records": [],
  "services": [],
  "groups": []
}
JSON
touch "$RC2_STATE_DIR/consumed"
ln -s "$SANDBOX/no-such-provenance-target" "$PROVENANCE_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 CROS_GRAPHICS_REMOVE_UNTRACKED=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16f-dangling dangling-provenance opt-in uninstall proceeds preserved"
assert_stub_not_contains "rm -f /usr/local/bin/chell-cdclk-fix.sh" "16f-dangling no targeted worker rm"
assert_stub_not_contains "rm -f /etc/systemd/system/chell-cdclk-fix.service" "16f-dangling no targeted unit rm"
assert_no_service_mutations "16f-dangling no service mutations"
assert_provenance_exists "16f-dangling dangling provenance link retained (ineligible)"
if [ -L "$PROVENANCE_FILE" ]; then ok; else fail "16f-dangling provenance symlink must still be present"; fi

# 16g Install clears the tombstone only after a fully successful
#     install (daemon-reload + enable); failures and dry-runs retain.
reset_install_state
seed_provenance
rm -f "$STUB_SYSTEMCTL_STATE/enabled" "$STUB_SYSTEMCTL_STATE/active"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16g successful install"
assert_run_contains "Enabled chell-cdclk-fix.service" "16g install success"
assert_provenance_absent "16g successful install clears provenance tombstone"

reset_install_state
seed_provenance
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_SUDO_FAIL_PATTERN='*daemon-reload*' STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service 2>&1)"
RUN_RC=$?
assert_run_rc 1 "16g daemon-reload-fail install aborts"
assert_run_not_contains "Enabled chell-cdclk-fix.service" "16g daemon-reload-fail no success claim"
assert_provenance_exists "16g daemon-reload-fail install retains provenance tombstone"

reset_install_state
printf 'keep-me\n' > "$PROVENANCE_FILE"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --install-service --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16g install dry-run previews rc0"
assert_stub_absent "16g install dry-run invoked stubbed sudo"
assert_rollback_absent "16g install dry-run invoked rollback"
if [ -f "$PROVENANCE_FILE" ] && [ "$(cat "$PROVENANCE_FILE")" = "keep-me" ]; then ok; else fail "16g install dry-run must not clear/rewrite provenance (sentinel unchanged)"; fi

# Uninstall dry-run with a seeded provenance sentinel: existence-only
# probe, not-eligible preview suffix, no writes of any kind.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
printf 'keep-me\n' > "$PROVENANCE_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_WORKER_RC=0 MANIFEST_HAS_TARGET_UNIT_RC=0 MANIFEST_HAS_TARGET_GRUB_RC=0 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16g uninstall dry-run with provenance previews rc0"
assert_run_contains "legacy cleanup not eligible here: previously managed paths may be present; a real run would preserve and advise manual verification" "16g uninstall dry-run not-eligible preview suffix"
assert_run_contains "positively identified legacy-only first uninstall" "16g uninstall dry-run eligible ownership wording"
assert_run_not_contains "(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)" "16g uninstall dry-run must not suggest the opt-in suffix when provenance present"
assert_stub_absent "16g uninstall dry-run invoked stubbed sudo"
assert_rollback_absent "16g uninstall dry-run invoked rollback"
assert_pending_marker_absent "16g uninstall dry-run writes no marker"
assert_journal_absent "16g uninstall dry-run writes no journal"
if [ -f "$PROVENANCE_FILE" ] && [ "$(cat "$PROVENANCE_FILE")" = "keep-me" ]; then ok; else fail "16g uninstall dry-run provenance sentinel must be unchanged"; fi

# 16g corrupt-manifest dry-run subcase: with provenance seeded, the
# rc>1 (ownership-unknown) preserve preview must use the same
# not-eligible suffix, not suggest the legacy opt-in.
reset_rc2_state
seed_systemctl_state unit-exists
seed_manifest_section15
printf 'keep-me\n' > "$PROVENANCE_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=2 STUB_STATE_DIR="$RC2_STATE_DIR" ROLLBACK_STUB_LOG="$ROLLBACK_STUB_LOG_FILE" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "16g corrupt-manifest uninstall dry-run with provenance previews rc0"
assert_run_contains "legacy cleanup not eligible here: previously managed paths may be present; a real run would preserve and advise manual verification" "16g corrupt-manifest uninstall dry-run not-eligible preview suffix"
assert_run_not_contains "(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)" "16g corrupt-manifest uninstall dry-run must not suggest the opt-in suffix when provenance present"
assert_stub_absent "16g corrupt-manifest uninstall dry-run invoked stubbed sudo"
assert_rollback_absent "16g corrupt-manifest uninstall dry-run invoked rollback"
if [ -f "$PROVENANCE_FILE" ] && [ "$(cat "$PROVENANCE_FILE")" = "keep-me" ]; then ok; else fail "16g corrupt-manifest uninstall dry-run provenance sentinel must be unchanged"; fi

# A service journal alone disqualifies the legacy cleanup suggestion.
reset_rc2_state
seed_journal 0 0 explicit-legacy-cleanup 0
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "journal-only uninstall preview"
assert_run_not_contains "(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)" "journal-only preview refuses cleanup"
assert_journal_exists "journal-only preview preserves journal"

# Preview independent pending boot obligations without mutating markers.
reset_rc2_state
seed_manifest_json << 'JSON'
{"version":"2.0","records":[],"services":[],"groups":[]}
JSON
touch "$CROS_ENABLEMENT_MANIFEST_DIR/graphics-initramfs-regen.pending"
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "initramfs-only uninstall preview"
assert_run_not_contains "(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)" "initramfs-only preview refuses cleanup"
assert_run_contains "Would regenerate initramfs for pending regeneration" "initramfs-only preview reports pending"
assert_run_not_contains "Would regenerate GRUB/boot configuration for pending" "initramfs-only preview does not claim pending GRUB"
RUN_OUT="$(CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 CROS_DMI_DIR="$DMI_EXACT" MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "initramfs-only install preview"
assert_run_contains "Would regenerate initramfs for pending regeneration" "initramfs-only install preview reports pending"
touch "$PENDING_REGEN_FILE"
RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
RUN_RC=$?
assert_run_rc 0 "both markers uninstall preview"
assert_run_not_contains "(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)" "pending GRUB preview refuses cleanup"
assert_run_contains "Would regenerate initramfs for pending regeneration" "both markers preview initramfs"
assert_run_contains "Would regenerate GRUB/boot configuration for pending regeneration" "both markers preview GRUB"
assert_run_not_contains "Would regenerate GRUB/boot configuration only if" "both markers avoid conditional GRUB fallback"
assert_pending_marker_exists "both markers preserve GRUB marker"
if [ -f "$CROS_ENABLEMENT_MANIFEST_DIR/graphics-initramfs-regen.pending" ]; then ok; else fail "both markers preserve initramfs marker"; fi

echo ""
# Service-only and unrelated graphics file records also block the opt-in.
for dry_case in service record; do
    reset_rc2_state
    if [ "$dry_case" = service ]; then
        seed_manifest_json << 'JSON'
{"version":"2.0","records":[],"services":[{"name":"chell-cdclk-fix.service","component":"graphics","was_enabled":false,"was_active":false}],"groups":[]}
JSON
    else
        seed_manifest_json << 'JSON'
{"version":"2.0","records":[{"target":"/etc/other-graphics.conf","component":"graphics","was_existing":false}],"services":[],"groups":[]}
JSON
    fi
    RUN_OUT="$(MANIFEST_HAS_TARGET_RC=1 STUB_STATE_DIR="$RC2_STATE_DIR" PATH="$SANDBOX/stubbin:$PATH" STUB_LOG="$STUB_LOG_FILE" bash "$RC2_BIN" --uninstall --dry-run 2>&1)"
    RUN_RC=$?
    assert_run_rc 0 "$dry_case-only dry-run preview"
    assert_run_not_contains "(remove only with CROS_GRAPHICS_REMOVE_UNTRACKED=1)" "$dry_case-only preview does not suggest opt-in"
    assert_run_contains "legacy cleanup not eligible" "$dry_case-only preview reports ineligibility"
    assert_rollback_absent "$dry_case-only preview does not roll back"
done

# Exercise the real staging writer with shell metacharacters in its directory.
# A sudo shim executes only local commands inside the test sandbox.
writer_functions="$SANDBOX/writer-functions.sh"
sed -n '/^graphics_refuse_nonregular() {/,/^# Same sequence from a source file/p' "$GRAPHICS_SCRIPT" > "$writer_functions"
writer_dir="$SANDBOX/quote'\$(touch injected); space"
# shellcheck source=/dev/null
if (
    cd "$SANDBOX"
    source "$writer_functions"
    sudo() { "$@"; }
    log_error() { printf '%s\n' "$*" >&2; }
    mkdir -p "$writer_dir"
    printf 'payload\n' | graphics_atomic_write_file "$writer_dir/output" 644
) && [ "$(cat "$writer_dir/output")" = payload ] && [ "$(stat -c %a "$writer_dir/output")" = 644 ] && [ ! -e "$SANDBOX/injected" ]; then
    ok
else
    fail "atomic writer preserves special-character path content or mode"
fi

# Writer failure: a failing tee (partial staging write) must return
# nonzero, leave the destination unchanged and sweep the staging file.
# The sudo shim execs its arguments, so a tee() function intercepts the
# writer's `sudo tee -- <staging>` call ($2 is the staging path).
writer_fail_dir="$SANDBOX/writer-failure"
mkdir -p "$writer_fail_dir"
printf 'sentinel\n' > "$writer_fail_dir/output"
# shellcheck source=/dev/null
if (
    cd "$SANDBOX"
    source "$writer_functions"
    sudo() { "$@"; }
    tee() {
        printf 'partial' > "${2}"
        return 1
    }
    log_error() { printf '%s\n' "$*" >&2; }
    printf 'payload\n' | graphics_atomic_write_file "$writer_fail_dir/output" 644 2> /dev/null
); then
    fail "atomic writer returns nonzero when staging tee fails"
else
    ok
fi
if [ "$(cat "$writer_fail_dir/output")" = sentinel ]; then
    ok
else
    fail "atomic writer tee failure leaves destination unchanged"
fi
if [ -z "$(find "$writer_fail_dir" -name '.chell-cdclk.tmp.*' -print -quit)" ]; then
    ok
else
    fail "atomic writer tee failure sweeps staging residue"
fi

echo "graphics installed-layout tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
