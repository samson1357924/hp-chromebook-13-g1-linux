#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/keyd-behavior-test.sh - Behavior-level regression tests for
# keyboard/keyd/cros.conf, run through keyd's daemon-free test-io harness.
#
# The fixtures in tests/keyd/ (default config) and tests/keyd-alt-enabled/
# (enabled-Alt config built in a sandbox below) encode keyd v2.6.0's exact
# event streams (including the Ctrl modifier guard around a transient
# modifier press). They are tied to that keyd version and must be regenerated
# if keyd is re-pinned.
#
# Requires the keyd v2.6.0 test-io binary (CI pins commit
# 7c0aecb8bfd34dc8642bf4eefd2e59c89e61cec3). Without KEYD_TEST_IO the harness
# is looked up as `test-io` in PATH:
#
#   KEYD_TEST_IO=/path/to/test-io bash tests/keyd-behavior-test.sh
#
# Optional v2.5.0 matrix: the fixtures (default and enabled-Alt) were
# verified locally on 2026-12-09 against both v2.6.0 (7c0aecb) and v2.5.0
# (f33dca8) test-io checkouts; CI runs v2.6.0 only. Set KEYD_TEST_IO_V25 to
# a v2.5.0 test-io checkout to run every fixture against both harnesses:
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
ALT_FIXTURE_DIR="$SCRIPT_DIR/keyd-alt-enabled"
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

# Build an enabled-Alt variant of the tracked config in a sandbox: uncomment
# exactly the optional '# [alt:A]' header and '# backspace = delete' lines.
# Every guard fails closed, so a drifted cros.conf can never silently turn
# this suite into a no-op rerun of the default config.
if ! SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/keyd-behavior-test.XXXXXX")"; then
    echo "FAIL: could not create a temporary sandbox with mktemp" >&2
    exit 1
fi
trap 'rm -rf -- "$SANDBOX"' EXIT
ALT_CONFIG="$SANDBOX/cros-alt-enabled.conf"

pre_commented_header_count="$(grep -cE '^[[:space:]]*#[[:space:]]*\[alt:A\][[:space:]]*$' "$CONFIG" || true)"
pre_commented_binding_count="$(grep -cE '^[[:space:]]*#[[:space:]]*backspace[[:space:]]*=[[:space:]]*delete[[:space:]]*$' "$CONFIG" || true)"
if [ "$pre_commented_header_count" != "1" ] || [ "$pre_commented_binding_count" != "1" ]; then
    echo "FAIL: tracked config must contain exactly one commented '# [alt:A]' header and one commented '# backspace = delete' line to build the enabled-Alt config (got header: $pre_commented_header_count, binding: $pre_commented_binding_count)" >&2
    exit 1
fi

if ! sed \
    -e 's/^[[:space:]]*#[[:space:]]*\[alt:A\][[:space:]]*$/[alt:A]/' \
    -e 's/^[[:space:]]*#[[:space:]]*backspace[[:space:]]*=[[:space:]]*delete[[:space:]]*$/backspace = delete/' \
    "$CONFIG" > "$ALT_CONFIG"; then
    echo "FAIL: could not build enabled-Alt config from $CONFIG" >&2
    exit 1
fi

post_commented_header_count="$(grep -cE '^[[:space:]]*#[[:space:]]*\[alt:A\][[:space:]]*$' "$ALT_CONFIG" || true)"
post_commented_binding_count="$(grep -cE '^[[:space:]]*#[[:space:]]*backspace[[:space:]]*=[[:space:]]*delete[[:space:]]*$' "$ALT_CONFIG" || true)"
post_active_header_count="$(grep -cE '^\[alt:A\]' "$ALT_CONFIG" || true)"
post_binding_count="$(grep -cFx -- 'backspace = delete' "$ALT_CONFIG" || true)"
diff_output="$(diff "$CONFIG" "$ALT_CONFIG" || true)"
diff_removed_count="$(printf '%s\n' "$diff_output" | grep -c '^< ' || true)"
diff_added_count="$(printf '%s\n' "$diff_output" | grep -c '^> ' || true)"
if [ "$post_commented_header_count" != "0" ] \
    || [ "$post_commented_binding_count" != "0" ] \
    || [ "$post_active_header_count" != "1" ] \
    || [ "$post_binding_count" != "2" ] \
    || [ "$diff_removed_count" != "2" ] \
    || [ "$diff_added_count" != "2" ]; then
    echo "FAIL: enabled-Alt config does not differ from $CONFIG in exactly the two uncommented lines (commented header: $post_commented_header_count, commented binding: $post_commented_binding_count, active [alt:A]: $post_active_header_count, 'backspace = delete': $post_binding_count, diff removed: $diff_removed_count, diff added: $diff_added_count)" >&2
    exit 1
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
    search-backspace-delete-fast.t
    search-backspace-delete-no-stuck-modifier.t
    search-backspace-delete-search-released-first.t
    search-backspace-delete.t
    super-shortcut.t
    tap-199ms.t
    tap-200ms.t
    tap-capslock.t
    toprow-alone-all.t
    toprow-alone.t
)

# Required-fixture allowlist for the enabled-Alt suite: same protection
# discipline as REQUIRED_FIXTURES above. Keep in sync when adding a fixture.
REQUIRED_ALT_FIXTURES=(
    alt-backspace-delete-alt-released-first.t
    alt-backspace-delete-no-stuck.t
    alt-backspace-delete.t
    alt-shortcut-passthrough.t
    rightalt-backspace-passthrough.t
)

validate_fixtures() {
    # $1=fixture directory $2=required-list name (for messages)
    # $3...=required fixture names. Sets VALIDATED_FIXTURES to the
    # discovered .t paths. All checks fail closed (return 1).
    local fixture_dir="$1" list_name="$2"
    shift 2
    local -a required=("$@")
    local fixture name input_lines expected_lines fixtures_ok=1
    local -a missing=() discovered=() found=() unlisted=() undiscovered=()

    if [ ! -d "$fixture_dir" ]; then
        echo "FAIL: fixture directory missing: $fixture_dir" >&2
        return 1
    fi

    for name in "${required[@]}"; do
        if [ ! -f "$fixture_dir/$name" ]; then
            missing+=("$name")
        fi
    done
    if [ "${#missing[@]}" -ne 0 ]; then
        echo "FAIL: required fixture(s) missing from $fixture_dir:" >&2
        printf '      - %s\n' "${missing[@]}" >&2
        return 1
    fi

    mapfile -t found < <(find "$fixture_dir" -maxdepth 1 -type f -name '*.t' | LC_ALL=C sort)
    if [ "${#found[@]}" -eq 0 ]; then
        echo "FAIL: no .t fixtures found in: $fixture_dir" >&2
        return 1
    fi

    # ... and every discovered fixture must be on the allowlist, otherwise
    # it runs unprotected: deleting it later would still leave the suite
    # green.
    for fixture in "${found[@]}"; do
        discovered+=("${fixture#"$fixture_dir"/}")
    done
    mapfile -t unlisted < <(comm -13 \
        <(printf '%s\n' "${required[@]}" | LC_ALL=C sort) \
        <(printf '%s\n' "${discovered[@]}" | LC_ALL=C sort))
    if [ "${#unlisted[@]}" -ne 0 ]; then
        echo "FAIL: fixture(s) not listed in $list_name (add them to protect coverage):" >&2
        printf '      - %s\n' "${unlisted[@]}" >&2
        return 1
    fi

    # The reverse direction: a required fixture must actually be
    # discovered as a regular file. `[ -f ]` follows symlinks, but
    # `find -type f` does not, so a fixture replaced by a symlink would
    # otherwise stop running silently.
    mapfile -t undiscovered < <(comm -23 \
        <(printf '%s\n' "${required[@]}" | LC_ALL=C sort) \
        <(printf '%s\n' "${discovered[@]}" | LC_ALL=C sort))
    if [ "${#undiscovered[@]}" -ne 0 ]; then
        echo "FAIL: required fixture(s) not discovered as regular files in $fixture_dir (symlink?):" >&2
        printf '      - %s\n' "${undiscovered[@]}" >&2
        return 1
    fi

    # Reject empty or truncated fixtures: test-io would silently pass 0-vs-0.
    for fixture in "${found[@]}"; do
        name="${fixture#"$fixture_dir"/}"
        input_lines="$(awk 'seen { next } /^[[:space:]]*$/ { seen = 1; next } /^[[:space:]]*#/ { next } NF { n++ } END { print n + 0 }' "$fixture")"
        expected_lines="$(awk 'seen { if ($0 !~ /^[[:space:]]*#/ && NF) n++; next } /^[[:space:]]*$/ { seen = 1 } END { print n + 0 }' "$fixture")"
        if [ "$input_lines" -eq 0 ] || [ "$expected_lines" -eq 0 ]; then
            echo "FAIL: fixture $name is empty or truncated (input lines: $input_lines, expected lines: $expected_lines)" >&2
            fixtures_ok=0
        fi
    done
    if [ "$fixtures_ok" -eq 0 ]; then
        echo "FAIL: empty or truncated fixture(s) in: $fixture_dir" >&2
        return 1
    fi

    VALIDATED_FIXTURES=("${found[@]}")
}

VALIDATED_FIXTURES=()
validate_fixtures "$FIXTURE_DIR" "REQUIRED_FIXTURES" "${REQUIRED_FIXTURES[@]}" || exit 1
DEFAULT_FIXTURES=("${VALIDATED_FIXTURES[@]}")
validate_fixtures "$ALT_FIXTURE_DIR" "REQUIRED_ALT_FIXTURES" "${REQUIRED_ALT_FIXTURES[@]}" || exit 1
ALT_FIXTURES=("${VALIDATED_FIXTURES[@]}")

run_fixtures() {
    # $1=harness $2=label for the report (may be empty) $3=config
    # $4...=fixture paths to run against that config
    local harness="$1" label="$2" config="$3"
    shift 3
    local -a fixtures_to_run=("$@")
    local fixture name output pass=0 fail=0
    for fixture in "${fixtures_to_run[@]}"; do
        name="${fixture##*/}"
        if output="$("$harness" "$config" "$fixture" 2>&1)"; then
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
run_fixtures "$KEYD_TEST_IO" "" "$CONFIG" "${DEFAULT_FIXTURES[@]}" || suite_failed=1
run_fixtures "$KEYD_TEST_IO" "enabled-Alt (Left Alt uncommented)" "$ALT_CONFIG" "${ALT_FIXTURES[@]}" || suite_failed=1
run_fixtures "$KEYD_TEST_IO" "enabled-config coexistence" "$ALT_CONFIG" \
    "$FIXTURE_DIR/search-backspace-delete.t" \
    "$FIXTURE_DIR/backspace-alone.t" || suite_failed=1
if [ -n "$KEYD_TEST_IO_V25" ]; then
    echo ""
    echo "Additional harness (KEYD_TEST_IO_V25): $KEYD_TEST_IO_V25"
    echo ""
    run_fixtures "$KEYD_TEST_IO_V25" "v2.5.0" "$CONFIG" "${DEFAULT_FIXTURES[@]}" || suite_failed=1
    run_fixtures "$KEYD_TEST_IO_V25" "v2.5.0 enabled-Alt (Left Alt uncommented)" "$ALT_CONFIG" "${ALT_FIXTURES[@]}" || suite_failed=1
    run_fixtures "$KEYD_TEST_IO_V25" "v2.5.0 enabled-config coexistence" "$ALT_CONFIG" \
        "$FIXTURE_DIR/search-backspace-delete.t" \
        "$FIXTURE_DIR/backspace-alone.t" || suite_failed=1
fi
[ "$suite_failed" -eq 0 ] || exit 1
