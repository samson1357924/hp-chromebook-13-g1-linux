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
#
# Optional v2.5.0 matrix: the same fixtures also pass on keyd v2.5.0, the
# version shipped by Ubuntu 26.04. Set KEYD_TEST_IO_V25 to a v2.5.0 test-io
# checkout to run every fixture against both harnesses (CI does not do this):
#
#   KEYD_TEST_IO=/path/to/v2.6.0/test-io \
#   KEYD_TEST_IO_V25=/path/to/v2.5.0/test-io bash tests/keyd-behavior-test.sh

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
KEYD_TEST_IO_V25="${KEYD_TEST_IO_V25:-}"

resolve_test_io() {
    # $1=variable name (for messages) $2=path or command name; prints the path.
    local name="$1" harness="$2" resolved usage_output
    case "$harness" in
        */*) ;;
        *)
            if ! resolved="$(command -v -- "$harness")"; then
                echo "FAIL: keyd test-io harness not found in PATH: $harness ($name)" >&2
                return 1
            fi
            harness="$resolved"
            ;;
    esac

    if [ ! -e "$harness" ]; then
        echo "FAIL: keyd test-io harness not found: $harness ($name)" >&2
        return 1
    fi

    if [ ! -f "$harness" ] || [ ! -x "$harness" ]; then
        echo "FAIL: keyd test-io harness is not a regular executable file: $harness ($name)" >&2
        return 1
    fi

    # Probe the harness once without arguments: it must print its usage line,
    # which describes the arguments (the program name comes from argv[0], so do
    # not match on it). Otherwise it is just some executable that exits 0.
    usage_output="$("$harness" 2>&1 || true)"
    case "$usage_output" in
        *"<test config>"*) ;;
        *)
            echo "FAIL: $harness does not look like keyd's test-io harness ($name):" >&2
            printf '      %s\n' "$usage_output" >&2
            return 1
            ;;
    esac

    printf '%s\n' "$harness"
}

KEYD_TEST_IO="$(resolve_test_io KEYD_TEST_IO "$KEYD_TEST_IO")" || exit 1
if [ -n "$KEYD_TEST_IO_V25" ]; then
    KEYD_TEST_IO_V25="$(resolve_test_io KEYD_TEST_IO_V25 "$KEYD_TEST_IO_V25")" || exit 1
fi

if [ ! -d "$FIXTURE_DIR" ]; then
    echo "FAIL: fixture directory missing: $FIXTURE_DIR" >&2
    exit 1
fi

# Required-fixture allowlist: deleting one regression fixture must not silently
# shrink the suite. Keep this list in sync when adding a fixture.
REQUIRED_FIXTURES=(
    all-fkeys.t
    alt-backspace-passthrough.t
    backspace-alone.t
    chord-search-released-first.t
    chord-toprow-released-first.t
    f11-alone.t
    fast-chord-all-fkeys.t
    hold-chord-search-released-first.t
    hold-meta.t
    no-stuck-modifier.t
    search-backspace-delete.t
    super-shortcut.t
    tap-199ms.t
    tap-200ms.t
    tap-capslock.t
    toprow-alone-all.t
    toprow-alone.t
)

missing_fixtures=()
for name in "${REQUIRED_FIXTURES[@]}"; do
    if [ ! -f "$FIXTURE_DIR/$name" ]; then
        missing_fixtures+=("$name")
    fi
done
if [ "${#missing_fixtures[@]}" -ne 0 ]; then
    echo "FAIL: required fixture(s) missing from $FIXTURE_DIR:" >&2
    printf '      - %s\n' "${missing_fixtures[@]}" >&2
    exit 1
fi

mapfile -t fixtures < <(find "$FIXTURE_DIR" -maxdepth 1 -type f -name '*.t' | LC_ALL=C sort)
if [ "${#fixtures[@]}" -eq 0 ]; then
    echo "FAIL: no .t fixtures found in: $FIXTURE_DIR" >&2
    exit 1
fi

# ... and every discovered fixture must be on the allowlist, otherwise it runs
# unprotected: deleting it later would still leave the suite green.
discovered_fixtures=()
for fixture in "${fixtures[@]}"; do
    discovered_fixtures+=("${fixture#"$FIXTURE_DIR"/}")
done
mapfile -t unlisted_fixtures < <(comm -13 \
    <(printf '%s\n' "${REQUIRED_FIXTURES[@]}" | LC_ALL=C sort) \
    <(printf '%s\n' "${discovered_fixtures[@]}" | LC_ALL=C sort))
if [ "${#unlisted_fixtures[@]}" -ne 0 ]; then
    echo "FAIL: fixture(s) not listed in REQUIRED_FIXTURES (add them to protect coverage):" >&2
    printf '      - %s\n' "${unlisted_fixtures[@]}" >&2
    exit 1
fi

# The reverse direction: a required fixture must actually be discovered as a
# regular file. `[ -f ]` follows symlinks, but `find -type f` does not, so a
# fixture replaced by a symlink would otherwise stop running silently.
mapfile -t undiscovered_fixtures < <(comm -23 \
    <(printf '%s\n' "${REQUIRED_FIXTURES[@]}" | LC_ALL=C sort) \
    <(printf '%s\n' "${discovered_fixtures[@]}" | LC_ALL=C sort))
if [ "${#undiscovered_fixtures[@]}" -ne 0 ]; then
    echo "FAIL: required fixture(s) not discovered as regular files in $FIXTURE_DIR (symlink?):" >&2
    printf '      - %s\n' "${undiscovered_fixtures[@]}" >&2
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

run_fixtures() {
    # $1=harness $2=label for the report (may be empty)
    local harness="$1" label="$2"
    local fixture name output pass=0 fail=0
    for fixture in "${fixtures[@]}"; do
        name="${fixture#"$FIXTURE_DIR"/}"
        if output="$("$harness" "$CONFIG" "$fixture" 2>&1)"; then
            echo "PASS:${label:+ $label} $name"
            pass=$((pass + 1))
        else
            echo "FAIL:${label:+ $label} $name"
            printf '%s\n' "$output"
            fail=$((fail + 1))
        fi
    done
    echo ""
    echo "keyd behavior tests${label:+ ($label)}: $pass passed, $fail failed"
    [ "$fail" -eq 0 ]
}

suite_failed=0
run_fixtures "$KEYD_TEST_IO" "" || suite_failed=1
if [ -n "$KEYD_TEST_IO_V25" ]; then
    echo ""
    echo "Additional harness (KEYD_TEST_IO_V25): $KEYD_TEST_IO_V25"
    echo ""
    run_fixtures "$KEYD_TEST_IO_V25" "v2.5.0" || suite_failed=1
fi
[ "$suite_failed" -eq 0 ] || exit 1
