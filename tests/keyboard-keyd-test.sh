#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/keyboard-keyd-test.sh - Hermetic static regression test for the keyd
# config in keyboard/keyd/cros.conf.
#
# Only checked-in config files are read: no keyd daemon, no /etc and no installs
# are involved. The test is section-aware, so a mapping moved into the wrong
# section cannot accidentally satisfy an assertion.
#
#   bash tests/keyboard-keyd-test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG="$REPO_ROOT/keyboard/keyd/cros.conf"
HWDB="$REPO_ROOT/keyboard/90-chromebook-keyboard.hwdb"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/keyboard-keyd-test.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

PASS=0
FAIL=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

assert_eq() {
    # $1=expected $2=actual $3=message
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_absent() {
    # $1=needle $2=file $3=message; case-insensitive literal match
    if grep -qiF -- "$1" "$2"; then
        fail "$3 (unexpected: $1)"
    else
        ok
    fi
}

if [ ! -f "$CONFIG" ]; then
    fail "missing config file: $CONFIG"
    echo ""
    echo "keyboard keyd tests: $PASS passed, $FAIL failed"
    exit 1
fi

section_lines() {
    # $1=section name (e.g. [main]) $2=file; print non-comment, non-blank
    # lines belonging to that section only.
    awk -v want="$1" '
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line ~ /^\[/) {
                in_section = (line == want)
                next
            }
            if (in_section && line != "" && line !~ /^#/) print line
        }
    ' "$2"
}

section_lines '[ids]' "$CONFIG" > "$SANDBOX/ids.conf"
section_lines '[main]' "$CONFIG" > "$SANDBOX/main.conf"
section_lines '[meta:M]' "$CONFIG" > "$SANDBOX/meta.conf"
section_lines '[global]' "$CONFIG" > "$SANDBOX/global.conf"

# ---------------------------------------------------------------------------
# 1. [ids] must be scoped to the internal Chell AT keyboard only
# ---------------------------------------------------------------------------
assert_eq "1" "$(wc -l < "$SANDBOX/ids.conf")" "[ids] must contain exactly one device id"
assert_eq "k:0001:0001" "$(cat "$SANDBOX/ids.conf")" "[ids] must be scoped to k:0001:0001"
if grep -qF -- '*' "$SANDBOX/ids.conf"; then
    fail "[ids] must not contain a wildcard"
else
    ok
fi
if grep -qvFx -- 'k:0001:0001' "$SANDBOX/ids.conf"; then
    fail "[ids] must not contain any other device id"
else
    ok
fi

# ---------------------------------------------------------------------------
# 2. [main]: Search uses overload and top-row media keys keep identity
# ---------------------------------------------------------------------------
assert_eq "1" "$(grep -c '^leftmeta[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] must define leftmeta exactly once"
assert_eq "leftmeta = overload(meta, capslock)" "$(grep '^leftmeta[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] leftmeta must use exactly overload(meta, capslock)"
if grep -qE 'overloadt2\(' "$SANDBOX/main.conf"; then
    fail "[main] must not use overloadt2(...) for Search"
else
    ok
fi
if grep -qE 'overloadt\(' "$SANDBOX/main.conf"; then
    fail "[main] must not use overloadt(...) for Search"
else
    ok
fi

for key in back forward refresh f11 scale brightnessdown brightnessup mute volumedown volumeup; do
    assert_eq "1" "$(grep -cFx -- "$key = $key" "$SANDBOX/main.conf" || true)" "[main] must preserve identity mapping: $key = $key"
done
assert_eq "11" "$(grep -c '=' "$SANDBOX/main.conf" || true)" "[main] must contain exactly 11 mappings"
assert_eq "0" "$(grep -vcE '^[A-Za-z0-9_]+[[:space:]]*=' "$SANDBOX/main.conf" || true)" "[main] must contain only key = value bindings"

# ---------------------------------------------------------------------------
# 3. [meta:M]: exactly the ten Search+top-row F1-F10 mappings
# ---------------------------------------------------------------------------
top_row_keys=(back forward refresh f11 scale brightnessdown brightnessup mute volumedown volumeup)
function_keys=(f1 f2 f3 f4 f5 f6 f7 f8 f9 f10)

assert_eq "10" "$(grep -c '=' "$SANDBOX/meta.conf" || true)" "[meta:M] must contain exactly ten mappings"
for i in "${!top_row_keys[@]}"; do
    assert_eq "1" "$(grep -cFx -- "${top_row_keys[$i]} = ${function_keys[$i]}" "$SANDBOX/meta.conf" || true)" "[meta:M] must map ${top_row_keys[$i]} = ${function_keys[$i]}"
done
assert_eq "1" "$(grep -cE '^[[:space:]]+KEYBOARD_KEY_91=f11[[:space:]]*$' "$HWDB" || true)" "hwdb must map 0x91 to f11 (f11 = f4 depends on it)"

# ---------------------------------------------------------------------------
# 4. [global]: Search tap timeout used by overload()
# ---------------------------------------------------------------------------
assert_eq "1" "$(grep -cE '^[[:space:]]*\[global\][[:space:]]*$' "$CONFIG" || true)" "config must contain exactly one [global] section"
assert_eq "1" "$(wc -l < "$SANDBOX/global.conf")" "[global] must contain exactly one line"
assert_eq "overload_tap_timeout = 200" "$(cat "$SANDBOX/global.conf")" "[global] must set overload_tap_timeout = 200"

# ---------------------------------------------------------------------------
# 5. No legacy device references
# ---------------------------------------------------------------------------
assert_absent "Dratini" "$CONFIG" "config must not reference Dratini"
assert_absent "C640" "$CONFIG" "config must not reference C640"
assert_absent "c640" "$CONFIG" "config must not reference c640"

echo ""
echo "keyboard keyd tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
