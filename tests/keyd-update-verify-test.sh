#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/keyd-update-verify-test.sh - Mocked regression test for the
# "verify the same owner in the current invocation" block embedded in
# keyboard/README.md and keyboard/README.zh-TW.md.
#
# The block is extracted from the READMEs (first ```bash fence after the
# verify bullet, dedented by the 2-space list indent) and sourced in a
# subshell per scenario, with stub systemctl/journalctl scripts first in
# PATH. The stubs are driven only by MOCK_* environment variables, so the
# test needs no root, no /etc, no systemd, no keyd and no network:
#
#   bash tests/keyd-update-verify-test.sh
#
# Regression covered: an initially inactive service must be verified
# when it later becomes active (was_active stays the historical value;
# the block must branch on the CURRENT state), a still-inactive service
# defers (exit 0, not a pass), and failed/unknown current states are
# failures, never deferrals. EN/zh block parity is asserted as well.

set -euo pipefail

# mapfile/arrays need bash 4 (same guard as tests/keyd-behavior-test.sh).
if ((BASH_VERSINFO[0] < 4)); then
    echo "FAIL: bash >= 4 required" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
README_EN="$REPO_ROOT/keyboard/README.md"
README_ZH="$REPO_ROOT/keyboard/README.zh-TW.md"
EN_MARKER="**Verify the same owner"
ZH_MARKER="**在現行 invocation 中驗證同一擁有者"
TEST_OWNER="/etc/keyd/default.conf"
TEST_INV="0123456789abcdef0123456789abcdef"

if ! SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/keyd-update-verify-test.XXXXXX")"; then
    echo "FAIL: mktemp -d failed" >&2
    exit 1
fi
trap 'rm -rf -- "${SANDBOX}"' EXIT

STUB_DIR="$SANDBOX/stub"
JOURNAL_DIR="$SANDBOX/journals"
EN_BLOCK="$SANDBOX/en-block.sh"
ZH_BLOCK="$SANDBOX/zh-block.sh"
CALL_LOG="$SANDBOX/journal-calls.log"
mkdir -p "$STUB_DIR" "$JOURNAL_DIR"
: > "$CALL_LOG"

cat > "$STUB_DIR/systemctl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
    "is-active keyd")
        printf '%s\n' "${MOCK_IS_ACTIVE:-}"
        exit "${MOCK_IS_ACTIVE_RC:-0}"
        ;;
    "show -p InvocationID --value keyd")
        printf '%s\n' "${MOCK_INV:-}"
        exit "${MOCK_SHOW_RC:-0}"
        ;;
    *)
        echo "stub systemctl: unexpected args: $*" >&2
        exit 99
        ;;
esac
EOF

cat > "$STUB_DIR/journalctl" << 'EOF'
#!/usr/bin/env bash
printf 'called\n' >> "${MOCK_CALL_LOG:?MOCK_CALL_LOG not set}"
case "$*" in
    "-b _SYSTEMD_INVOCATION_ID=${MOCK_INV:-}")
        ;;
    *)
        echo "stub journalctl: unexpected args: $*" >&2
        exit 99
        ;;
esac
if [ "${MOCK_JOURNAL_RC:-0}" -ne 0 ]; then
    exit "${MOCK_JOURNAL_RC}"
fi
cat "${MOCK_JOURNAL_FILE:?MOCK_JOURNAL_FILE not set}"
EOF
chmod +x "$STUB_DIR/systemctl" "$STUB_DIR/journalctl"

# Real journal lines (pinned keyd daemon.c): the match line is
# "DEVICE: match    <id>  <path>\t(<name>)", and errors include
# "ERROR: ..." and "... failed ..." forms.
printf 'Dec 09 12:00:01 host keyd[1234]: DEVICE: ignoring 0002:0002:0002  (Some External Keyboard)\nDec 09 12:00:01 host keyd[1234]: DEVICE: match    0001:0001:0001  /etc/keyd/default.conf\t(AT Translated Set 2 keyboard)\nDec 09 12:00:01 host keyd[1234]: Starting keyd 2.6.0\n' > "$JOURNAL_DIR/correct.txt"
printf 'Dec 09 12:00:01 host keyd[1234]: DEVICE: match    0001:0001:0001  /etc/keyd/other.conf\t(AT Translated Set 2 keyboard)\n' > "$JOURNAL_DIR/wrong-owner.txt"
printf 'Dec 09 12:00:01 host keyd[1234]: DEVICE: match    0001:0002:0001  /etc/keyd/default.conf\t(AT Translated Set 2 keyboard)\n' > "$JOURNAL_DIR/wrong-device.txt"
printf 'Dec 09 12:00:01 host keyd[1234]: DEVICE: match    0001:0001:0001  /etc/keyd/default.conf\t(AT Translated Set 2 keyboard)\nDec 09 12:00:02 host keyd[1234]: ERROR: could not fetch device name of /dev/input/event0\n' > "$JOURNAL_DIR/error.txt"
printf 'Dec 09 12:00:01 host keyd[1234]: DEVICE: match    0001:0001:0001  /etc/keyd/default.conf\t(AT Translated Set 2 keyboard)\nDec 09 12:00:01 host keyd[1234]: DEVICE: match    0001:0001:0002  /etc/keyd/default.conf\t(AT Translated Set 2 keyboard)\n' > "$JOURNAL_DIR/two-matches.txt"

extract_block() {
    local readme="$1" marker="$2" out="$3"
    awk -v marker="$marker" '
        index($0, marker) { found=1; next }
        found && /^[[:space:]]*```bash[[:space:]]*$/ { in_block=1; next }
        in_block && /^[[:space:]]*```[[:space:]]*$/ { exit }
        in_block { print }
    ' "$readme" | sed 's/^  //' > "$out"
}

extract_block "$README_EN" "$EN_MARKER" "$EN_BLOCK"
extract_block "$README_ZH" "$ZH_MARKER" "$ZH_BLOCK"

for block in "$EN_BLOCK" "$ZH_BLOCK"; do
    if [ ! -s "$block" ] || ! grep -q "was_active" "$block"; then
        echo "FAIL: extraction produced no usable verify block in $block" >&2
        exit 1
    fi
done

failures=0

if ! cmp -s "$EN_BLOCK" "$ZH_BLOCK"; then
    echo "FAIL: EN/zh verify blocks differ (dedented):" >&2
    diff -u "$EN_BLOCK" "$ZH_BLOCK" >&2 || true
    failures=$((failures + 1))
fi

# run_case <name> <was_active> <now_active> <invocation> <journal_rc>
#          <journal_file> <expect_rc> <expect_journal:yes|no> [needle...]
run_case() {
    local name="$1" case_was="$2" case_now="$3" case_inv="$4" case_journal_rc="$5"
    local case_journal_file="$6" expect_rc="$7" expect_journal="$8"
    shift 8
    local out rc=0 called=no ok=1 needle
    : > "$CALL_LOG"
    out="$(
        export owner="$TEST_OWNER" was_active="$case_was"
        export MOCK_IS_ACTIVE="$case_now" MOCK_INV="$case_inv"
        export MOCK_JOURNAL_RC="$case_journal_rc" MOCK_JOURNAL_FILE="$case_journal_file"
        export MOCK_CALL_LOG="$CALL_LOG" PATH="$STUB_DIR:$PATH"
        set +e
        set +u
        # shellcheck disable=SC1090 # extracted README block; path is a variable by design
        . "$EN_BLOCK" 2>&1
    )" || rc=$?
    if [ -s "$CALL_LOG" ]; then
        called=yes
    fi
    if [ "$rc" -ne "$expect_rc" ]; then
        ok=0
    fi
    if [ "$called" != "$expect_journal" ]; then
        ok=0
    fi
    for needle in "$@"; do
        case "$out" in
            *"$needle"*) ;;
            *) ok=0 ;;
        esac
    done
    if [ "$ok" -eq 1 ]; then
        echo "PASS: $name"
    else
        echo "FAIL: $name (rc=$rc want $expect_rc; journal=$called want $expect_journal)" >&2
        printf '    output: %s\n' "$out" >&2
        echo "    needles: $*" >&2
        failures=$((failures + 1))
    fi
}

run_case "inactive-to-active correct owner" inactive active "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 0 yes \
    "verified:" "0001:0001" "$TEST_OWNER"
run_case "active-to-active correct owner" active active "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 0 yes \
    "verified:" "0001:0001" "$TEST_OWNER"
run_case "inactive-to-inactive deferred" inactive inactive "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 0 no \
    "NOT verified (deferred):"
run_case "active-to-inactive fails" active inactive "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "was_active was active but keyd is now inactive" "roll back"
run_case "inactive-to-failed fails" inactive failed "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "not a deferral" "roll back"
run_case "active-to-failed fails" active failed "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "not a deferral" "roll back"
run_case "active-to-activating fails" active activating "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "not a deferral" "roll back"
run_case "active wrong owner" active active "$TEST_INV" 0 "$JOURNAL_DIR/wrong-owner.txt" 1 yes \
    "expected exactly one" "found 0" "roll back"
run_case "active correct owner but ERROR line" active active "$TEST_INV" 0 "$JOURNAL_DIR/error.txt" 1 yes \
    "error or failed line(s)" "roll back"
run_case "active empty invocation" active active "" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "no current invocation id" "roll back"
run_case "inactive-to-active (null) invocation" inactive active "(null)" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "no current invocation id" "roll back"
run_case "active journalctl failure" active active "$TEST_INV" 1 "$JOURNAL_DIR/correct.txt" 1 yes \
    "journalctl failed" "roll back"
run_case "active correct owner wrong device id" active active "$TEST_INV" 0 "$JOURNAL_DIR/wrong-device.txt" 1 yes \
    "expected exactly one" "found 0" "roll back"
run_case "active two match lines for owner" active active "$TEST_INV" 0 "$JOURNAL_DIR/two-matches.txt" 1 yes \
    "expected exactly one" "found 2" "roll back"
run_case "unexpected was_active" bogus active "$TEST_INV" 0 "$JOURNAL_DIR/correct.txt" 1 no \
    "unexpected was_active"

if [ "$failures" -ne 0 ]; then
    echo "FAIL: $failures check(s) failed" >&2
    exit 1
fi
echo "All keyd update verify scenarios passed."
