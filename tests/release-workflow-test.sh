#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/release-workflow-test.sh - Structural and executed-block tests for
# the source-only release workflow in .github/workflows/release-packages.yml.
#
# The "Create source tarball" (build-source) and "Determine Release Tag",
# "Verify release tag and artifact provenance", "Generate SHA256SUMS",
# "Verify existing release assets match local files" and "Verify
# published release assets match local files" (publish-release) run
# blocks are extracted from the workflow by step
# name, dedented, and executed in subshells against a throwaway git
# fixture repository with the workflow env vars (REF_TYPE, REF_NAME,
# INPUT_TAG, COMMIT_SHA, EVENT_NAME, INPUT_PUBLISH, TAG,
# EXPECTED_COMMIT, REQUIRE_BOTH_ASSETS, GH_TOKEN, GITHUB_REPOSITORY)
# exported per case. The verify and pre/postcheck steps
# run against a fake `gh` shim on PATH driven by per-case state files;
# the pre/postcheck fixtures exercise the releases/tags lookup, releases
# list, release-assets list and asset-download endpoints (API asset
# digest where present and well-formed, otherwise download-and-hash, plus
# label/state/duplicate guards). The Generate SHA256SUMS block also runs
# once per pre/postcheck case to produce the local tarball/SHA256SUMS pair
# those cases verify.
#
# The pre-upload and post-upload verification run blocks are required to
# be identical after extraction normalization (CR stripped, whitespace-only
# lines normalized); a structural parity assert fails on any drift. Only
# the REQUIRE_BOTH_ASSETS env value differs, selecting the pre policy
# (absent expected assets are allowed because publish will upload them,
# and a draft release found via the releases list is accepted) vs the post
# policy (both assets must be present after publish, and a release still
# in draft state is rejected).
# No network, no GitHub API and no real checkout are involved:
# jq must be on PATH (the workflow Verify/Generate/pre/postcheck steps
# use jq; GitHub ubuntu-latest runners ship it).
#
#   bash tests/release-workflow-test.sh
#
# Covered contract: the publish-job gate, tag-input conflict rejection,
# dispatch+publish tag naming short-SHA fallback and ignored-tag
# warnings, the allowlist + `git check-ref-format` validation in both
# jobs (including newline injection into GITHUB_OUTPUT), the explicit
# COMMIT_SHA archive provenance check, tarball exclusions, archive
# determinism for a fixed commit, publish-job concurrency/timeouts, the
# release tag/artifact provenance verification step (existing, annotated
# and newly created tags, sole-asset and embedded-commit checks), and
# exact-payload SHA256SUMS generation / publish file list, and the
# shared pre/post-upload asset-verification body (policy-switched by
# REQUIRE_BOTH_ASSETS; the post-check requires both assets after
# publish, rejects a release still in draft state, and fails closed
# when either asset is absent, divergent or unverifiable; the
# pre-check accepts a draft release and reports absent assets as
# pending upload).

set -euo pipefail

# Arrays/mapfile-style constructs need bash 4 (same guard as
# tests/keyd-update-verify-test.sh).
if ((BASH_VERSINFO[0] < 4)); then
    echo "FAIL: bash >= 4 required" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKFLOW="$REPO_ROOT/.github/workflows/release-packages.yml"
TARBALL_PREFIX="hp-chromebook-13-g1-linux"

if ! SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/release-workflow-test.XXXXXX")"; then
    echo "FAIL: mktemp -d failed" >&2
    exit 1
fi
trap 'rm -rf -- "${SANDBOX}"' EXIT

# Hermeticity: drop any caller git environment before the first git
# use so fixtures and executed blocks cannot be redirected (e.g. by a
# GIT_DIR exported by CI or a developer shell) outside the sandbox.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
    GIT_COMMON_DIR GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM \
    GIT_NAMESPACE GIT_PREFIX

# Absolute bash path, captured before any test restricts PATH (the
# git-absent cases run the extracted blocks with an empty PATH farm).
BASH_BIN="$(command -v bash)"

if ! command -v jq > /dev/null 2>&1; then
    echo "FAIL: jq is required to run tests/release-workflow-test.sh (the workflow Verify step uses jq; GitHub ubuntu-latest runners ship it)" >&2
    exit 1
fi

FARM_DIR="$SANDBOX/empty-path-bin"
mkdir -p "$FARM_DIR"

BUILD_BLOCK="$SANDBOX/build-block.sh"
DET_BLOCK="$SANDBOX/determine-block.sh"
VERIFY_BLOCK="$SANDBOX/verify-block.sh"
GEN_BLOCK="$SANDBOX/generate-block.sh"
PRE_BLOCK="$SANDBOX/precheck-block.sh"
POST_BLOCK="$SANDBOX/postcheck-block.sh"
BUILD_LOG="$SANDBOX/build-block.log"
DET_LOG="$SANDBOX/determine-block.log"
VERIFY_LOG="$SANDBOX/verify-block.log"
GEN_LOG="$SANDBOX/generate-block.log"
PRE_LOG="$SANDBOX/precheck-block.log"
POST_LOG="$SANDBOX/postcheck-block.log"
DET_OUTPUT_FILE="$SANDBOX/determine-output.txt"
FAKE_BIN="$SANDBOX/fake-bin"
FAKE_GH="$FAKE_BIN/gh"
FIXTURE="$SANDBOX/fixture"
FIXTURE_DET="$SANDBOX/fixture-determinism"
FIXTURE_HEAD="$SANDBOX/fixture-head-mismatch"

BUILD_RC=0
BUILD_OUT_TEXT=""
DET_RC=0
DET_OUT_TEXT=""
DET_OUTPUT_TEXT=""
VERIFY_RC=0
GEN_RC=0
PRE_RC=0
PRE_OUT_TEXT=""
POST_RC=0
POST_OUT_TEXT=""
PRE_LOCAL_TAR_SHA=""
PRE_LOCAL_SUMS_SHA=""
PRE_TAR_SIZE=""
PRE_LOCAL_SUMS_SIZE=""
PRE_OTHER_TAR_SHA=""
PRE_OTHER_TAR_SIZE=""
PRE_OTHER_SUMS_SHA=""
CASE_DIR=""
STATE_DIR=""
HEAD_SHA=""
SHORT_SHA=""

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
}

fail() {
    echo "FAIL: $1" >&2
    FAIL=$((FAIL + 1))
}

assert_eq() {
    # $1=expected $2=actual $3=message
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

# String-haystack helpers use a herestring (`<<<"$haystack"`), not a
# `printf ... | grep -q` pipe: under `set -o pipefail` grep's early exit
# on a match would SIGPIPE the writer (rc 141) and flake the verdict.
# The herestring has no writer process. It adds a trailing newline as
# the line terminator, which does not affect line matching: a needle
# is absent from an empty haystack (rc 1) and an anchored pattern
# requiring content does not match an empty haystack. Positive helpers
# pass iff grep rc == 0; negative helpers pass iff grep rc == 1 (rc 2,
# e.g. a bad pattern, is a failure for both).
assert_contains() {
    # $1=needle $2=haystack $3=message
    local grep_rc=0
    grep -qF -- "$1" <<< "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        ok
    elif [ "$grep_rc" -eq 1 ]; then
        fail "$3 (missing: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc)"
    fi
}

assert_not_contains() {
    # $1=needle $2=haystack $3=message
    local grep_rc=0
    grep -qF -- "$1" <<< "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 1 ]; then
        ok
    elif [ "$grep_rc" -eq 0 ]; then
        fail "$3 (unexpected: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc)"
    fi
}

assert_contains_re() {
    # $1=pattern (ERE, case-insensitive) $2=haystack $3=message
    local grep_rc=0
    grep -qiE -- "$1" <<< "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        ok
    elif [ "$grep_rc" -eq 1 ]; then
        fail "$3 (missing pattern: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc)"
    fi
}

assert_matches() {
    # $1=pattern (ERE, case-sensitive) $2=haystack $3=message
    local grep_rc=0
    grep -qE -- "$1" <<< "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        ok
    elif [ "$grep_rc" -eq 1 ]; then
        fail "$3 (no match for pattern: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc)"
    fi
}

assert_not_matches() {
    # $1=pattern (ERE, case-sensitive) $2=haystack $3=message
    local grep_rc=0
    grep -qE -- "$1" <<< "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 1 ]; then
        ok
    elif [ "$grep_rc" -eq 0 ]; then
        fail "$3 (unexpected match for pattern: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc)"
    fi
}

assert_contains_line() {
    # $1=exact line (fixed string) $2=haystack $3=message
    local grep_rc=0
    grep -Fxq -- "$1" <<< "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        ok
    elif [ "$grep_rc" -eq 1 ]; then
        fail "$3 (missing exact line: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc)"
    fi
}

# File grep helpers distinguish grep rc=1 (no match) from rc>=2
# (error, e.g. a missing file): an error is a failure, never a pass
# (same pattern as tests/rollback-test.sh assert_no_match_in_files).
assert_file_contains() {
    # $1=needle $2=file $3=message
    local grep_rc=0
    grep -qF -- "$1" "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        ok
    elif [ "$grep_rc" -eq 1 ]; then
        fail "$3 (missing in $2: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc on $2)"
    fi
}

assert_file_not_contains() {
    # $1=needle $2=file $3=message
    local grep_rc=0
    grep -qF -- "$1" "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 1 ]; then
        ok
    elif [ "$grep_rc" -eq 0 ]; then
        fail "$3 (unexpected in $2: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc on $2)"
    fi
}

assert_file_matches() {
    # $1=pattern (ERE) $2=file $3=message
    local grep_rc=0
    grep -qE -- "$1" "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 0 ]; then
        ok
    elif [ "$grep_rc" -eq 1 ]; then
        fail "$3 (no match in $2: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc on $2)"
    fi
}

assert_file_not_matches() {
    # $1=pattern (ERE) $2=file $3=message
    local grep_rc=0
    grep -qE -- "$1" "$2" 2> /dev/null || grep_rc=$?
    if [ "$grep_rc" -eq 1 ]; then
        ok
    elif [ "$grep_rc" -eq 0 ]; then
        fail "$3 (unexpected match in $2: '$1')"
    else
        fail "$3 (grep failed rc=$grep_rc on $2)"
    fi
}

assert_file_empty() {
    # $1=file $2=message
    if [ ! -f "$1" ]; then
        fail "$2 (missing file: $1)"
    elif [ ! -s "$1" ]; then
        ok
    else
        fail "$2 (file not empty: $1)"
    fi
}

assert_tarball_exists() {
    # $1=fixture dir $2=tarball file name $3=message
    if [ -f "$1/dist/$2" ]; then
        ok
    else
        fail "$3 (missing tarball: dist/$2)"
    fi
}

assert_tarball_absent() {
    # $1=fixture dir $2=tarball file name $3=message
    if [ -e "$1/dist/$2" ]; then
        fail "$3 (unexpected tarball: dist/$2)"
    else
        ok
    fi
}

assert_no_tarball() {
    # $1=fixture dir $2=message
    local found=""
    if [ -d "$1/dist" ]; then
        found="$(find "$1/dist" -maxdepth 1 -type f -name '*.tar.gz' -print -quit)"
    fi
    if [ -z "$found" ]; then
        ok
    else
        fail "$2 (unexpected tarball: $found)"
    fi
}

# awk_here <awk-program> <text>
# Feeds <text> to awk through a herestring instead of a
# `printf ... | awk` pipe. Under `set -o pipefail`, an awk program that
# exits early (e.g. after finding a section marker) closes the pipe while
# printf may still be writing: once the text approaches the 64 KiB pipe
# capacity printf dies with SIGPIPE (rc 141) or, when SIGPIPE is inherited
# ignored (CI), reports "printf: Broken pipe" and exits 1 -- a timing and
# buffering dependent flake (#78). A herestring has no writer pipeline
# (bash feeds it itself: an anonymous pipe below the pipe capacity, a
# temp file above it) and awk's exit status is the command status, so
# `set -e` still fails on a real awk error.
awk_here() {
    local program="$1" text="$2"
    awk "$program" <<< "$text"
}

# Regression (#78): an early-exiting awk program over a >64 KiB text.
# The old `printf ... | awk` feed fails deterministically here (rc 141,
# or rc 1 with "printf: Broken pipe" when SIGPIPE is inherited ignored);
# the herestring feed passes.
awk_regression_text="$(awk 'BEGIN { for (i = 1; i <= 60000; i++) print "regression line " i }')"
awk_regression_err="$SANDBOX/awk-here-regression.err"
awk_regression_rc=0
awk_regression_out="$(awk_here 'NR == 1 { print; exit }' "$awk_regression_text" 2> "$awk_regression_err")" || awk_regression_rc=$?
assert_eq "0" "$awk_regression_rc" "#78 early-exit awk on >64 KiB herestring exits 0"
assert_eq "regression line 1" "$awk_regression_out" "#78 early-exit awk still prints its first line"
assert_file_empty "$awk_regression_err" "#78 early-exit awk writes no broken-pipe error"

# extract_run_block <step-name> <out-file>
# Extracts the `run: |` block of the step named <step-name> from the
# workflow with awk: find `- name: <step>`, then the following
# `run: |` line, capture lines until dedent to (or past) the run
# line's indent, and strip the block indent computed from the first
# non-blank captured line.
extract_run_block() {
    local step_name="$1" out_file="$2"
    awk -v step="$step_name" '
        function leading_spaces(s,    c) {
            c = 0
            while (substr(s, c + 1, 1) == " ") {
                c++
            }
            return c
        }
        function flush_block(    i, line, strip) {
            for (i = 1; i <= n; i++) {
                line = buffered[i]
                if (line ~ /^[[:space:]]*$/) {
                    print ""
                    continue
                }
                strip = leading_spaces(line)
                if (block_indent >= 0 && strip > block_indent) {
                    strip = block_indent
                }
                print substr(line, strip + 1)
            }
        }
        BEGIN {
            found = 0
            in_block = 0
            run_indent = -1
            block_indent = -1
            n = 0
        }
        { sub(/\r$/, "") }
        !found {
            if (index($0, "- name: " step)) {
                found = 1
            }
            next
        }
        !in_block {
            if ($0 ~ /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/) {
                in_block = 1
                run_indent = leading_spaces($0)
            }
            next
        }
        {
            if ($0 ~ /[^[:space:]]/) {
                indent = leading_spaces($0)
                if (indent <= run_indent) {
                    flush_block()
                    in_block = 0
                    exit
                }
                if (block_indent < 0) {
                    block_indent = indent
                }
            }
            n++
            buffered[n] = $0
        }
        END {
            if (in_block) {
                flush_block()
            }
        }
    ' "$WORKFLOW" > "$out_file"
}

# extract_full_step_section <step-name>
# Prints the whole step block (from `- name: <step>` up to the next
# step-level `- name:` or EOF), so step-level keys such as `if:` and
# `continue-on-error:` are inspected even if they appear after the run
# body.
extract_full_step_section() {
    local step_name="$1"
    awk -v step="$step_name" '
        { sub(/\r$/, "") }
        !in_step {
            if (index($0, "- name: " step)) {
                in_step = 1
                print
            }
            next
        }
        /^[[:space:]]*- name:/ { exit }
        { print }
    ' "$WORKFLOW"
}

# make_fixture <dir>
# Creates a fresh git repository in <dir> with two tracked files
# (README.md, hello.sh) committed with fixed author/committer dates,
# plus untracked junk (.env, site/x, untracked.txt) that must never
# leak into a release tarball.
make_fixture() {
    local dir="$1"
    mkdir -p "$dir/site"
    git -C "$dir" init -q
    git -C "$dir" config user.name "Release Workflow Test"
    git -C "$dir" config user.email "release-workflow-test@example.invalid"
    printf '%s\n' "# Fixture" "" "Deterministic fixture content." > "$dir/README.md"
    printf '%s\n' '#!/bin/sh' 'echo fixture' > "$dir/hello.sh"
    chmod +x "$dir/hello.sh"
    git -C "$dir" add README.md hello.sh
    GIT_AUTHOR_DATE="2020-01-01T00:00:00+00:00" \
        GIT_COMMITTER_DATE="2020-01-01T00:00:00+00:00" \
        git -C "$dir" -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m "fixture commit"
    printf '%s\n' "SECRET=do-not-ship" > "$dir/.env"
    printf '%s\n' "site content" > "$dir/site/x"
    printf '%s\n' "untracked" > "$dir/untracked.txt"
}

# run_build_block <fixture> <REF_TYPE> <REF_NAME> <INPUT_TAG>
#                 <COMMIT_SHA> <EVENT_NAME> <INPUT_PUBLISH>
# Runs the extracted build block in the fixture dir with every env
# var exported explicitly (empty where a case does not set it), so
# `set -u` inside the block cannot leak host values. Results land in
# BUILD_RC / BUILD_OUT_TEXT.
run_build_block() {
    local fixture="$1" ref_type="$2" ref_name="$3" input_tag="$4"
    local commit_sha="$5" event_name="$6" input_publish="$7"
    rm -rf -- "$fixture/dist"
    BUILD_RC=0
    (
        cd "$fixture" || exit 99
        export REF_TYPE="$ref_type" REF_NAME="$ref_name" INPUT_TAG="$input_tag"
        export COMMIT_SHA="$commit_sha" EVENT_NAME="$event_name" INPUT_PUBLISH="$input_publish"
        bash "$BUILD_BLOCK" > "$BUILD_LOG" 2>&1
    ) || BUILD_RC=$?
    BUILD_OUT_TEXT="$(cat "$BUILD_LOG")"
}

# run_determine_block <REF_TYPE> <REF_NAME> <INPUT_TAG>
# Runs the extracted determine block in the fixture dir with a fresh
# empty GITHUB_OUTPUT file. Only the three env vars the real
# "Determine Release Tag" step declares are exported (plus
# GITHUB_OUTPUT); EVENT_NAME/INPUT_PUBLISH/COMMIT_SHA are explicitly
# unset so a stray host value cannot leak in. Results land in
# DET_RC / DET_OUT_TEXT / DET_OUTPUT_TEXT.
run_determine_block() {
    local ref_type="$1" ref_name="$2" input_tag="$3"
    : > "$DET_OUTPUT_FILE"
    DET_RC=0
    (
        cd "$FIXTURE" || exit 99
        unset EVENT_NAME INPUT_PUBLISH COMMIT_SHA
        export REF_TYPE="$ref_type" REF_NAME="$ref_name" INPUT_TAG="$input_tag"
        export GITHUB_OUTPUT="$DET_OUTPUT_FILE"
        bash "$DET_BLOCK" > "$DET_LOG" 2>&1
    ) || DET_RC=$?
    DET_OUT_TEXT="$(cat "$DET_LOG")"
    DET_OUTPUT_TEXT="$(cat "$DET_OUTPUT_FILE")"
}

# run_build_block_unset <fixture>
# Runs the build block with all six workflow env vars unset (not
# merely empty), exercising the `${VAR:-}` fallbacks under `set -u`.
run_build_block_unset() {
    local fixture="$1"
    rm -rf -- "$fixture/dist"
    BUILD_RC=0
    (
        cd "$fixture" || exit 99
        unset REF_TYPE REF_NAME INPUT_TAG COMMIT_SHA EVENT_NAME INPUT_PUBLISH
        bash "$BUILD_BLOCK" > "$BUILD_LOG" 2>&1
    ) || BUILD_RC=$?
    BUILD_OUT_TEXT="$(cat "$BUILD_LOG")"
}

# run_determine_block_unset
# Runs the determine block with REF_TYPE/REF_NAME/INPUT_TAG unset.
run_determine_block_unset() {
    : > "$DET_OUTPUT_FILE"
    DET_RC=0
    (
        cd "$FIXTURE" || exit 99
        unset REF_TYPE REF_NAME INPUT_TAG EVENT_NAME INPUT_PUBLISH COMMIT_SHA
        export GITHUB_OUTPUT="$DET_OUTPUT_FILE"
        bash "$DET_BLOCK" > "$DET_LOG" 2>&1
    ) || DET_RC=$?
    DET_OUT_TEXT="$(cat "$DET_LOG")"
    DET_OUTPUT_TEXT="$(cat "$DET_OUTPUT_FILE")"
}

# run_build_block_no_git <fixture>
# Runs the build block with PATH pointing at an empty farm dir (no
# git executable) via the absolute bash path captured at startup.
run_build_block_no_git() {
    local fixture="$1"
    rm -rf -- "$fixture/dist"
    BUILD_RC=0
    (
        cd "$fixture" || exit 99
        export REF_TYPE="tag" REF_NAME="v1.2.3" INPUT_TAG=""
        export COMMIT_SHA="$HEAD_SHA" EVENT_NAME="push" INPUT_PUBLISH=""
        export PATH="$FARM_DIR"
        "$BASH_BIN" "$BUILD_BLOCK" > "$BUILD_LOG" 2>&1
    ) || BUILD_RC=$?
    BUILD_OUT_TEXT="$(cat "$BUILD_LOG")"
}

# run_determine_block_no_git
# Runs the determine block on a valid tag with no git on PATH.
run_determine_block_no_git() {
    : > "$DET_OUTPUT_FILE"
    DET_RC=0
    (
        cd "$FIXTURE" || exit 99
        unset EVENT_NAME INPUT_PUBLISH COMMIT_SHA
        export REF_TYPE="tag" REF_NAME="v1.2.3" INPUT_TAG=""
        export GITHUB_OUTPUT="$DET_OUTPUT_FILE"
        export PATH="$FARM_DIR"
        "$BASH_BIN" "$DET_BLOCK" > "$DET_LOG" 2>&1
    ) || DET_RC=$?
    DET_OUT_TEXT="$(cat "$DET_LOG")"
    DET_OUTPUT_TEXT="$(cat "$DET_OUTPUT_FILE")"
}

# setup_case_dir <name>
# Creates a fresh per-case directory (with an empty release-assets/
# and a fake-gh state dir holding an empty calls.log) for the verify
# and generate cases. Results are picked up via CASE_DIR / STATE_DIR.
setup_case_dir() {
    local name="$1"
    # Conservative allowlist for the case name: a leading alphanumeric
    # followed by alphanumerics, dot, underscore or hyphen only. This
    # rejects '', '.', '..', absolute paths and any path separator or
    # traversal segment before CASE_DIR is built; the sandbox-prefix
    # check below remains as defense in depth.
    case "$name" in
        "" | *[!A-Za-z0-9._-]* | [!A-Za-z0-9]*)
            echo "FAIL: setup_case_dir refuses unsafe case name (allowed: [A-Za-z0-9][A-Za-z0-9._-]*): '$name'" >&2
            exit 1
            ;;
    esac
    CASE_DIR="$SANDBOX/cases/$name"
    STATE_DIR="$CASE_DIR/state"
    case "$CASE_DIR" in
        "${SANDBOX}"/cases/?*) ;;
        *)
            fail "setup_case_dir refuses unsafe CASE_DIR: $CASE_DIR"
            return 1
            ;;
    esac
    rm -rf -- "$CASE_DIR"
    mkdir -p "$CASE_DIR/release-assets" "$STATE_DIR"
    : > "$STATE_DIR/calls.log"
}

# write_ref_state <sha> <type>
# Writes the fake-gh `ref.json` returned for GET git/ref/tags/<tag>.
write_ref_state() {
    local sha="$1" type="$2"
    printf '{"ref":"refs/tags/%s","object":{"sha":"%s","type":"%s"}}\n' "${VERIFY_TAG:-}" "$sha" "$type" > "$STATE_DIR/ref.json"
}

# write_tag_state <tag-object-sha> <target-sha> <target-type>
# Writes the fake-gh `tag-<sha>.json` returned for GET git/tags/<sha>
# when peeling an annotated tag object.
write_tag_state() {
    local tag_sha="$1" target_sha="$2" target_type="$3"
    printf '{"sha":"%s","ref":"refs/tags/%s","object":{"sha":"%s","type":"%s"}}\n' "$tag_sha" "${VERIFY_TAG:-}" "$target_sha" "$target_type" > "$STATE_DIR/tag-$tag_sha.json"
}

# count_calls <fixed-needle>
# Prints the number of calls.log lines containing the needle (0 when
# the log is missing, which setup_case_dir normally prevents).
count_calls() {
    local needle="$1" actual=0
    if [ -f "$STATE_DIR/calls.log" ]; then
        actual="$(grep -cF -- "$needle" "$STATE_DIR/calls.log" || true)"
    fi
    printf '%s' "${actual:-0}"
}

assert_call_count() {
    # $1=expected count $2=fixed needle $3=message
    local expected="$1" needle="$2" message="$3" actual=0
    actual="$(count_calls "$needle")"
    assert_eq "$expected" "$actual" "$message"
}

assert_call_count_at_least() {
    # $1=minimum count $2=fixed needle $3=message
    local minimum="$1" needle="$2" message="$3" actual=0
    actual="$(count_calls "$needle")"
    if [ "$actual" -ge "$minimum" ]; then
        ok
    else
        fail "$message (expected at least $minimum, got $actual)"
    fi
}

# run_verify_block <TAG> <EXPECTED_COMMIT>
# Runs the extracted verify block in the current case dir with the
# fake-gh bin dir first on PATH and GH_TOKEN/GITHUB_REPOSITORY/
# FAKE_GH_STATE/TAG/EXPECTED_COMMIT exported. Result lands in
# VERIFY_RC.
run_verify_block() {
    local tag="$1" expected_commit="$2"
    VERIFY_RC=0
    (
        cd "$CASE_DIR" || exit 99
        unset REF_TYPE REF_NAME INPUT_TAG COMMIT_SHA EVENT_NAME INPUT_PUBLISH
        export PATH="$FAKE_BIN:$PATH"
        export GH_TOKEN="fake-token"
        export GITHUB_REPOSITORY="owner/repo"
        export FAKE_GH_STATE="$STATE_DIR"
        export TAG="$tag" EXPECTED_COMMIT="$expected_commit"
        bash "$VERIFY_BLOCK" > "$VERIFY_LOG" 2>&1
    ) || VERIFY_RC=$?
}

# run_generate_block <TAG>
# Runs the extracted generate block in the current case dir with only
# TAG exported (per the step contract). Result lands in GEN_RC.
run_generate_block() {
    local tag="$1"
    GEN_RC=0
    (
        cd "$CASE_DIR" || exit 99
        unset EXPECTED_COMMIT GH_TOKEN GITHUB_REPOSITORY FAKE_GH_STATE
        unset REF_TYPE REF_NAME INPUT_TAG COMMIT_SHA EVENT_NAME INPUT_PUBLISH
        export TAG="$tag"
        bash "$GEN_BLOCK" > "$GEN_LOG" 2>&1
    ) || GEN_RC=$?
}

# rel_sha <file>
# Prints the lowercase hex SHA-256 of a file.
rel_sha() {
    sha256sum -- "$1" | awk '{print $1}'
}

# str_sha <string>
# Prints the lowercase hex SHA-256 of a literal string (no newline).
str_sha() {
    printf '%s' "$1" | sha256sum | awk '{print $1}'
}

# file_size <file>
# Prints the byte size of a file without surrounding whitespace.
file_size() {
    local n=""
    n="$(wc -c < "$1")"
    n="${n//[[:space:]]/}"
    printf '%s' "$n"
}

# write_release_by_tag <json>
# Writes the fake-gh `release-by-tag.json` returned for
# GET releases/tags/<tag>.
write_release_by_tag() {
    printf '%s\n' "$1" > "$STATE_DIR/release-by-tag.json"
}

# write_releases_page <page> <json-array-string>
# Writes the fake-gh `releases-page<page>.json` returned for
# GET releases?per_page=100&page=<page>.
write_releases_page() {
    printf '%s\n' "$2" > "$STATE_DIR/releases-page$1.json"
}

# write_assets_page <page> <json>
# Writes the fake-gh `assets-page<page>.json` returned for
# GET releases/<id>/assets?per_page=100&page=<page>.
write_assets_page() {
    printf '%s\n' "$2" > "$STATE_DIR/assets-page$1.json"
}

# make_release_json <id> <tag_name> <draft:true|false> <prerelease:true|false>
# Prints one compact release object for the fake release fixtures.
make_release_json() {
    jq -cn --argjson id "$1" --arg tag_name "$2" --argjson draft "$3" --argjson prerelease "$4" '{id: $id, tag_name: $tag_name, draft: $draft, prerelease: $prerelease}'
}

# make_asset_entry <id> <name> <label> <state> <size> <digest>
# Prints one compact release-asset object. The digest argument "null"
# becomes JSON null (forcing the download-and-hash path); any other
# value becomes the JSON string digest verbatim (e.g. "sha256:<hex>").
make_asset_entry() {
    local id="$1" name="$2" label="$3" state="$4" size="$5" digest="$6"
    if [ "$digest" = "null" ]; then
        jq -cn --argjson id "$id" --arg name "$name" --arg label "$label" --arg state "$state" --argjson size "$size" --argjson digest null '{id: $id, name: $name, label: $label, state: $state, size: $size, digest: $digest}'
    else
        jq -cn --argjson id "$id" --arg name "$name" --arg label "$label" --arg state "$state" --argjson size "$size" --arg digest "$digest" '{id: $id, name: $name, label: $label, state: $state, size: $size, digest: $digest}'
    fi
}

# write_asset_bytes <id> <source-file>
# Stores raw bytes served by the fake-gh asset download for <id>.
write_asset_bytes() {
    cp -- "$2" "$STATE_DIR/asset-$1.bin"
}

# setup_precheck_case <name> [tag]
# Creates a case dir with the verify template tarball (named for tag,
# default VERIFY_TAG) in release-assets/, then runs the real Generate
# block so SHA256SUMS.txt is the genuine generated file. Also computes
# the local digests/sizes the remote fixtures are built from.
setup_precheck_case() {
    local name="$1"
    local tag="${2:-$VERIFY_TAG}"
    local asset_name="${TARBALL_PREFIX}-${tag}.tar.gz"
    setup_case_dir "$name"
    cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$asset_name"
    run_generate_block "$tag"
    if [ "$GEN_RC" -ne 0 ]; then
        fail "precheck fixture $name: Generate block produced SHA256SUMS.txt"
    fi
    PRE_LOCAL_TAR_SHA="$(rel_sha "$CASE_DIR/release-assets/$asset_name")"
    PRE_LOCAL_SUMS_SHA="$(rel_sha "$CASE_DIR/release-assets/SHA256SUMS.txt")"
    PRE_TAR_SIZE="$(file_size "$CASE_DIR/release-assets/$asset_name")"
    PRE_LOCAL_SUMS_SIZE="$(file_size "$CASE_DIR/release-assets/SHA256SUMS.txt")"
    PRE_OTHER_TAR_SHA="$(rel_sha "$VERIFY_ASSET_OTHER")"
    PRE_OTHER_TAR_SIZE="$(file_size "$VERIFY_ASSET_OTHER")"
    PRE_OTHER_SUMS_SHA="$(str_sha "stale sums")"
}

# run_precheck_block <TAG> [unset-token]
# Runs the extracted pre-upload verification block in the current case
# dir with the fake-gh bin dir first on PATH and GH_TOKEN (unless the
# optional second argument is "unset-token"), GITHUB_REPOSITORY,
# FAKE_GH_STATE, TAG and REQUIRE_BOTH_ASSETS=false exported. Results
# land in PRE_RC / PRE_OUT_TEXT.
run_precheck_block() {
    local tag="$1"
    local token_mode="${2:-}"
    PRE_RC=0
    (
        cd "$CASE_DIR" || exit 99
        unset EXPECTED_COMMIT REF_TYPE REF_NAME INPUT_TAG COMMIT_SHA EVENT_NAME INPUT_PUBLISH
        export PATH="$FAKE_BIN:$PATH"
        if [ "$token_mode" = "unset-token" ]; then
            unset GH_TOKEN
        else
            export GH_TOKEN="fake-token"
        fi
        export GITHUB_REPOSITORY="owner/repo"
        export FAKE_GH_STATE="$STATE_DIR"
        export TAG="$tag" REQUIRE_BOTH_ASSETS="false"
        bash "$PRE_BLOCK" > "$PRE_LOG" 2>&1
    ) || PRE_RC=$?
    PRE_OUT_TEXT="$(cat "$PRE_LOG")"
}

# run_postcheck_block <TAG> [unset-token] [require-both-assets]
# Runs the extracted post-upload verification block in the current case
# dir with the same fake-gh environment as run_precheck_block but
# REQUIRE_BOTH_ASSETS=true (or the optional third argument, used to test
# the policy guard). Results land in POST_RC / POST_OUT_TEXT.
run_postcheck_block() {
    local tag="$1"
    local token_mode="${2:-}"
    local require_both="${3:-true}"
    POST_RC=0
    (
        cd "$CASE_DIR" || exit 99
        unset EXPECTED_COMMIT REF_TYPE REF_NAME INPUT_TAG COMMIT_SHA EVENT_NAME INPUT_PUBLISH
        export PATH="$FAKE_BIN:$PATH"
        if [ "$token_mode" = "unset-token" ]; then
            unset GH_TOKEN
        else
            export GH_TOKEN="fake-token"
        fi
        export GITHUB_REPOSITORY="owner/repo"
        export FAKE_GH_STATE="$STATE_DIR"
        export TAG="$tag" REQUIRE_BOTH_ASSETS="$require_both"
        bash "$POST_BLOCK" > "$POST_LOG" 2>&1
    ) || POST_RC=$?
    POST_OUT_TEXT="$(cat "$POST_LOG")"
}

echo "== Structural asserts on release-packages.yml =="

if [ ! -f "$WORKFLOW" ]; then
    fail "workflow file exists: $WORKFLOW"
    echo "FAIL: $FAIL check(s) failed ($PASS passed)" >&2
    exit 1
fi

build_section="$(awk '{ sub(/\r$/, "") } /^  build-source:/ {in_section = 1; print; next} in_section && /^  [A-Za-z0-9_-]+:/ {exit} in_section {print}' "$WORKFLOW")"
publish_section="$(awk '{ sub(/\r$/, "") } /^  publish-release:/ {in_section = 1; print; next} in_section && /^  [A-Za-z0-9_-]+:/ {exit} in_section {print}' "$WORKFLOW")"
header_section="$(awk '{ sub(/\r$/, "") } /^jobs:/ {exit} {print}' "$WORKFLOW")"
header_comment_section="$(awk '{ sub(/\r$/, "") } /^#/ {print; next} {exit}' "$WORKFLOW")"
publish_inputs_section="$(awk '{ sub(/\r$/, "") } /^      publish:/ {in_section = 1} /^      tag:/ {in_section = 0} in_section {print}' "$WORKFLOW")"
tag_inputs_section="$(awk '{ sub(/\r$/, "") } /^      tag:/ {in_section = 1} /^permissions:/ {in_section = 0} in_section {print}' "$WORKFLOW")"
build_step_section="$(awk '{ sub(/\r$/, "") } /- name: Create source tarball/ {in_step = 1} in_step {print} in_step && /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/ {exit}' "$WORKFLOW")"
det_step_section="$(awk '{ sub(/\r$/, "") } /- name: Determine Release Tag/ {in_step = 1} in_step {print} in_step && /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/ {exit}' "$WORKFLOW")"
build_checkout_section="$(awk_here '{ sub(/\r$/, "") } /- name: Checkout repository/ {in_step = 1} in_step && !/- name: Checkout repository/ && /^[[:space:]]*- name:/ {exit} in_step {print}' "$build_section")"
build_upload_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Upload Source Tarball artifact/ {in_step = 1} in_step && !/- name: Upload Source Tarball artifact/ && /^[[:space:]]*- name:/ {exit} in_step {print}' "$build_section")"
build_step_env_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$build_step_section")"
det_step_env_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$det_step_section")"
download_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Download source tarball artifact/ {in_step = 1} in_step && !/- name: Download source tarball artifact/ && /^[[:space:]]*- name:/ {exit} in_step {print}' "$publish_section")"
verify_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Verify release tag and artifact provenance/ {in_step = 1} in_step {print} in_step && /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/ {exit}' "$publish_section")"
gen_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Generate SHA256SUMS/ {in_step = 1} in_step {print} in_step && /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/ {exit}' "$publish_section")"
pre_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Verify existing release assets match local files/ {in_step = 1} in_step {print} in_step && /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/ {exit}' "$publish_section")"
post_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Verify published release assets match local files/ {in_step = 1} in_step {print} in_step && /^[[:space:]]*run:[[:space:]]*\|[[:space:]]*$/ {exit}' "$publish_section")"
publish_step_section="$(awk_here '{ sub(/\r$/, "") } /- name: Publish to GitHub Release/ {in_step = 1} in_step {print}' "$publish_section")"
publish_full_step_section="$(extract_full_step_section "Publish to GitHub Release")"
pre_full_step_section="$(extract_full_step_section "Verify existing release assets match local files")"
post_full_step_section="$(extract_full_step_section "Verify published release assets match local files")"
verify_step_env_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$verify_step_section")"
gen_step_env_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$gen_step_section")"
pre_step_env_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$pre_step_section")"
post_step_env_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$post_step_section")"
publish_step_stripped_section="$(awk_here '{ sub(/\r$/, ""); sub(/^[[:space:]]*/, ""); print }' "$publish_step_section")"

# Publish gate: extract the job-level `if:` line from the
# publish-release section, squeeze internal whitespace, and compare
# against the exact required expression. Any regrouping of the
# &&/|| clauses changes the string and fails this assert.
# The line is anchored to exactly 4 spaces (`    if:`, the
# jobs.<job> key level in this file); step-level `if:` keys are
# indented further, so the exact expression on a step cannot pass.
# This fail-closes if the workflow is ever reindented.
publish_if_raw="$(awk_here '/^    if:/ {sub(/^    if:[[:space:]]*/, ""); print; exit}' "$publish_section")"
publish_if_line="$(awk_here '{ sub(/\r$/, ""); gsub(/[ \t]+/, " "); print }' "$publish_if_raw" | sed -e 's/^ //' -e 's/ $//')"
expected_gate="(github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')) || (github.event_name == 'workflow_dispatch' && inputs.publish == true)"

assert_file_matches '^  build-source:' "$WORKFLOW" "job key build-source exists"
assert_file_matches '^  publish-release:' "$WORKFLOW" "job key publish-release exists"
assert_file_not_matches '^  build-deb:' "$WORKFLOW" "no build-deb job key"
assert_file_not_matches '^  build-rpm:' "$WORKFLOW" "no build-rpm job key"
assert_file_not_matches '^  build-arch:' "$WORKFLOW" "no build-arch job key"
publish_job_followers="$(awk '{ sub(/\r$/, "") } /^  publish-release:/ {found = 1; next} found && /^  [A-Za-z0-9_-]+:/ {print}' "$WORKFLOW")"
assert_eq "" "$publish_job_followers" "publish-release is the last job (no subsequent top-level job key)"
assert_contains '- name: Verify existing release assets match local files' "$publish_section" "precheck step name stays inside publish-release"
assert_contains '- name: Publish to GitHub Release' "$publish_section" "publish step name stays inside publish-release"
assert_contains '- name: Verify published release assets match local files' "$publish_section" "postcheck step name stays inside publish-release"

# Job-level semantics: the jobs themselves must not be allowed to fail
# silently or be skipped. Anchored to exactly 4 spaces (jobs.<job> key
# level); step-level keys are indented further. build-source must always
# run and publish-release is gated only by its intended job-level if:.
assert_not_matches '^    continue-on-error:' "$build_section" "build-source has no job-level continue-on-error:"
assert_not_matches '^    continue-on-error:' "$publish_section" "publish-release has no job-level continue-on-error:"
assert_not_matches '^    if:' "$build_section" "build-source has no job-level if:"

assert_eq "$expected_gate" "$publish_if_line" "publish if exactly matches required gate expression"

assert_matches '^    needs:[[:space:]]*\[build-source\]' "$publish_section" "publish-release needs build-source (anchored)"
assert_matches '^[[:space:]]*contents:[[:space:]]*read[[:space:]]*$' "$header_section" "top-level contents: read permission"
assert_matches '^      contents:[[:space:]]*write[[:space:]]*$' "$publish_section" "publish job has contents: write permission (anchored)"
assert_not_matches '^[[:space:]]*contents:[[:space:]]*write[[:space:]]*$' "$build_section" "build job does not grant contents: write"
assert_not_contains 'write-all' "$build_section" "build job does not grant write-all permission"

assert_matches '^[[:space:]]*type:[[:space:]]*boolean[[:space:]]*$' "$publish_inputs_section" "publish input is boolean"
assert_matches '^[[:space:]]*default:[[:space:]]*false[[:space:]]*$' "$publish_inputs_section" "publish input defaults to false"
assert_matches "^[[:space:]]*default:[[:space:]]*''[[:space:]]*\$" "$tag_inputs_section" "tag input default is empty"
assert_not_matches "^[[:space:]]*default:[[:space:]]*'v1[.]94[.]10'[[:space:]]*\$" "$tag_inputs_section" "tag input has no hardcoded default tag"

assert_matches '^[[:space:]]*persist-credentials:[[:space:]]*false[[:space:]]*$' "$build_checkout_section" "build checkout step disables persisted credentials (anchored)"

assert_matches '^[[:space:]]*if-no-files-found:[[:space:]]*error[[:space:]]*$' "$build_upload_step_section" "upload fails when no files found"
assert_contains_line 'target_commitish: ${{ github.sha }}' "$publish_step_stripped_section" "publish pins target_commitish to github.sha"
assert_contains_line 'tag_name: ${{ steps.get_tag.outputs.tag }}' "$publish_step_stripped_section" "publish tag_name comes from get_tag output"

# Phase 2 concurrency/timeouts: no workflow-level concurrency (the
# header section ends at `jobs:`); publish-release carries job-level
# concurrency keyed by the effective tag, namespaced with the
# `release-packages-` prefix, never cancelling the running publish
# (only the latest pending same-group run is retained), and fixed
# job timeouts. The group/cancel lines are
# anchored to exactly 6 spaces (the concurrency subkey level,
# jobs.<job>.concurrency.<key>) inside the publish section and
# whitespace-normalized like the gate assert above.
assert_not_matches '^concurrency:' "$header_section" "no workflow-level concurrency before jobs:"
publish_group_raw="$(awk_here '/^      group:/ {sub(/^      group:[[:space:]]*/, ""); print; exit}' "$publish_section")"
publish_group_line="$(awk_here '{ sub(/\r$/, ""); gsub(/[ \t]+/, " "); print }' "$publish_group_raw" | sed -e 's/^ //' -e 's/ $//')"
expected_concurrency_group='release-packages-${{ (github.ref_type == '\''tag'\'' && github.ref_name) || (github.event_name == '\''workflow_dispatch'\'' && inputs.publish == true && inputs.tag) || format('\''build-{0}'\'', github.ref) }}'
assert_eq "$expected_concurrency_group" "$publish_group_line" "publish concurrency group exactly matches required expression"
assert_matches '^      cancel-in-progress:[[:space:]]*false[[:space:]]*$' "$publish_section" "publish concurrency cancel-in-progress is false (anchored)"
assert_matches '^    timeout-minutes:[[:space:]]*15[[:space:]]*$' "$build_section" "build-source timeout-minutes is 15 (anchored)"
assert_matches '^    timeout-minutes:[[:space:]]*30[[:space:]]*$' "$publish_section" "publish-release timeout-minutes is 30 (anchored)"

# Phase 3 determinism pin: the build job (the one running
# `git archive`) is pinned to ubuntu-24.04 to reduce tooling drift;
# publish-release stays on ubuntu-latest. Anchored to exactly 4
# spaces (the jobs.<job> key level) within each section.
assert_matches '^    runs-on: ubuntu-24.04$' "$build_section" "build-source runs-on is ubuntu-24.04 (anchored)"
assert_matches '^    runs-on: ubuntu-latest$' "$publish_section" "publish-release runs-on is ubuntu-latest (anchored)"

# Phase 3 header caveats: the 403 dispatch tag-creation failure mode and
# the delete-BOTH-assets recovery are documented in the leading comment
# block. Scope these to that header (comment lines before the first
# non-comment line) so matching words elsewhere in the workflow cannot
# satisfy the header contract.
assert_matches '^#[[:space:]]' "$header_comment_section" "workflow header comment block is present and non-empty"
assert_contains 'Resource not accessible by integration' "$header_comment_section" "workflow header documents the 403 dispatch tag-creation caveat"
assert_contains 'BOTH assets' "$header_comment_section" "workflow header documents deleting BOTH assets recovery"

# The publish job needs no checkout (verification is via the API);
# only the build job checks out (asserted in Phase 1 above).
assert_not_contains 'actions/checkout@' "$publish_section" "publish job has no actions/checkout step"
assert_not_contains '- name: Checkout repository' "$publish_section" "publish job has no Checkout repository step"

# Download step: named artifact only, still merging.
assert_matches '^[[:space:]]*name:[[:space:]]*source-tarball[[:space:]]*$' "$download_step_section" "download step name is source-tarball (anchored)"
assert_matches '^[[:space:]]*merge-multiple:[[:space:]]*true[[:space:]]*$' "$download_step_section" "download step keeps merge-multiple: true"

# Verify step sits between Determine and Generate in publish-release,
# the pre-upload asset check between Generate and Publish, and the
# post-upload asset check after Publish.
verify_step_order="$(awk_here '/- name: Determine Release Tag/ {det = NR} /- name: Verify release tag and artifact provenance/ {ver = NR} /- name: Generate SHA256SUMS/ {gen = NR} /- name: Verify existing release assets match local files/ {pre = NR} /- name: Publish to GitHub Release/ {pub = NR} /- name: Verify published release assets match local files/ {post = NR} END {print (det > 0 && ver > det && gen > ver && pre > gen && pub > pre && post > pub) ? 1 : 0}' "$publish_section")"
assert_eq "1" "$verify_step_order" "step order is Determine < Verify < Generate < PreCheck < Publish < PostCheck"

# Verify/Generate/pre/post step env contracts, checked on stripped
# sections. The pre/post steps differ only in REQUIRE_BOTH_ASSETS.
assert_contains_line 'GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$verify_step_env_section" "verify step env GH_TOKEN exactly secrets.GITHUB_TOKEN"
assert_contains_line 'TAG: ${{ steps.get_tag.outputs.tag }}' "$verify_step_env_section" "verify step env TAG exactly steps.get_tag.outputs.tag"
assert_contains_line 'EXPECTED_COMMIT: ${{ github.sha }}' "$verify_step_env_section" "verify step env EXPECTED_COMMIT exactly github.sha"
assert_contains_line 'TAG: ${{ steps.get_tag.outputs.tag }}' "$gen_step_env_section" "generate step env TAG exactly steps.get_tag.outputs.tag"
assert_contains_line 'GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$pre_step_env_section" "precheck step env GH_TOKEN exactly secrets.GITHUB_TOKEN"
assert_contains_line 'TAG: ${{ steps.get_tag.outputs.tag }}' "$pre_step_env_section" "precheck step env TAG exactly steps.get_tag.outputs.tag"
assert_contains_line "REQUIRE_BOTH_ASSETS: 'false'" "$pre_step_env_section" "precheck step env REQUIRE_BOTH_ASSETS is exactly 'false'"
assert_contains_line 'GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}' "$post_step_env_section" "postcheck step env GH_TOKEN exactly secrets.GITHUB_TOKEN"
assert_contains_line 'TAG: ${{ steps.get_tag.outputs.tag }}' "$post_step_env_section" "postcheck step env TAG exactly steps.get_tag.outputs.tag"
assert_contains_line "REQUIRE_BOTH_ASSETS: 'true'" "$post_step_env_section" "postcheck step env REQUIRE_BOTH_ASSETS is exactly 'true'"

# Publish step payload: exact files, no overwrites, fail on unmatched.
assert_contains_line 'overwrite_files: false' "$publish_step_stripped_section" "publish step overwrite_files is false exactly"
assert_contains_line 'fail_on_unmatched_files: true' "$publish_step_stripped_section" "publish step fail_on_unmatched_files is true exactly"
assert_contains_line 'release-assets/hp-chromebook-13-g1-linux-${{ steps.get_tag.outputs.tag }}.tar.gz' "$publish_step_stripped_section" "publish step files list exact tarball path"
assert_contains_line 'release-assets/SHA256SUMS.txt' "$publish_step_stripped_section" "publish step files list exact SHA256SUMS.txt path"
assert_not_contains 'release-assets/*' "$publish_step_section" "publish step has no release-assets/* wildcard"

# Step-key semantics (F1): these steps must run unconditionally on the
# default success path and must not be allowed to fail without failing
# the job. The anchored pattern only matches YAML key lines; shell `if`
# commands and comments in the run bodies do not have the `if:` /
# `continue-on-error:` key form.
assert_not_matches '^[[:space:]]*(if|continue-on-error):' "$pre_full_step_section" "precheck step has no if:/continue-on-error: key"
assert_not_matches '^[[:space:]]*(if|continue-on-error):' "$publish_full_step_section" "publish step has no if:/continue-on-error: key"
assert_not_matches '^[[:space:]]*(if|continue-on-error):' "$post_full_step_section" "postcheck step has no if:/continue-on-error: key"

assert_contains_line 'REF_TYPE: ${{ github.ref_type }}' "$build_step_env_section" "build step env REF_TYPE exactly github.ref_type"
assert_contains_line 'REF_NAME: ${{ github.ref_name }}' "$build_step_env_section" "build step env REF_NAME exactly github.ref_name"
assert_contains_line 'EVENT_NAME: ${{ github.event_name }}' "$build_step_env_section" "build step env EVENT_NAME exactly github.event_name"
assert_contains_line 'INPUT_TAG: ${{ inputs.tag }}' "$build_step_env_section" "build step env INPUT_TAG exactly inputs.tag"
assert_contains_line 'INPUT_PUBLISH: ${{ inputs.publish }}' "$build_step_env_section" "build step env INPUT_PUBLISH exactly inputs.publish"
assert_contains_line 'COMMIT_SHA: ${{ github.sha }}' "$build_step_env_section" "build step env COMMIT_SHA exactly github.sha"
assert_contains_line 'REF_TYPE: ${{ github.ref_type }}' "$det_step_env_section" "determine step env REF_TYPE exactly github.ref_type"
assert_contains_line 'REF_NAME: ${{ github.ref_name }}' "$det_step_env_section" "determine step env REF_NAME exactly github.ref_name"
assert_contains_line 'INPUT_TAG: ${{ inputs.tag }}' "$det_step_env_section" "determine step env INPUT_TAG exactly inputs.tag"

echo "== Extracted run blocks =="

extract_run_block "Create source tarball" "$BUILD_BLOCK"
extract_run_block "Determine Release Tag" "$DET_BLOCK"
extract_run_block "Verify release tag and artifact provenance" "$VERIFY_BLOCK"
extract_run_block "Generate SHA256SUMS" "$GEN_BLOCK"
extract_run_block "Verify existing release assets match local files" "$PRE_BLOCK"
extract_run_block "Verify published release assets match local files" "$POST_BLOCK"

if [ ! -s "$BUILD_BLOCK" ]; then
    fail "extraction produced a usable Create source tarball block"
fi
if [ ! -s "$DET_BLOCK" ]; then
    fail "extraction produced a usable Determine Release Tag block"
fi
if [ ! -s "$VERIFY_BLOCK" ]; then
    fail "extraction produced a usable Verify release tag and artifact provenance block"
fi
if [ ! -s "$GEN_BLOCK" ]; then
    fail "extraction produced a usable Generate SHA256SUMS block"
fi
if [ ! -s "$PRE_BLOCK" ]; then
    fail "extraction produced a usable Verify existing release assets block"
fi
if [ ! -s "$POST_BLOCK" ]; then
    fail "extraction produced a usable Verify published release assets block"
fi

# Drift guard: the pre- and post-upload steps must share one verbatim
# run body; only their env (REQUIRE_BOTH_ASSETS) may differ. Compare the
# dedented extractions with cmp -s. Extraction already strips CR and
# normalizes whitespace-only lines to empty, so this asserts identity
# after extraction normalization (CR stripped, whitespace-only lines
# normalized) -- not raw-file byte identity.
if cmp -s "$PRE_BLOCK" "$POST_BLOCK"; then
    ok
else
    fail "pre/post verification blocks are identical (after extraction normalization: CR stripped, whitespace-only lines normalized)"
    diff -u "$PRE_BLOCK" "$POST_BLOCK" >&2 || true
fi

assert_file_matches '^set -euo pipefail' "$BUILD_BLOCK" "build block starts with set -euo pipefail"
assert_file_matches '^set -euo pipefail' "$DET_BLOCK" "determine block starts with set -euo pipefail"
assert_file_matches '^set -euo pipefail' "$VERIFY_BLOCK" "verify block starts with set -euo pipefail"
assert_file_matches '^set -euo pipefail' "$GEN_BLOCK" "generate block starts with set -euo pipefail"
assert_file_matches '^set -euo pipefail' "$PRE_BLOCK" "precheck block starts with set -euo pipefail"
assert_file_not_contains '${{' "$BUILD_BLOCK" "build block contains no GitHub expressions"
assert_file_not_contains '${{' "$DET_BLOCK" "determine block contains no GitHub expressions"
assert_file_not_contains '${{' "$VERIFY_BLOCK" "verify block contains no GitHub expressions"
assert_file_not_contains '${{' "$GEN_BLOCK" "generate block contains no GitHub expressions"
assert_file_not_contains '${{' "$PRE_BLOCK" "precheck block contains no GitHub expressions"
assert_file_contains 'git archive --format=tar.gz' "$BUILD_BLOCK" "build block sentinel: git archive --format=tar.gz"
assert_contains_line 'sha256sum -- "dist/${tarball}"' "$(cat "$BUILD_BLOCK")" "build block sentinel: sha256sum provenance line"
assert_file_not_contains 'ls -l' "$BUILD_BLOCK" "build block has no ls -l provenance line"
assert_file_contains 'git check-ref-format' "$BUILD_BLOCK" "build block sentinel: git check-ref-format"
assert_file_contains 'git check-ref-format' "$DET_BLOCK" "determine block sentinel: git check-ref-format"
assert_file_contains 'GITHUB_OUTPUT' "$DET_BLOCK" "determine block sentinel: GITHUB_OUTPUT"
assert_file_contains 'gh api' "$VERIFY_BLOCK" "verify block sentinel: gh api"
assert_file_contains 'git/ref/tags/' "$VERIFY_BLOCK" "verify block sentinel: git/ref/tags/"
assert_file_contains 'git/refs' "$VERIFY_BLOCK" "verify block sentinel: git/refs"
assert_file_contains 'get-tar-commit-id' "$VERIFY_BLOCK" "verify block sentinel: get-tar-commit-id"
assert_file_contains 'gzip -dc' "$VERIFY_BLOCK" "verify block sentinel: gzip -dc"
assert_file_contains '(HTTP 404)' "$VERIFY_BLOCK" "verify block sentinel: (HTTP 404) 404 detection"
assert_not_matches '\| git get-tar-commit-id' "$(cat "$VERIFY_BLOCK")" "verify block has no '| git get-tar-commit-id' pipe form"
assert_file_contains 'check-ref-format' "$VERIFY_BLOCK" "verify block sentinel: git check-ref-format"
assert_file_contains 'not a valid commit id' "$VERIFY_BLOCK" "verify block sentinel: embedded commit hex validation"
assert_file_contains 'hp-chromebook-13-g1-linux-${TAG}' "$GEN_BLOCK" "generate block sentinel: expected tarball filename pattern"
assert_file_contains 'git check-ref-format' "$GEN_BLOCK" "generate block sentinel: git check-ref-format"
assert_file_contains '> SHA256SUMS.txt' "$GEN_BLOCK" "generate block sentinel: redirects to SHA256SUMS.txt"
assert_file_not_contains 'assets=(' "$GEN_BLOCK" "generate block has no generic assets=( array"
assert_file_not_contains 'nullglob' "$GEN_BLOCK" "generate block has no nullglob"
assert_file_contains 'releases/tags/' "$PRE_BLOCK" "precheck block sentinel: releases/tags/"
assert_file_contains 'releases/assets/' "$PRE_BLOCK" "precheck block sentinel: releases/assets/"
assert_file_contains 'application/octet-stream' "$PRE_BLOCK" "precheck block sentinel: application/octet-stream"
assert_file_contains '::error::' "$PRE_BLOCK" "precheck block sentinel: ::error::"
assert_file_not_contains '-X' "$PRE_BLOCK" "precheck block has no -X"
assert_file_not_contains '--method' "$PRE_BLOCK" "precheck block has no --method"
assert_file_not_contains '--field' "$PRE_BLOCK" "precheck block has no --field"
assert_file_not_contains '--raw-field' "$PRE_BLOCK" "precheck block has no --raw-field"
assert_file_matches '^set -euo pipefail' "$POST_BLOCK" "postcheck block starts with set -euo pipefail"
assert_file_not_contains '${{' "$POST_BLOCK" "postcheck block contains no GitHub expressions"
assert_file_contains 'releases/tags/' "$POST_BLOCK" "postcheck block sentinel: releases/tags/"
assert_file_contains 'releases/assets/' "$POST_BLOCK" "postcheck block sentinel: releases/assets/"
assert_file_contains 'application/octet-stream' "$POST_BLOCK" "postcheck block sentinel: application/octet-stream"
assert_file_contains '::error::' "$POST_BLOCK" "postcheck block sentinel: ::error::"
assert_file_not_contains '-X' "$POST_BLOCK" "postcheck block has no -X"
assert_file_not_contains '--method' "$POST_BLOCK" "postcheck block has no --method"
assert_file_not_contains '--field' "$POST_BLOCK" "postcheck block has no --field"
assert_file_not_contains '--raw-field' "$POST_BLOCK" "postcheck block has no --raw-field"

if [ ! -s "$BUILD_BLOCK" ] || [ ! -s "$DET_BLOCK" ] || [ ! -s "$VERIFY_BLOCK" ] || [ ! -s "$GEN_BLOCK" ] || [ ! -s "$PRE_BLOCK" ] || [ ! -s "$POST_BLOCK" ]; then
    echo "FAIL: extraction failed; skipping executed cases" >&2
    echo "FAIL: $FAIL check(s) failed ($PASS passed)" >&2
    exit 1
fi

echo "== Build block cases =="

make_fixture "$FIXTURE"
HEAD_SHA="$(git -C "$FIXTURE" rev-parse HEAD)"
SHORT_SHA="$(printf '%.7s' "$HEAD_SHA")"

# B1: tag push names the tarball (and prefix) after the tag; untracked
# junk and VCS/site/dist content never ship.
run_build_block "$FIXTURE" "tag" "v1.2.3" "" "$HEAD_SHA" "push" ""
assert_eq "0" "$BUILD_RC" "B1 tag push build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-v1.2.3.tar.gz" "B1 tag tarball exists"
listing=""
if [ -f "$FIXTURE/dist/${TARBALL_PREFIX}-v1.2.3.tar.gz" ]; then
    listing="$(tar -tzf "$FIXTURE/dist/${TARBALL_PREFIX}-v1.2.3.tar.gz")"
fi
assert_contains "${TARBALL_PREFIX}-v1.2.3/README.md" "$listing" "B1 tarball lists prefixed README.md"
assert_contains "${TARBALL_PREFIX}-v1.2.3/hello.sh" "$listing" "B1 tarball lists prefixed hello.sh"
assert_not_contains "${TARBALL_PREFIX}-v1.2.3/.env" "$listing" "B1 tarball excludes .env"
assert_not_contains "${TARBALL_PREFIX}-v1.2.3/site/" "$listing" "B1 tarball excludes site/"
assert_not_contains "${TARBALL_PREFIX}-v1.2.3/dist/" "$listing" "B1 tarball excludes dist/"
assert_not_contains "${TARBALL_PREFIX}-v1.2.3/untracked.txt" "$listing" "B1 tarball excludes untracked.txt"
assert_not_contains "${TARBALL_PREFIX}-v1.2.3/.git/" "$listing" "B1 tarball excludes .git/"

# B2: branch dispatch with publish=true names the tarball after INPUT_TAG.
run_build_block "$FIXTURE" "branch" "main" "v1.94.10" "$HEAD_SHA" "workflow_dispatch" "true"
assert_eq "0" "$BUILD_RC" "B2 dispatch publish build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-v1.94.10.tar.gz" "B2 dispatch tarball named by INPUT_TAG"

# B3: dispatch with publish=true requires INPUT_TAG and fails early.
run_build_block "$FIXTURE" "branch" "main" "" "$HEAD_SHA" "workflow_dispatch" "true"
assert_eq "1" "$BUILD_RC" "B3 dispatch publish without tag exits 1"
assert_no_tarball "$FIXTURE" "B3 dispatch publish without tag creates no tarball"
assert_contains "set the 'tag' input" "$BUILD_OUT_TEXT" "B3 error gives set-tag-input guidance"

# B4: dispatch with publish=false ignores INPUT_TAG (with a warning)
# and falls back to the short commit SHA.
run_build_block "$FIXTURE" "branch" "main" "v9.9.9" "$HEAD_SHA" "workflow_dispatch" "false"
assert_eq "0" "$BUILD_RC" "B4 dispatch no-publish build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-${SHORT_SHA}.tar.gz" "B4 tarball named by short SHA, not INPUT_TAG"
assert_tarball_absent "$FIXTURE" "${TARBALL_PREFIX}-v9.9.9.tar.gz" "B4 no tarball named by ignored INPUT_TAG"
assert_contains '::warning::' "$BUILD_OUT_TEXT" "B4 emits a ::warning:: for the ignored tag input"
assert_contains_re 'ignored|ignoring' "$BUILD_OUT_TEXT" "B4 warning says the tag input is ignored"
assert_contains_re 'INPUT_TAG|tag input' "$BUILD_OUT_TEXT" "B4 warning mentions the tag input"

# B5: dispatch with publish=false and no tag input also uses short SHA.
run_build_block "$FIXTURE" "branch" "main" "" "$HEAD_SHA" "workflow_dispatch" "false"
assert_eq "0" "$BUILD_RC" "B5 dispatch no-publish untagged build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-${SHORT_SHA}.tar.gz" "B5 tarball named by short SHA"
assert_not_contains '::warning::' "$BUILD_OUT_TEXT" "B5 no warning when no tag input is ignored"

# B6: with every env var empty, fall back to `git rev-parse` in the repo.
run_build_block "$FIXTURE" "" "" "" "" "" ""
assert_eq "0" "$BUILD_RC" "B6 all-env-empty build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-${SHORT_SHA}.tar.gz" "B6 tarball named by rev-parse fallback"

# B6b: with every env var unset (not merely empty), the same fallback
# applies under `set -u`.
run_build_block_unset "$FIXTURE"
assert_eq "0" "$BUILD_RC" "B6b all-env-unset build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-${SHORT_SHA}.tar.gz" "B6b tarball named by rev-parse fallback"

# B6c: a tag ref on workflow_dispatch with publish=false still names
# the tarball after the tag (the tag-ref branch ignores publish
# intent; the counterpart determine case is D7).
run_build_block "$FIXTURE" "tag" "v1.2.3" "" "$HEAD_SHA" "workflow_dispatch" "false"
assert_eq "0" "$BUILD_RC" "B6c tag ref dispatch publish=false build exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-v1.2.3.tar.gz" "B6c tarball named by tag ref"

# B7: a conflicting INPUT_TAG on a tag ref fails; an equal one passes.
run_build_block "$FIXTURE" "tag" "v1.2.3" "v9.9.9" "$HEAD_SHA" "workflow_dispatch" "true"
assert_eq "1" "$BUILD_RC" "B7 conflicting INPUT_TAG on tag ref exits 1"
assert_no_tarball "$FIXTURE" "B7 conflicting INPUT_TAG creates no tarball"
run_build_block "$FIXTURE" "tag" "v1.2.3" "v1.2.3" "$HEAD_SHA" "workflow_dispatch" "true"
assert_eq "0" "$BUILD_RC" "B7 equal INPUT_TAG on tag ref exits 0"
assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-v1.2.3.tar.gz" "B7 equal INPUT_TAG tarball named by tag"

# B8: COMMIT_SHA must match the checked-out HEAD.
run_build_block "$FIXTURE" "tag" "v1.2.3" "" "0000000000000000000000000000000000000000" "push" ""
assert_eq "1" "$BUILD_RC" "B8 COMMIT_SHA mismatch exits 1"
assert_no_tarball "$FIXTURE" "B8 COMMIT_SHA mismatch creates no tarball"

# B8b: a second, valid commit proves the guard is attributable: with
# HEAD at commit2 and COMMIT_SHA=commit1 (a real commit), the build
# must fail -- without the guard it would archive commit1 and exit 0.
# A control run with COMMIT_SHA=commit2 succeeds on the same fixture.
make_fixture "$FIXTURE_HEAD"
HEAD1_SHA="$(git -C "$FIXTURE_HEAD" rev-parse HEAD)"
printf '%s\n' "second commit content" >> "$FIXTURE_HEAD/hello.sh"
git -C "$FIXTURE_HEAD" add hello.sh
GIT_AUTHOR_DATE="2020-01-02T00:00:00+00:00" \
    GIT_COMMITTER_DATE="2020-01-02T00:00:00+00:00" \
    git -C "$FIXTURE_HEAD" -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m "second fixture commit"
HEAD2_SHA="$(git -C "$FIXTURE_HEAD" rev-parse HEAD)"
run_build_block "$FIXTURE_HEAD" "tag" "v1.2.3" "" "$HEAD1_SHA" "push" ""
assert_eq "1" "$BUILD_RC" "B8b COMMIT_SHA=first commit while HEAD=second exits 1"
assert_no_tarball "$FIXTURE_HEAD" "B8b stale COMMIT_SHA creates no tarball"
run_build_block "$FIXTURE_HEAD" "tag" "v1.2.3" "" "$HEAD2_SHA" "push" ""
assert_eq "0" "$BUILD_RC" "B8b COMMIT_SHA=HEAD control exits 0"
assert_tarball_exists "$FIXTURE_HEAD" "${TARBALL_PREFIX}-v1.2.3.tar.gz" "B8b control tarball exists"

# B8c: tag-ref names that pass the allowlist but are invalid git refs
# are rejected by check-ref-format before any tarball is created.
for bad_tag_ref in 'v1.2.3.lock' 'v1.2.3.'; do
    run_build_block "$FIXTURE" "tag" "$bad_tag_ref" "" "$HEAD_SHA" "push" ""
    assert_eq "1" "$BUILD_RC" "B8c invalid tag ref $bad_tag_ref rejected"
    assert_no_tarball "$FIXTURE" "B8c invalid tag ref $bad_tag_ref creates no tarball"
done

# B8d: with no git on PATH the build fails at the git guard, before
# mkdir/archive, with a git-required error.
run_build_block_no_git "$FIXTURE"
assert_eq "1" "$BUILD_RC" "B8d build without git exits 1"
assert_no_tarball "$FIXTURE" "B8d build without git creates no tarball"
assert_contains "git is required" "$BUILD_OUT_TEXT" "B8d error mentions git is required"

# B9: invalid versions rejected via dispatch+publish INPUT_TAG; valid
# controls pass the allowlist and check-ref-format.
invalid_tags=(
    'v1.2.3.lock'
    'v1.2.3.'
    'v1..2'
    '-rf'
    '.v1'
    '_v1'
    'v1/2'
    'v1 2'
    'v1;id'
    'v1$(id)'
    'v1:2'
    $'v1\ntag=pwned'
)
for bad_tag in "${invalid_tags[@]}"; do
    printf -v bad_quoted '%q' "$bad_tag"
    run_build_block "$FIXTURE" "branch" "main" "$bad_tag" "$HEAD_SHA" "workflow_dispatch" "true"
    assert_eq "1" "$BUILD_RC" "B9 invalid INPUT_TAG=$bad_quoted rejected"
    assert_no_tarball "$FIXTURE" "B9 invalid INPUT_TAG=$bad_quoted creates no tarball"
done

valid_tags=(
    '1.2.3'
    'v1_2-3.x'
    'v1.LOCK'
)
for good_tag in "${valid_tags[@]}"; do
    run_build_block "$FIXTURE" "branch" "main" "$good_tag" "$HEAD_SHA" "workflow_dispatch" "true"
    assert_eq "0" "$BUILD_RC" "B9 valid INPUT_TAG=$good_tag accepted"
    assert_tarball_exists "$FIXTURE" "${TARBALL_PREFIX}-${good_tag}.tar.gz" "B9 valid INPUT_TAG=$good_tag tarball exists"
done

# B10: identical commit content/dates in a second repo produce a
# byte-identical tarball (archive determinism follows the commit).
echo "== Build determinism (B10) =="
make_fixture "$FIXTURE_DET"
HEAD_SHA_DET="$(git -C "$FIXTURE_DET" rev-parse HEAD)"
run_build_block "$FIXTURE_DET" "tag" "v1.2.3" "" "$HEAD_SHA_DET" "push" ""
assert_eq "0" "$BUILD_RC" "B10 second fixture build exits 0"
run_build_block "$FIXTURE" "tag" "v1.2.3" "" "$HEAD_SHA" "push" ""
assert_eq "0" "$BUILD_RC" "B10 first fixture rebuild exits 0"
tarball_one="$FIXTURE/dist/${TARBALL_PREFIX}-v1.2.3.tar.gz"
tarball_two="$FIXTURE_DET/dist/${TARBALL_PREFIX}-v1.2.3.tar.gz"
if [ -f "$tarball_one" ] && [ -f "$tarball_two" ]; then
    sum_one="$(sha256sum -- "$tarball_one" | awk '{print $1}')"
    sum_two="$(sha256sum -- "$tarball_two" | awk '{print $1}')"
    assert_eq "$sum_one" "$sum_two" "B10 tarballs from identical commits are byte-identical"
else
    fail "B10 both tarballs exist for comparison"
fi

echo "== Determine Release Tag cases =="

# D1: tag push takes the tag from the ref.
run_determine_block "tag" "v1.2.3" ""
assert_eq "0" "$DET_RC" "D1 tag push determine exits 0"
assert_eq "tag=v1.2.3" "$DET_OUTPUT_TEXT" "D1 GITHUB_OUTPUT is exactly tag=v1.2.3"

# D2: branch dispatch takes the tag from INPUT_TAG.
run_determine_block "branch" "main" "v2.0.0"
assert_eq "0" "$DET_RC" "D2 dispatch determine exits 0"
assert_eq "tag=v2.0.0" "$DET_OUTPUT_TEXT" "D2 GITHUB_OUTPUT is exactly tag=v2.0.0"

# D3: branch without INPUT_TAG fails and writes nothing.
run_determine_block "branch" "main" ""
assert_eq "1" "$DET_RC" "D3 untagged dispatch determine exits 1"
assert_file_empty "$DET_OUTPUT_FILE" "D3 GITHUB_OUTPUT stays empty"
assert_contains "No release tag" "$DET_OUT_TEXT" "D3 error mentions No release tag"

# D4: conflicting INPUT_TAG on a tag ref fails; an equal one passes.
run_determine_block "tag" "v1.2.3" "v9.9.9"
assert_eq "1" "$DET_RC" "D4 conflicting INPUT_TAG determine exits 1"
assert_file_empty "$DET_OUTPUT_FILE" "D4 conflict leaves GITHUB_OUTPUT empty"
run_determine_block "tag" "v1.2.3" "v1.2.3"
assert_eq "0" "$DET_RC" "D4 equal INPUT_TAG determine exits 0"
assert_eq "tag=v1.2.3" "$DET_OUTPUT_TEXT" "D4 equal INPUT_TAG GITHUB_OUTPUT is tag=v1.2.3"

# D5: invalid tags are rejected before GITHUB_OUTPUT is written, so a
# newline can never inject a second output key.
invalid_det_tags=(
    'v1.2.3.lock'
    'v1.2.3.'
    'v1..2'
    $'v1\ntag=pwned'
    $'v1\n'
    '-rf'
)
for bad_tag in "${invalid_det_tags[@]}"; do
    printf -v bad_quoted '%q' "$bad_tag"
    run_determine_block "branch" "main" "$bad_tag"
    assert_eq "1" "$DET_RC" "D5 invalid INPUT_TAG=$bad_quoted rejected"
    assert_file_empty "$DET_OUTPUT_FILE" "D5 invalid INPUT_TAG=$bad_quoted leaves GITHUB_OUTPUT empty"
done

# D6: tag-ref names that pass the allowlist but are invalid git refs
# are rejected by check-ref-format before GITHUB_OUTPUT is written.
for bad_tag_ref in 'v1.2.3.lock' 'v1.2.3.'; do
    run_determine_block "tag" "$bad_tag_ref" ""
    assert_eq "1" "$DET_RC" "D6 invalid tag ref $bad_tag_ref rejected"
    assert_file_empty "$DET_OUTPUT_FILE" "D6 invalid tag ref $bad_tag_ref leaves GITHUB_OUTPUT empty"
done

# D7: a tag ref still resolves to the tag name in the determine
# block (counterpart of B6c; publish intent is a job-gate concern,
# not a determine-block concern).
run_determine_block "tag" "v1.2.3" ""
assert_eq "0" "$DET_RC" "D7 tag ref determine exits 0"
assert_eq "tag=v1.2.3" "$DET_OUTPUT_TEXT" "D7 GITHUB_OUTPUT is tag=v1.2.3"

# D8: with REF_TYPE/REF_NAME/INPUT_TAG unset, determine fails with
# the No-release-tag error and writes nothing.
run_determine_block_unset
assert_eq "1" "$DET_RC" "D8 all-env-unset determine exits 1"
assert_file_empty "$DET_OUTPUT_FILE" "D8 GITHUB_OUTPUT stays empty"
assert_contains "No release tag" "$DET_OUT_TEXT" "D8 error mentions No release tag"

# D9: with no git on PATH a valid tag still fails at the git guard
# and writes nothing to GITHUB_OUTPUT.
run_determine_block_no_git
assert_eq "1" "$DET_RC" "D9 determine without git exits 1"
assert_file_empty "$DET_OUTPUT_FILE" "D9 GITHUB_OUTPUT stays empty"
assert_contains "git is required" "$DET_OUT_TEXT" "D9 error mentions git is required"

echo "== Verify provenance and Generate SHA256SUMS cases =="

# Fake `gh` shim, written by this test into the sandbox bin dir and
# put first on PATH only for the verify cases. Driven by env
# FAKE_GH_STATE pointing at a per-case state dir:
#   ref.json         stdout for GET git/ref/tags/* (absent -> HTTP 404)
#   tag-<sha>.json   stdout for GET git/tags/<sha> (absent -> HTTP 404)
#   getfail500       if present, GET ref fails with HTTP 500
#   create_mode      ok|fail403|race|lie for POST git/refs (default ok)
#   race_sha         sha written by the race mode (default 111...40)
#   release-by-tag.json  stdout for GET releases/tags/<tag> (absent -> 404)
#   releases-page<N>.json  stdout for GET releases (absent -> [])
#   assets-page<N>.json    stdout for GET releases/<id>/assets (absent -> [])
#   asset-<id>.bin         raw bytes for GET releases/assets/<id>
#                          (absent -> HTTP 404; requires the
#                          -H "Accept: application/octet-stream" pair)
#   relfail500     if present, any release-kind GET fails HTTP 500
#   listfail500    if present, only the releases list GET fails HTTP 500
# Every call is appended to calls.log as "<METHOD> <endpoint> <args>".
# Unknown arguments/endpoints/modes exit 99 so drift fails loudly.
mkdir -p "$FAKE_BIN"
cat > "$FAKE_GH" << 'FAKE_GH_EOF'
#!/usr/bin/env bash
state="${FAKE_GH_STATE:?FAKE_GH_STATE is required}"
orig_args="$*"
method="GET"
endpoint=""
field_sha=""
field_ref=""
has_accept=""
# Only the argument forms the workflow actually uses are supported:
# `api <endpoint>` (implicit GET), `api -X POST <endpoint>`, and
# separate-arg `-f k=v`. Anything else exits 99 so drift fails loudly.
while [ "$#" -gt 0 ]; do
    case "$1" in
        api)
            shift
            ;;
        -X)
            if [ "$#" -lt 2 ]; then
                echo "gh fake: $1 requires an argument" >&2
                exit 99
            fi
            method="$2"
            shift 2
            ;;
        -f)
            if [ "$#" -lt 2 ]; then
                echo "gh fake: $1 requires an argument" >&2
                exit 99
            fi
            case "$2" in
                sha=*) field_sha="${2#sha=}" ;;
                ref=*) field_ref="${2#ref=}" ;;
                *)
                    echo "gh fake: unsupported -f argument: $2" >&2
                    exit 99
                    ;;
            esac
            shift 2
            ;;
        -H)
            if [ "$#" -lt 2 ]; then
                echo "gh fake: $1 requires an argument" >&2
                exit 99
            fi
            if [ "$2" = "Accept: application/octet-stream" ]; then
                has_accept=1
            fi
            shift 2
            ;;
        -*)
            echo "gh fake: unsupported argument: $1" >&2
            exit 99
            ;;
        *)
            if [ -n "$endpoint" ]; then
                echo "gh fake: unexpected positional argument: $1" >&2
                exit 99
            fi
            endpoint="$1"
            shift
            ;;
    esac
done
endpoint="${endpoint#/}"
if [ -z "$endpoint" ]; then
    echo "gh fake: missing endpoint" >&2
    exit 99
fi
method="$(printf '%s' "$method" | tr '[:lower:]' '[:upper:]')"
mkdir -p "$state"
printf '%s %s %s\n' "$method" "$endpoint" "$orig_args" >> "$state/calls.log"
case "$method" in
    GET|POST) ;;
    *)
        echo "gh fake: unsupported method: $method" >&2
        exit 99
        ;;
esac
kind=""
if [[ "$endpoint" =~ /releases/[0-9]+/assets(\?.*)?$ ]]; then
    kind="list_assets"
else
    case "$endpoint" in
        */git/ref/tags/*) kind="get_ref" ;;
        */git/tags/*) kind="get_tag" ;;
        */git/refs) kind="post_refs" ;;
        */releases/assets/*) kind="asset_bytes" ;;
        */releases/tags/*) kind="by_tag" ;;
        */releases?*) kind="list_releases" ;;
        */releases) kind="list_releases" ;;
        *)
            echo "gh fake: unknown endpoint: $endpoint" >&2
            exit 99
            ;;
    esac
fi
if [ "$kind" = "post_refs" ] && [ "$method" != "POST" ]; then
    echo "gh fake: git/refs requires POST, got $method" >&2
    exit 99
fi
if [ "$kind" != "post_refs" ] && [ "$method" != "GET" ]; then
    echo "gh fake: $endpoint requires GET, got $method" >&2
    exit 99
fi
page="1"
# [?&] anchor (via a variable: bare & breaks the [[ =~ ]] parse): a bare
# page= would first match inside per_page=100.
page_re='[?&]page=([0-9]+)(&|$)'
if [[ "$endpoint" =~ $page_re ]]; then
    page=$((10#${BASH_REMATCH[1]}))
elif [[ "$endpoint" == *"?page="* || "$endpoint" == *"&page="* ]]; then
    echo "gh fake: bad page parameter: $endpoint" >&2
    exit 99
fi
json=""
case "$kind" in
    get_ref)
        if [ -f "$state/getfail500" ]; then
            echo "gh: Server Error (HTTP 500)" >&2
            exit 1
        fi
        if [ -f "$state/ref.json" ]; then
            json="$(cat "$state/ref.json")"
        else
            echo "gh: Not Found (HTTP 404)" >&2
            exit 1
        fi
        ;;
    get_tag)
        tag_sha="${endpoint##*/git/tags/}"
        if [ -f "$state/tag-$tag_sha.json" ]; then
            json="$(cat "$state/tag-$tag_sha.json")"
        else
            echo "gh: Not Found (HTTP 404)" >&2
            exit 1
        fi
        ;;
    post_refs)
        if [ -z "$field_sha" ]; then
            echo "gh fake: POST git/refs without a sha= field" >&2
            exit 99
        fi
        mode="ok"
        if [ -f "$state/create_mode" ]; then
            mode="$(cat "$state/create_mode" | tr -d '[:space:]')"
        fi
        case "$mode" in
            ok)
                printf '{"ref":"%s","object":{"sha":"%s","type":"commit"}}\n' "$field_ref" "$field_sha" > "$state/ref.json"
                json="$(cat "$state/ref.json")"
                ;;
            fail403)
                echo "gh: Resource not accessible by integration (HTTP 403)" >&2
                exit 1
                ;;
            race)
                race_sha="1111111111111111111111111111111111111111"
                if [ -f "$state/race_sha" ]; then
                    race_sha="$(cat "$state/race_sha" | tr -d '[:space:]')"
                fi
                printf '{"ref":"%s","object":{"sha":"%s","type":"commit"}}\n' "$field_ref" "$race_sha" > "$state/ref.json"
                echo "gh: Validation Failed (HTTP 422)" >&2
                exit 1
                ;;
            lie)
                json='{}'
                ;;
            *)
                echo "gh fake: unknown create_mode: $mode" >&2
                exit 99
                ;;
        esac
        ;;
    by_tag)
        if [ -f "$state/relfail500" ]; then
            echo "gh: Server Error (HTTP 500)" >&2
            exit 1
        fi
        if [ -f "$state/release-by-tag.json" ]; then
            json="$(cat "$state/release-by-tag.json")"
        else
            echo "gh: Not Found (HTTP 404)" >&2
            exit 1
        fi
        ;;
    list_releases)
        if [ -f "$state/relfail500" ]; then
            echo "gh: Server Error (HTTP 500)" >&2
            exit 1
        fi
        if [ -f "$state/listfail500" ]; then
            echo "gh: Server Error (HTTP 500)" >&2
            exit 1
        fi
        if [ -f "$state/releases-page$page.json" ]; then
            json="$(cat "$state/releases-page$page.json")"
        else
            json='[]'
        fi
        ;;
    list_assets)
        if [ -f "$state/relfail500" ]; then
            echo "gh: Server Error (HTTP 500)" >&2
            exit 1
        fi
        if [ -f "$state/assets-page$page.json" ]; then
            json="$(cat "$state/assets-page$page.json")"
        else
            json='[]'
        fi
        ;;
    asset_bytes)
        if [ "$has_accept" != "1" ]; then
            echo "gh fake: asset download requires -H Accept: application/octet-stream" >&2
            exit 99
        fi
        if [ -f "$state/relfail500" ]; then
            echo "gh: Server Error (HTTP 500)" >&2
            exit 1
        fi
        asset_id="${endpoint##*/releases/assets/}"
        asset_id="${asset_id%%\?*}"
        if [ -f "$state/asset-$asset_id.bin" ]; then
            cat "$state/asset-$asset_id.bin"
            exit 0
        fi
        echo "gh: Not Found (HTTP 404)" >&2
        exit 1
        ;;
esac
printf '%s\n' "$json"
FAKE_GH_EOF
chmod +x "$FAKE_GH"
if [ -x "$FAKE_GH" ]; then
    ok
else
    fail "fake gh shim is executable"
fi

# Real tarball templates for the verify cases: one archived from the
# fixture HEAD (embedded commit == HEAD_SHA) and one from the second
# fixture commit (embedded commit == HEAD2_SHA), both named with the
# expected tag prefix so only the embedded commit differs.
VERIFY_TAG="v1.2.3"
VERIFY_ASSET_NAME="${TARBALL_PREFIX}-${VERIFY_TAG}.tar.gz"
VERIFY_ASSET_GOOD="$SANDBOX/verify-good.tar.gz"
VERIFY_ASSET_OTHER="$SANDBOX/verify-other.tar.gz"
OTHER_COMMIT_SHA="2222222222222222222222222222222222222222"
TAG_OBJECT_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TAG_OBJECT_SHA_2="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
BLOB_SHA="3333333333333333333333333333333333333333"
git -C "$FIXTURE" archive --format=tar.gz --prefix="${TARBALL_PREFIX}-${VERIFY_TAG}/" --output="$VERIFY_ASSET_GOOD" "$HEAD_SHA"
git -C "$FIXTURE_HEAD" archive --format=tar.gz --prefix="${TARBALL_PREFIX}-${VERIFY_TAG}/" --output="$VERIFY_ASSET_OTHER" "$HEAD2_SHA"
if [ -f "$VERIFY_ASSET_GOOD" ]; then
    ok
else
    fail "verify good template tarball created"
fi
if [ -f "$VERIFY_ASSET_OTHER" ]; then
    ok
else
    fail "verify other-commit template tarball created"
fi

# V1: existing lightweight tag already at the expected commit.
setup_case_dir "v1"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "0" "$VERIFY_RC" "V1 existing lightweight tag at expected commit exits 0"
assert_file_contains "git/ref/tags/${VERIFY_TAG}" "$STATE_DIR/calls.log" "V1 resolved the tag via GET git/ref/tags"
assert_call_count "0" "POST" "V1 makes no POST create call"

# V2: existing lightweight tag at a different commit fails closed.
setup_case_dir "v2"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$OTHER_COMMIT_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V2 existing tag at different commit exits 1"
assert_call_count "0" "POST" "V2 makes no POST create call"

# V3: annotated tag peeling to the expected commit passes.
setup_case_dir "v3"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$TAG_OBJECT_SHA" "tag"
write_tag_state "$TAG_OBJECT_SHA" "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "0" "$VERIFY_RC" "V3 annotated tag peeling to expected commit exits 0"
assert_call_count "0" "POST" "V3 makes no POST create call"

# V4: annotated tag peeling to a different commit fails.
setup_case_dir "v4"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$TAG_OBJECT_SHA" "tag"
write_tag_state "$TAG_OBJECT_SHA" "$OTHER_COMMIT_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V4 annotated tag peeling to different commit exits 1"
assert_call_count "0" "POST" "V4 makes no POST create call"

# V5: nested annotated tags (tag -> tag -> commit) peel to expected.
setup_case_dir "v5"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$TAG_OBJECT_SHA" "tag"
write_tag_state "$TAG_OBJECT_SHA" "$TAG_OBJECT_SHA_2" "tag"
write_tag_state "$TAG_OBJECT_SHA_2" "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "0" "$VERIFY_RC" "V5 nested tag peeling to expected commit exits 0"
assert_call_count "0" "POST" "V5 makes no POST create call"

# V6: peeling that ends at a non-commit (blob) fails.
setup_case_dir "v6"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$TAG_OBJECT_SHA" "tag"
write_tag_state "$TAG_OBJECT_SHA" "$BLOB_SHA" "blob"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V6 tag peeling to a blob exits 1"
assert_call_count "0" "POST" "V6 makes no POST create call"

# V7: missing tag is created at EXPECTED_COMMIT, then re-read.
setup_case_dir "v7"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "0" "$VERIFY_RC" "V7 missing tag created at expected commit exits 0"
assert_call_count "1" "POST" "V7 POSTs the create exactly once"
assert_file_contains "sha=${HEAD_SHA}" "$STATE_DIR/calls.log" "V7 POST creates the ref at EXPECTED_COMMIT"
assert_file_contains "ref=refs/tags/${VERIFY_TAG}" "$STATE_DIR/calls.log" "V7 POST creates the ref for the requested tag"
assert_call_count_at_least "2" "git/ref/tags/${VERIFY_TAG}" "V7 re-resolves the ref after creating it"

# V8: missing tag, create forbidden (403) fails closed.
setup_case_dir "v8"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
printf '%s\n' "fail403" > "$STATE_DIR/create_mode"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V8 missing tag with 403 create exits 1"
assert_call_count "1" "POST" "V8 attempted the POST create exactly once"

# V9: missing tag, create raced by a different ref appearing (422).
setup_case_dir "v9"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
printf '%s\n' "race" > "$STATE_DIR/create_mode"
printf '%s\n' "$OTHER_COMMIT_SHA" > "$STATE_DIR/race_sha"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V9 missing tag lost create race to a different commit exits 1"
assert_call_count "1" "POST" "V9 attempted the POST create exactly once"

# V10: missing tag, create claims success but writes nothing (lie);
# the authoritative re-read still finds no ref, so it must fail.
setup_case_dir "v10"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
printf '%s\n' "lie" > "$STATE_DIR/create_mode"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V10 missing tag with lying create exits 1"
assert_call_count "1" "POST" "V10 attempted the POST create exactly once"

# V11: GET failure other than 404 (500) fails without any create POST.
setup_case_dir "v11"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
: > "$STATE_DIR/getfail500"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V11 GET ref HTTP 500 exits 1"
assert_call_count "0" "POST" "V11 makes no POST create call on HTTP 500"

# V12: expected asset missing from release-assets/ fails.
setup_case_dir "v12"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V12 missing expected asset exits 1"

# V13: asset whose embedded commit differs from EXPECTED_COMMIT fails.
setup_case_dir "v13"
cp -- "$VERIFY_ASSET_OTHER" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V13 embedded commit mismatch exits 1"

# V14a: an extra regular file next to the expected asset fails.
setup_case_dir "v14-extra"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
printf '%s\n' "extra" > "$CASE_DIR/release-assets/extra.txt"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V14 extra file in release-assets exits 1"

# V14b: an extra dotfile next to the expected asset also fails.
setup_case_dir "v14-dotfile"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
printf '%s\n' "hidden" > "$CASE_DIR/release-assets/.hidden"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V14 extra dotfile in release-assets exits 1"

# V15: non-hex EXPECTED_COMMIT is rejected before any API call.
setup_case_dir "v15"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "xyz-not-hex"
assert_eq "1" "$VERIFY_RC" "V15 non-hex EXPECTED_COMMIT exits 1"
assert_file_empty "$STATE_DIR/calls.log" "V15 makes no gh calls for invalid EXPECTED_COMMIT"

# V16: a tag that fails check-ref-format is rejected before any API.
setup_case_dir "v16"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/${TARBALL_PREFIX}-v1.2.3.lock.tar.gz"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "v1.2.3.lock" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V16 invalid tag ref exits 1"
assert_file_empty "$STATE_DIR/calls.log" "V16 makes no gh calls for invalid tag ref"

# V17: a large (>1MiB incompressible) asset still verifies. Regression
# for the embedded-commit SIGPIPE blocker: piping `gzip -dc` into
# `git get-tar-commit-id` (which exits after the pax header) makes
# gzip die with SIGPIPE (141) under pipefail on multi-megabyte input.
# The two-step decompress-to-tempfile form must exit 0 here.
FIXTURE_BIG="$SANDBOX/fixture-big"
VERIFY_ASSET_BIG="$SANDBOX/verify-big.tar.gz"
make_fixture "$FIXTURE_BIG"
head -c 2097152 /dev/urandom > "$FIXTURE_BIG/big.bin"
git -C "$FIXTURE_BIG" add big.bin
GIT_AUTHOR_DATE="2020-01-03T00:00:00+00:00" \
    GIT_COMMITTER_DATE="2020-01-03T00:00:00+00:00" \
    git -C "$FIXTURE_BIG" -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m "big fixture commit"
BIG_HEAD_SHA="$(git -C "$FIXTURE_BIG" rev-parse HEAD)"
git -C "$FIXTURE_BIG" archive --format=tar.gz --prefix="${TARBALL_PREFIX}-${VERIFY_TAG}/" --output="$VERIFY_ASSET_BIG" "$BIG_HEAD_SHA"
if [ -f "$VERIFY_ASSET_BIG" ]; then
    ok
else
    fail "V17 big template tarball created"
fi
setup_case_dir "v17"
cp -- "$VERIFY_ASSET_BIG" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$BIG_HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$BIG_HEAD_SHA"
assert_eq "0" "$VERIFY_RC" "V17 large asset exits 0"
verify_out="$(cat "$VERIFY_LOG")"
assert_contains "Verified ${VERIFY_TAG} -> ${BIG_HEAD_SHA}" "$verify_out" "V17 output contains Verified line"

# V18: a truncated/corrupt gzip asset fails closed at the decompress
# step, with an ::error:: and no Verified line.
setup_case_dir "v18"
head -c 64 -- "$VERIFY_ASSET_GOOD" > "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V18 corrupt asset exits 1"
verify_out="$(cat "$VERIFY_LOG")"
assert_contains "::error::" "$verify_out" "V18 output contains ::error::"
assert_contains "Failed to decompress" "$verify_out" "V18 error reports failed decompress"
assert_not_contains "Verified " "$verify_out" "V18 output has no Verified line"

# V19: valid gzip of non-tar content fails closed at the embedded
# commit step, with an ::error:: and no Verified line.
setup_case_dir "v19"
printf '%s\n' "plain text, not a tar archive" | gzip -c > "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V19 valid-gzip non-tar asset exits 1"
verify_out="$(cat "$VERIFY_LOG")"
assert_contains "::error::" "$verify_out" "V19 output contains ::error::"
assert_contains "does not embed a git commit id" "$verify_out" "V19 error reports missing embedded commit id"
assert_not_contains "Verified " "$verify_out" "V19 output has no Verified line"

# V20: a ref object sha containing a newline followed by a forged
# workflow command must not forge a column-0 ::error:: line when the
# non-commit error renders it; the sha is %q-escaped mid-line. The
# %s argument keeps the backslash-n as a JSON escape in ref.json, so
# jq decodes the sha to a real newline at runtime.
setup_case_dir "v20"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
printf '{"ref":"refs/tags/%s","object":{"sha":"%s","type":"blob"}}\n' "$VERIFY_TAG" 'abc123\n::error::FORGED_LINE' > "$STATE_DIR/ref.json"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V20 tag pointing to blob with forged-line sha exits 1"
verify_out="$(cat "$VERIFY_LOG")"
assert_not_matches '^::error::FORGED_LINE' "$verify_out" "V20 output has no column-0 forged ::error:: line"
assert_contains 'FORGED_LINE' "$verify_out" "V20 output contains escaped FORGED_LINE rendering"

# V21: a crafted pax comment embedding a newline plus a forged
# workflow command must fail the embedded-commit hex validation
# without forging a column-0 ::error:: line; the %q rendering keeps
# the forged text mid-line. The uncompressed tar's 40-byte comment
# value is patched in place (same length) at the offset of
# "comment=$HEAD_SHA", then gzipped under the expected asset name.
setup_case_dir "v21"
verify_uncompressed="$CASE_DIR/good.tar"
git -C "$FIXTURE" archive --format=tar --prefix="${TARBALL_PREFIX}-${VERIFY_TAG}/" --output="$verify_uncompressed" "$HEAD_SHA"
patch_offset="$(grep -abo "comment=${HEAD_SHA}" "$verify_uncompressed" | cut -d: -f1)"
forged_value="$(printf 'abc\n::error::FORGED_LINE')"
while [ "${#forged_value}" -lt 40 ]; do
    forged_value="${forged_value}x"
done
printf '%s' "$forged_value" | dd of="$verify_uncompressed" conv=notrunc bs=1 seek="$((patch_offset + 8))" 2> /dev/null
gzip -c -- "$verify_uncompressed" > "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V21 crafted pax comment with forged line exits 1"
verify_out="$(cat "$VERIFY_LOG")"
assert_not_matches '^::error::FORGED_LINE' "$verify_out" "V21 output has no column-0 forged ::error:: line"
assert_contains 'FORGED_LINE' "$verify_out" "V21 output contains escaped FORGED_LINE rendering"
assert_contains 'not a valid commit id' "$verify_out" "V21 error reports embedded commit is not a valid commit id"

# V22: a corrupt asset with a missing tag must fail on the local
# payload checks before any tag creation: no POST (and no Verified
# line), proving local checks precede tag resolution/creation.
setup_case_dir "v22"
head -c 64 -- "$VERIFY_ASSET_GOOD" > "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_verify_block "$VERIFY_TAG" "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V22 missing tag with corrupt asset exits 1"
assert_call_count "0" "POST" "V22 makes no POST create call when asset is corrupt"
verify_out="$(cat "$VERIFY_LOG")"
assert_not_contains "Verified " "$verify_out" "V22 output has no Verified line"

# V23: a tag that passes check-ref-format but fails the allowlist
# (v1/2) is rejected by the Verify regex mirror before any gh call.
setup_case_dir "v23"
cp -- "$VERIFY_ASSET_GOOD" "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_ref_state "$HEAD_SHA" "commit"
run_verify_block 'v1/2' "$HEAD_SHA"
assert_eq "1" "$VERIFY_RC" "V23 tag failing allowlist exits 1"
assert_file_empty "$STATE_DIR/calls.log" "V23 makes no gh calls for tag failing allowlist"
verify_out="$(cat "$VERIFY_LOG")"
assert_contains 'Invalid release tag' "$verify_out" "V23 error reports invalid release tag"

# G-N1: expected asset present -> exactly its bare-filename hash line,
# and the generated file verifies with sha256sum -c.
setup_case_dir "g-n1"
printf '%s\n' "fixture tarball content" > "$CASE_DIR/release-assets/${TARBALL_PREFIX}-v1.2.3.tar.gz"
run_generate_block "v1.2.3"
assert_eq "0" "$GEN_RC" "G-N1 expected asset present exits 0"
gen_sums="$CASE_DIR/release-assets/SHA256SUMS.txt"
if [ -f "$gen_sums" ]; then
    ok
else
    fail "G-N1 SHA256SUMS.txt created"
fi
gen_line_count=0
if [ -f "$gen_sums" ]; then
    gen_line_count="$(awk 'END {print NR}' "$gen_sums")"
fi
assert_eq "1" "$gen_line_count" "G-N1 SHA256SUMS.txt has exactly one line"
assert_file_contains "${TARBALL_PREFIX}-v1.2.3.tar.gz" "$gen_sums" "G-N1 SHA256SUMS.txt names the expected tarball"
assert_file_not_contains 'release-assets/' "$gen_sums" "G-N1 SHA256SUMS.txt uses the bare filename"
gen_check_rc=0
(
    cd "$CASE_DIR/release-assets" || exit 99
    sha256sum -c SHA256SUMS.txt > /dev/null 2>&1
) || gen_check_rc=$?
assert_eq "0" "$gen_check_rc" "G-N1 sha256sum -c verifies the generated SHA256SUMS.txt"

# G-N2: expected asset missing -> fail, and no SHA256SUMS.txt created.
setup_case_dir "g-n2"
run_generate_block "v1.2.3"
assert_eq "1" "$GEN_RC" "G-N2 expected asset missing exits 1"
gen_sums="$CASE_DIR/release-assets/SHA256SUMS.txt"
if [ -e "$gen_sums" ]; then
    fail "G-N2 creates no SHA256SUMS.txt"
else
    ok
fi

# G-N3: extra files alongside the expected asset are not hashed (the
# sole-entry rule is the verify step's job, by design).
setup_case_dir "g-n3"
printf '%s\n' "fixture tarball content" > "$CASE_DIR/release-assets/${TARBALL_PREFIX}-v1.2.3.tar.gz"
printf '%s\n' "extra" > "$CASE_DIR/release-assets/extra.txt"
run_generate_block "v1.2.3"
assert_eq "0" "$GEN_RC" "G-N3 extra file alongside expected asset exits 0"
gen_sums="$CASE_DIR/release-assets/SHA256SUMS.txt"
gen_line_count=0
if [ -f "$gen_sums" ]; then
    gen_line_count="$(awk 'END {print NR}' "$gen_sums")"
fi
assert_eq "1" "$gen_line_count" "G-N3 SHA256SUMS.txt still has exactly one line"
assert_file_contains "${TARBALL_PREFIX}-v1.2.3.tar.gz" "$gen_sums" "G-N3 SHA256SUMS.txt names only the expected tarball"
assert_file_not_contains 'extra.txt' "$gen_sums" "G-N3 SHA256SUMS.txt does not hash the extra file"

# G-N4: tarball named for a different tag only -> expected missing.
setup_case_dir "g-n4"
printf '%s\n' "fixture tarball content" > "$CASE_DIR/release-assets/${TARBALL_PREFIX}-v9.9.9.tar.gz"
run_generate_block "v1.2.3"
assert_eq "1" "$GEN_RC" "G-N4 tarball for a different tag exits 1"
gen_sums="$CASE_DIR/release-assets/SHA256SUMS.txt"
if [ -e "$gen_sums" ]; then
    fail "G-N4 creates no SHA256SUMS.txt"
else
    ok
fi

echo "== Pre-upload existing release asset cases =="

# A1: no existing release (by-tag 404, list empty) -> publish will create it.
setup_precheck_case "a1"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A1 no existing release exits 0"
assert_contains "No existing release for ${VERIFY_TAG}; publish will create it" "$PRE_OUT_TEXT" "A1 reports publish will create the release"
assert_file_contains "releases/tags/${VERIFY_TAG}" "$STATE_DIR/calls.log" "A1 resolves the release by tag first"
assert_file_contains 'releases?per_page=100&page=1' "$STATE_DIR/calls.log" "A1 falls back to the releases list on 404"

# A2: release exists, neither expected asset present -> both will upload.
setup_precheck_case "a2"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
write_assets_page 1 '[]'
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A2 release with neither asset exits 0"
assert_contains "existing asset ${VERIFY_ASSET_NAME} absent; publish will upload it" "$PRE_OUT_TEXT" "A2 reports tarball absent"
assert_contains "existing asset SHA256SUMS.txt absent; publish will upload it" "$PRE_OUT_TEXT" "A2 reports sums absent"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A2 reports success line"

# A3: tarball only, digest matches -> ok, no download.
setup_precheck_case "a3"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A3 tarball-only digest match exits 0"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A3 reports success line"
assert_file_not_contains 'releases/assets/' "$STATE_DIR/calls.log" "A3 makes no asset download on the digest path"

# A4: tarball only, digest mismatches -> abort, no download.
setup_precheck_case "a4"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_OTHER_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A4 tarball-only digest mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A4 reports the digest mismatch"
assert_not_contains "post-upload verification failed" "$PRE_OUT_TEXT" "A4 pre-check does not use the post-upload failure hint"
assert_file_not_contains 'releases/assets/' "$STATE_DIR/calls.log" "A4 makes no asset download on the digest path"

# A5: SHA256SUMS only, digest matches -> ok, no download.
setup_precheck_case "a5"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A5 sums-only digest match exits 0"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A5 reports success line"
assert_file_not_contains 'releases/assets/' "$STATE_DIR/calls.log" "A5 makes no asset download on the digest path"

# A6: SHA256SUMS only, digest mismatches -> abort.
setup_precheck_case "a6"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_OTHER_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A6 sums-only digest mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A6 reports the digest mismatch"

# A7: both assets, digests match -> ok.
setup_precheck_case "a7"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A7 both digest match exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A7 reports success line"

# A8: both assets, tarball digest mismatches -> abort.
setup_precheck_case "a8"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_OTHER_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A8 both present tarball mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A8 reports the digest mismatch"

# A9: both assets, sums digest mismatches -> abort.
setup_precheck_case "a9"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_OTHER_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A9 both present sums mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A9 reports the digest mismatch"

# A10: both assets, both digests mismatch -> abort.
setup_precheck_case "a10"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_OTHER_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_OTHER_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A10 both mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A10 reports the digest mismatch"

# A11: tarball only, null digest, downloaded bytes match -> ok.
setup_precheck_case "a11"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "null")"
write_assets_page 1 "[${pre_entry_a}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A11 tarball-only null digest bytes match exits 0"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A11 reports success line"
assert_file_contains 'releases/assets/101' "$STATE_DIR/calls.log" "A11 downloads the tarball asset"

# A12: tarball only, null digest, downloaded bytes mismatch -> abort.
setup_precheck_case "a12"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_OTHER_TAR_SIZE" "null")"
write_assets_page 1 "[${pre_entry_a}]"
write_asset_bytes 101 "$VERIFY_ASSET_OTHER"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A12 tarball-only null digest bytes mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A12 reports the digest mismatch"
assert_file_contains 'releases/assets/101' "$STATE_DIR/calls.log" "A12 downloads the tarball asset"

# A13: sums only, null digest, downloaded bytes match -> ok.
setup_precheck_case "a13"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "null")"
write_assets_page 1 "[${pre_entry_a}]"
write_asset_bytes 102 "$CASE_DIR/release-assets/SHA256SUMS.txt"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A13 sums-only null digest bytes match exits 0"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A13 reports success line"
assert_file_contains 'releases/assets/102' "$STATE_DIR/calls.log" "A13 downloads the sums asset"

# A14: both null digest, downloaded bytes match -> ok, two downloads.
setup_precheck_case "a14"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "null")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "null")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_asset_bytes 102 "$CASE_DIR/release-assets/SHA256SUMS.txt"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A14 both null digest bytes match exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A14 reports success line"
assert_call_count "2" "releases/assets/" "A14 downloads both assets"

# A15: both null digest, sums bytes mismatch -> abort after two downloads.
setup_precheck_case "a15"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
printf '%s\n' "stale sums" > "$CASE_DIR/stale-sums.txt"
pre_stale_size="$(file_size "$CASE_DIR/stale-sums.txt")"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "null")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$pre_stale_size" "null")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_asset_bytes 102 "$CASE_DIR/stale-sums.txt"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A15 both null digest sums bytes mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A15 reports the digest mismatch"
assert_call_count "2" "releases/assets/" "A15 downloads both assets before aborting"

# A16: null digest, asset bytes absent (download 404) -> unverifiable abort.
setup_precheck_case "a16"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "null")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A16 missing asset bytes exits 1"
assert_contains "could not verify" "$PRE_OUT_TEXT" "A16 reports it could not verify"
assert_not_contains "post-upload verification failed" "$PRE_OUT_TEXT" "A16 pre-check does not use the post-upload failure hint"

# A17: null digest, truncated download (size field larger than bytes) -> abort.
setup_precheck_case "a17"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$((PRE_TAR_SIZE + 10))" "null")"
write_assets_page 1 "[${pre_entry_a}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A17 truncated download exits 1"
assert_contains "could not verify" "$PRE_OUT_TEXT" "A17 reports it could not verify"
assert_not_contains "post-upload verification failed" "$PRE_OUT_TEXT" "A17 pre-check does not use the post-upload failure hint"

# A18: malformed digest falls back to download; bytes match -> ok.
setup_precheck_case "a18"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "md5:abc")"
write_assets_page 1 "[${pre_entry_a}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A18 malformed digest with matching bytes exits 0"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A18 reports success line"
assert_file_contains 'releases/assets/101' "$STATE_DIR/calls.log" "A18 downloads the tarball asset"

# A19: uppercase hex digest matches case-insensitively -> ok, no download.
setup_precheck_case "a19"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_upper="$(printf '%s' "$PRE_LOCAL_TAR_SHA" | tr '[:lower:]' '[:upper:]')"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$pre_upper")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A19 uppercase digest match exits 0"
assert_contains "Present existing release assets for ${VERIFY_TAG} match local files; missing assets will be uploaded by publish" "$PRE_OUT_TEXT" "A19 reports success line"
assert_file_not_contains 'releases/assets/' "$STATE_DIR/calls.log" "A19 makes no asset download on the digest path"

# A20: by-tag 404, list finds a draft release, tarball digest mismatches.
setup_precheck_case "a20"
write_releases_page 1 "[$(make_release_json 55 "$VERIFY_TAG" true false)]"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_OTHER_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A20 draft via list with tarball mismatch exits 1"
assert_contains "does not match" "$PRE_OUT_TEXT" "A20 reports the digest mismatch"
assert_file_contains 'releases?per_page=100&page=1' "$STATE_DIR/calls.log" "A20 falls back to the releases list"

# A21: by-tag 404, list finds a draft release, both digests match -> ok.
setup_precheck_case "a21"
write_releases_page 1 "[$(make_release_json 55 "$VERIFY_TAG" true false)]"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A21 draft via list with both match exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A21 reports success line"

# A22: by-tag hit with both digests matching -> ok, list never called.
setup_precheck_case "a22"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A22 by-tag hit both match exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A22 reports success line"
assert_file_not_contains 'releases?per_page' "$STATE_DIR/calls.log" "A22 never calls the releases list"

# A23: by-tag HTTP 500 -> abort without list fallback.
setup_precheck_case "a23"
: > "$STATE_DIR/relfail500"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A23 by-tag HTTP 500 exits 1"
assert_contains '(HTTP 500)' "$PRE_OUT_TEXT" "A23 surfaces the HTTP 500"
assert_file_not_contains 'releases?per_page' "$STATE_DIR/calls.log" "A23 never calls the releases list"

# A24: by-tag 404, then list HTTP 500 -> abort.
setup_precheck_case "a24"
: > "$STATE_DIR/listfail500"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A24 list HTTP 500 exits 1"
assert_contains '(HTTP 500)' "$PRE_OUT_TEXT" "A24 surfaces the HTTP 500"
assert_file_contains 'releases?per_page=100&page=1' "$STATE_DIR/calls.log" "A24 attempts the releases list"

# A25: target release only on list page 2 (page 1 is a full page) -> ok.
setup_precheck_case "a25"
pre_dummy="$(jq -cn '[range(100) | {id: (1000 + .), tag_name: ("v0.0.\(.)"), draft: false, prerelease: false}]')"
write_releases_page 1 "$pre_dummy"
write_releases_page 2 "[$(make_release_json 77 "$VERIFY_TAG" false false)]"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A25 page-2 target release exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A25 reports success line"
assert_file_contains 'releases?per_page=100&page=2' "$STATE_DIR/calls.log" "A25 scans list page 2"

# A26: list page has draft id 9 then draft id 3 -> lowest id (3) is picked.
setup_precheck_case "a26"
write_releases_page 1 "[$(make_release_json 9 "$VERIFY_TAG" true false),$(make_release_json 3 "$VERIFY_TAG" true false)]"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A26 canonical lowest-id draft exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A26 reports success line"
assert_file_contains 'releases/3/assets' "$STATE_DIR/calls.log" "A26 fetches assets from the lowest-id release"
assert_file_not_contains 'releases/9/assets' "$STATE_DIR/calls.log" "A26 does not fetch assets from release 9"

# A27: asset state is not uploaded (open) -> abort even on digest match.
setup_precheck_case "a27"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "open" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A27 non-uploaded state exits 1"
assert_contains "not uploaded" "$PRE_OUT_TEXT" "A27 reports the non-uploaded state"
assert_contains "::error::" "$PRE_OUT_TEXT" "A27 emits an ::error:: for the bad state"

# A28: duplicate exact-name assets -> abort.
setup_precheck_case "a28"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 103 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A28 duplicate assets exit 1"
assert_contains "duplicate" "$PRE_OUT_TEXT" "A28 reports the duplicate assets"

# A29: label-shadow (other name, label == expected tarball) -> abort.
setup_precheck_case "a29"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "evil.tar.gz" "$VERIFY_ASSET_NAME" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A29 label-shadow exits 1"
assert_contains "label-shadow" "$PRE_OUT_TEXT" "A29 reports the label-shadow"
assert_contains "delete BOTH assets" "$PRE_OUT_TEXT" "A29 generic precheck error includes the delete-both-assets recovery"
assert_not_contains "post-upload verification failed" "$PRE_OUT_TEXT" "A29 pre-check does not use the post-upload failure hint"

# A30: tag failing the allowlist is rejected before any API call.
setup_precheck_case "a30"
run_precheck_block 'v1/2'
assert_eq "1" "$PRE_RC" "A30 invalid TAG exits 1"
assert_contains 'Invalid release tag' "$PRE_OUT_TEXT" "A30 error reports invalid release tag"
assert_file_empty "$STATE_DIR/calls.log" "A30 makes no gh calls for invalid TAG"

# A31: empty TAG is rejected before any API call.
setup_precheck_case "a31"
run_precheck_block ""
assert_eq "1" "$PRE_RC" "A31 empty TAG exits 1"
assert_file_empty "$STATE_DIR/calls.log" "A31 makes no gh calls for empty TAG"

# A32: GH_TOKEN unset is rejected before any API call.
setup_precheck_case "a32"
run_precheck_block "$VERIFY_TAG" "unset-token"
assert_eq "1" "$PRE_RC" "A32 unset GH_TOKEN exits 1"
assert_file_empty "$STATE_DIR/calls.log" "A32 makes no gh calls without GH_TOKEN"

# A33: missing local SHA256SUMS.txt is rejected before any API call.
setup_precheck_case "a33"
rm -- "$CASE_DIR/release-assets/SHA256SUMS.txt"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A33 missing local sums exits 1"
assert_file_empty "$STATE_DIR/calls.log" "A33 makes no gh calls without local sums"

# A34: tampered local SHA256SUMS.txt is rejected before any API call.
setup_precheck_case "a34"
printf '%s\n' "0000000000000000000000000000000000000000000000000000000000000000  ${VERIFY_ASSET_NAME}" > "$CASE_DIR/release-assets/SHA256SUMS.txt"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A34 tampered local sums exits 1"
assert_file_empty "$STATE_DIR/calls.log" "A34 makes no gh calls with tampered sums"

# A35: by-tag returns non-JSON -> abort, no list fallback.
setup_precheck_case "a35"
write_release_by_tag 'not json'
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A35 non-JSON by-tag response exits 1"
assert_contains "::error::" "$PRE_OUT_TEXT" "A35 emits an ::error:: for the bad response"
assert_file_not_contains 'releases?per_page' "$STATE_DIR/calls.log" "A35 never calls the releases list"

# A36: assets response is not an array -> abort.
setup_precheck_case "a36"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
write_assets_page 1 '{"id":101}'
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A36 non-array assets response exits 1"
assert_contains "not a JSON array" "$PRE_OUT_TEXT" "A36 reports the non-array assets response"

# A37: missing local tarball is rejected before any API call.
setup_precheck_case "a37"
rm -- "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_precheck_block "$VERIFY_TAG"
assert_eq "1" "$PRE_RC" "A37 missing local tarball exits 1"
assert_file_empty "$STATE_DIR/calls.log" "A37 makes no gh calls without local tarball"

# A38: a tag literally named "assets" resolves by-tag (the fake gh must
# not dispatch releases/tags/assets as a list-assets call); both match.
setup_precheck_case "a38" "assets"
pre_asset_assets="${TARBALL_PREFIX}-assets.tar.gz"
write_release_by_tag "$(make_release_json 43 "assets" false false)"
pre_entry_a="$(make_asset_entry 101 "$pre_asset_assets" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "assets"
assert_eq "0" "$PRE_RC" "A38 tag named assets exits 0"
assert_contains "Existing release asset ${pre_asset_assets} matches local file" "$PRE_OUT_TEXT" "A38 reports tarball matches"
assert_contains "Existing release assets for assets match local files" "$PRE_OUT_TEXT" "A38 reports success line"
assert_file_contains 'releases/tags/assets' "$STATE_DIR/calls.log" "A38 resolves the release by tag"
assert_file_contains 'releases/43/assets' "$STATE_DIR/calls.log" "A38 fetches assets from the by-tag release"

# A39: the release assets span two pages: page 1 is a full page of 100
# unrelated assets (forcing a second fetch), page 2 holds both expected
# assets with matching digests. The verifier must not stop at page 1.
setup_precheck_case "a39"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_junk_assets="$(jq -cn '[range(100) as $i | {id: (2000 + $i), name: ("junk-\($i).bin"), label: "", state: "uploaded", size: 1, digest: ("sha256:" + ("0" * 64))}]')"
write_assets_page 1 "$pre_junk_assets"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 2 "[${pre_entry_a},${pre_entry_b}]"
run_precheck_block "$VERIFY_TAG"
assert_eq "0" "$PRE_RC" "A39 assets on page 2 after 100 junk assets exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$PRE_OUT_TEXT" "A39 reports success line"
assert_file_contains 'releases/42/assets?per_page=100&page=1' "$STATE_DIR/calls.log" "A39 fetches assets page 1"
assert_file_contains 'releases/42/assets?per_page=100&page=2' "$STATE_DIR/calls.log" "A39 fetches assets page 2"

echo "== Post-upload published release asset cases =="

# P1: no release after upload (by-tag 404, list empty) -> fail, because
# publish should have created it and the post-check must prove it.
setup_precheck_case "p1"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P1 no release after upload exits 1"
assert_contains "not found after upload" "$POST_OUT_TEXT" "P1 reports the release is missing after upload"

# P2: only the tarball is present (digest matches) -> fail: both assets
# are required after upload, with delete-BOTH recovery guidance.
setup_precheck_case "p2"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P2 tarball-only after upload exits 1"
assert_contains "Expected release asset 'SHA256SUMS.txt' missing from release" "$POST_OUT_TEXT" "P2 reports the sums asset missing from the release by name"
assert_contains "missing from release" "$POST_OUT_TEXT" "P2 reports the sums asset missing from the release"
assert_contains "delete BOTH assets" "$POST_OUT_TEXT" "P2 offers delete-BOTH-assets recovery"

# P3: only SHA256SUMS.txt is present (digest matches) -> fail.
setup_precheck_case "p3"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P3 sums-only after upload exits 1"
assert_contains "Expected release asset '${VERIFY_ASSET_NAME}' missing from release" "$POST_OUT_TEXT" "P3 reports the tarball missing from the release by name"
assert_contains "missing from release" "$POST_OUT_TEXT" "P3 reports the tarball missing from the release"

# P4: both assets present with matching digests -> post-check passes.
setup_precheck_case "p4"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "0" "$POST_RC" "P4 both digest match after upload exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$POST_OUT_TEXT" "P4 reports success line"

# P5: both assets have null digests, downloaded bytes match -> pass,
# with exactly two asset downloads.
setup_precheck_case "p5"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "null")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "null")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
write_asset_bytes 102 "$CASE_DIR/release-assets/SHA256SUMS.txt"
run_postcheck_block "$VERIFY_TAG"
assert_eq "0" "$POST_RC" "P5 both null digest bytes match after upload exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$POST_OUT_TEXT" "P5 reports success line"
assert_call_count "2" "releases/assets/" "P5 downloads both assets"

# P6: both present, SHA256SUMS.txt digest mismatches -> fail.
setup_precheck_case "p6"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_OTHER_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P6 sums digest mismatch after upload exits 1"
assert_contains "does not match" "$POST_OUT_TEXT" "P6 reports the digest mismatch"
assert_contains "post-upload verification failed: the release may already contain assets" "$POST_OUT_TEXT" "P6 post-upload hint labels the failure and warns the release may already contain assets"

# P7: both present, tarball digest mismatches -> fail.
setup_precheck_case "p7"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_OTHER_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P7 tarball digest mismatch after upload exits 1"
assert_contains "does not match" "$POST_OUT_TEXT" "P7 reports the digest mismatch"
assert_contains "post-upload verification failed: the release may already contain assets" "$POST_OUT_TEXT" "P7 post-upload hint labels the failure and warns the release may already contain assets"

# P8: null digest, truncated download (size field larger than bytes) ->
# fail through the generic unverifiable path, which still offers the
# delete-BOTH recovery.
setup_precheck_case "p8"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$((PRE_TAR_SIZE + 10))" "null")"
write_assets_page 1 "[${pre_entry_a}]"
write_asset_bytes 101 "$CASE_DIR/release-assets/$VERIFY_ASSET_NAME"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P8 truncated download after upload exits 1"
assert_contains "could not verify" "$POST_OUT_TEXT" "P8 reports it could not verify the asset"
assert_contains "delete BOTH assets" "$POST_OUT_TEXT" "P8 generic error includes delete-BOTH recovery"
assert_contains "post-upload verification failed" "$POST_OUT_TEXT" "P8 post-upload hint labels the failure"

# P9: by-tag 404, draft release found via list, both digests match ->
# the post-check still fails: Publish reported success, so a draft means
# the release was never actually accepted/published (the pre-check keeps
# accepting drafts, A21).
setup_precheck_case "p9"
write_releases_page 1 "[$(make_release_json 55 "$VERIFY_TAG" true false)]"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P9 draft via list after upload exits 1"
assert_contains "Release ${VERIFY_TAG} is still a draft after upload (Publish reported success); refusing to accept it" "$POST_OUT_TEXT" "P9 reports draft rejection with the required message"
assert_file_contains 'releases?per_page=100&page=1' "$STATE_DIR/calls.log" "P9 falls back to the releases list"
assert_file_not_contains 'releases/55/assets' "$STATE_DIR/calls.log" "P9 rejects the draft before fetching its assets"

# P9b: by-tag 404, non-draft release found via list, both digests match ->
# post-check passes (the list-fallback success path still works).
setup_precheck_case "p9b"
write_releases_page 1 "[$(make_release_json 55 "$VERIFY_TAG" false false)]"
pre_entry_a="$(make_asset_entry 101 "$VERIFY_ASSET_NAME" "" "uploaded" "$PRE_TAR_SIZE" "sha256:$PRE_LOCAL_TAR_SHA")"
pre_entry_b="$(make_asset_entry 102 "SHA256SUMS.txt" "" "uploaded" "$PRE_LOCAL_SUMS_SIZE" "sha256:$PRE_LOCAL_SUMS_SHA")"
write_assets_page 1 "[${pre_entry_a},${pre_entry_b}]"
run_postcheck_block "$VERIFY_TAG"
assert_eq "0" "$POST_RC" "P9b non-draft via list both match after upload exits 0"
assert_contains "Existing release assets for ${VERIFY_TAG} match local files" "$POST_OUT_TEXT" "P9b reports success line"
assert_file_contains 'releases/55/assets' "$STATE_DIR/calls.log" "P9b fetches assets from the release id"

# P10: release exists but its asset list is empty -> fail on the first
# expected asset (the tarball).
setup_precheck_case "p10"
write_release_by_tag "$(make_release_json 42 "$VERIFY_TAG" false false)"
write_assets_page 1 '[]'
run_postcheck_block "$VERIFY_TAG"
assert_eq "1" "$POST_RC" "P10 empty release assets after upload exits 1"
assert_contains "Expected release asset '${VERIFY_ASSET_NAME}' missing from release" "$POST_OUT_TEXT" "P10 reports the first expected asset missing"

# P11: an invalid REQUIRE_BOTH_ASSETS value is rejected before any API
# call (the policy guard must fail closed even in the post step).
setup_precheck_case "p11"
run_postcheck_block "$VERIFY_TAG" "" "garbage"
assert_eq "1" "$POST_RC" "P11 invalid REQUIRE_BOTH_ASSETS exits 1"
assert_contains "must be 'true' or 'false'" "$POST_OUT_TEXT" "P11 reports the invalid REQUIRE_BOTH_ASSETS value"
assert_file_empty "$STATE_DIR/calls.log" "P11 makes no gh calls before the policy guard"

if [ "$FAIL" -ne 0 ]; then
    echo "FAIL: $FAIL check(s) failed ($PASS passed)" >&2
    exit 1
fi
echo "All release workflow checks passed ($PASS passed, 0 failed)."
