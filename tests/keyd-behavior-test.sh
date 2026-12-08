#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/keyd-behavior-test.sh - Behavior-level regression tests for
# keyboard/keyd/cros.conf, run through keyd's daemon-free test-io harness.
#
# The fixtures in tests/keyd/ encode keyd v2.6.0's exact event streams
# (including the Ctrl modifier guard around the transient Meta press). They are
# tied to that keyd version and must be regenerated if keyd is re-pinned.
#
# Requires the keyd v2.6.0 test-io binary (CI pins commit
# 7c0aecb8bfd34dc8642bf4eefd2e59c89e61cec3). Without KEYD_TEST_IO the harness
# is looked up as `test-io` in PATH:
#
#   KEYD_TEST_IO=/path/to/test-io bash tests/keyd-behavior-test.sh

set -euo pipefail

# mapfile needs bash 4.
if ((BASH_VERSINFO[0] < 4)); then
    echo "FAIL: bash >= 4 required" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG="$REPO_ROOT/keyboard/keyd/cros.conf"
FIXTURE_DIR="$SCRIPT_DIR/keyd"
KEYD_TEST_IO="${KEYD_TEST_IO:-test-io}"

case "$KEYD_TEST_IO" in
    */*) ;;
    *)
        if ! resolved="$(command -v -- "$KEYD_TEST_IO")"; then
            echo "FAIL: keyd test-io harness not found in PATH: $KEYD_TEST_IO" >&2
            echo "      Set KEYD_TEST_IO to the v2.6.0 test-io binary." >&2
            exit 1
        fi
        KEYD_TEST_IO="$resolved"
        ;;
esac

if [ ! -e "$KEYD_TEST_IO" ]; then
    echo "FAIL: keyd test-io harness not found: $KEYD_TEST_IO" >&2
    exit 1
fi

if [ ! -f "$KEYD_TEST_IO" ] || [ ! -x "$KEYD_TEST_IO" ]; then
    echo "FAIL: keyd test-io harness is not a regular executable file: $KEYD_TEST_IO" >&2
    exit 1
fi

# Probe the harness once without arguments: it must print its usage line,
# which describes the arguments (the program name comes from argv[0], so do not
# match on it). Otherwise it is just some executable that exits 0.
usage_output="$("$KEYD_TEST_IO" 2>&1 || true)"
case "$usage_output" in
    *"<test config>"*) ;;
    *)
        echo "FAIL: $KEYD_TEST_IO does not look like keyd's test-io harness:" >&2
        printf '      %s\n' "$usage_output" >&2
        exit 1
        ;;
esac

if [ ! -d "$FIXTURE_DIR" ]; then
    echo "FAIL: fixture directory missing: $FIXTURE_DIR" >&2
    exit 1
fi

mapfile -t fixtures < <(find "$FIXTURE_DIR" -maxdepth 1 -type f -name '*.t' | LC_ALL=C sort)
if [ "${#fixtures[@]}" -eq 0 ]; then
    echo "FAIL: no .t fixtures found in: $FIXTURE_DIR" >&2
    exit 1
fi

# Reject empty or truncated fixtures: test-io would silently pass 0-vs-0.
fixtures_ok=1
for fixture in "${fixtures[@]}"; do
    name="${fixture#"$FIXTURE_DIR"/}"
    input_lines="$(awk 'seen { next } /^[[:space:]]*$/ { seen = 1; next } /^[[:space:]]*#/ { next } NF { n++ } END { print n + 0 }' "$fixture")"
    expected_lines="$(awk 'seen { if ($0 !~ /^[[:space:]]*#/ && NF) n++; next } /^[[:space:]]*$/ { seen = 1 } END { print n + 0 }' "$fixture")"
    if [ "$input_lines" -eq 0 ] || [ "$expected_lines" -eq 0 ]; then
        echo "FAIL: fixture $name is empty or truncated (input lines: $input_lines, expected lines: $expected_lines)" >&2
        fixtures_ok=0
    fi
done
if [ "$fixtures_ok" -eq 0 ]; then
    echo "FAIL: empty or truncated fixture(s) in: $FIXTURE_DIR" >&2
    exit 1
fi

PASS=0
FAIL=0
TOTAL=0

for fixture in "${fixtures[@]}"; do
    name="${fixture#"$FIXTURE_DIR"/}"
    TOTAL=$((TOTAL + 1))
    if output="$("$KEYD_TEST_IO" "$CONFIG" "$fixture" 2>&1)"; then
        echo "PASS: $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $name"
        printf '%s\n' "$output"
        FAIL=$((FAIL + 1))
    fi
done

if [ "$TOTAL" -eq 0 ]; then
    echo "FAIL: no .t fixtures were run from: $FIXTURE_DIR" >&2
    exit 1
fi

echo ""
echo "keyd behavior tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
