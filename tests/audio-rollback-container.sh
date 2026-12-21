#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# These tests change fixed paths and accounts inside a disposable CI container.
if [[ ${GITHUB_ACTIONS:-} != true || ! -f /.dockerenv || $EUID != 0 ]]; then
    echo "Requires a disposable GitHub Actions job container." >&2
    exit 1
fi
set -Ee

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

export LOG_FILE="${LOG_FILE:-/tmp/rollback-test.log}"

PASS=0
FAIL=0

# Preserve a useful summary if an unexpected setup command aborts the suite.
trap 'rc=$?; echo "ERROR: command failed at line $LINENO (status $rc)" >&2; echo "rollback tests: $PASS passed, $FAIL failed (aborted)" >&2' ERR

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

assert_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_file_unchanged() {
    # $1=file $2=before-copy $3=message
    if cmp -s "$1" "$2"; then
        ok
    else
        fail "$3"
    fi
}

# EXIT-trap hermeticity (cases 131-140): remove ONLY this suite's own
# artifacts on the way out — the fixed sandboxes cases 131-133 create
# under /tmp/rollback-test-user-* and case 138 creates under
# /tmp/rollback-test-moved-*, this suite's files under a test
# alice home and /root, the ghost/a-1 fixture files, and the mktemp
# sandboxes cases 134-137 and 139 track in TEST_SANDBOXES. The ghost/a-1/carol
# fixture files and the alice/ghost/a-1 home dirs are removed only
# when the TEST_CREATED_* flags say this suite created them (set
# after each case's pre-existing-file/dir guard passes), so a
# pre-existing file or empty home dir a case skipped over survives
# the trap. /home/alice is only ever rmdir'd (which fails harmlessly
# while it still holds anything, e.g. skeleton dotfiles or real
# content) — never rm -rf'd.
TEST_SANDBOXES=()
TEST_CREATED_ALSA_DIR=0
TEST_CREATED_ALICE_DIR=0
TEST_CREATED_A1_DIR=0
TEST_CREATED_A1_FILE=0
TEST_CREATED_CAROL=0
TEST_CREATED_CAROL_DIR=0
TEST_CREATED_CAROL_FILE=0
TEST_CAROL_DIR_PREEXISTED=0
TEST_CREATED_GHOST_DIR=0
TEST_CREATED_GHOST_FILE=0
TEST_CREATED_CROS48GRP=0
TEST_CREATED_CROS48_CONFIG=0
TEST_MOVED_PW_ACTIVE=0
TEST_MOVED_PW_DIR=""
TEST_MOVED_LINK_ACTIVE=0
TEST_ASOUND_SUITE_WRITTEN=0
LAST_TEST_SANDBOX=""

make_test_sandbox() {
    # Creates a mktemp sandbox tracked for trap cleanup; the path is
    # left in $LAST_TEST_SANDBOX. Must not be called in a subshell, or
    # the tracked-dir entry would be lost.
    LAST_TEST_SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/rollback-test-XXXXXX")"
    TEST_SANDBOXES+=("$LAST_TEST_SANDBOX")
    mkdir -p "$LAST_TEST_SANDBOX/backups" "$LAST_TEST_SANDBOX/manifest"
}

cleanup_test_artifacts() {
    local d
    for d in "${TEST_SANDBOXES[@]}"; do
        if [ -n "$d" ]; then
            rm -rf "$d" 2> /dev/null || true
        fi
    done
    rm -rf /tmp/rollback-test-user-* 2> /dev/null || true
    rm -rf /tmp/rollback-test-moved-* 2> /dev/null || true
    sudo rm -rf /tmp/cros48-outside-dir 2> /dev/null || true
    sudo rm -f /home/alice/cros-test48.conf /home/alice/cros-test48-*.conf /home/alice/shared48.conf /home/alice/cros48-owned.conf 2> /dev/null || true
    sudo rm -f /home/alice/.config/wireplumber/conf.d/cros48-r35-root.conf /home/alice/.config/wireplumber/conf.d/cros48-r35-owned.conf 2> /dev/null || true
    sudo rm -rf /home/alice/.config/cros48-r35-bad* 2> /dev/null || true
    sudo rm -rf /home/alice/cros48-miss 2> /dev/null || true
    if [ "${TEST_CREATED_CROS48_CONFIG:-0}" = "1" ]; then
        sudo rm -rf /home/alice/.config/wireplumber 2> /dev/null || true
        sudo rm -f /home/alice/.config 2> /dev/null || true
        sudo rmdir /home/alice/.config 2> /dev/null || true
        sudo rm -rf /home/alice/cros48-real-config 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CROS48GRP:-0}" = "1" ]; then
        sudo groupdel cros48grp 2> /dev/null || true
    fi
    # Moved-home (case 138) trap-safe restore: pw_dir first, then the
    # config-dir symlink leg (remove link, move the real dir back).
    if [ "${TEST_MOVED_PW_ACTIVE:-0}" = "1" ] && [ -n "${TEST_MOVED_PW_DIR:-}" ]; then
        sudo usermod -d "$TEST_MOVED_PW_DIR" alice 2> /dev/null || true
    fi
    if [ "${TEST_MOVED_LINK_ACTIVE:-0}" = "1" ]; then
        sudo rm -f /home/alice/cros48-cfg 2> /dev/null || true
        if [ -d /home/alice/cros48-cfg.real ]; then
            sudo mv /home/alice/cros48-cfg.real /home/alice/cros48-cfg 2> /dev/null || true
        fi
        sudo rm -rf /home/alice/cros48-cfg 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_GHOST_FILE:-0}" = "1" ]; then
        sudo rm -f /home/ghost999/g.conf 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_A1_FILE:-0}" = "1" ]; then
        sudo rm -f /home/a-1/e.conf 2> /dev/null || true
    fi
    sudo rm -f /root/cros-test48-root.conf 2> /dev/null || true
    if [ "${TEST_ASOUND_SUITE_WRITTEN:-0}" = "1" ] && [ -f /var/lib/alsa/asound.state ] \
        && grep -qE 'cros-test47-marker|^CUSTOM-47|^ALSACTL-CREATED' /var/lib/alsa/asound.state 2> /dev/null; then
        sudo rm -f /var/lib/alsa/asound.state 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CAROL:-0}" = "1" ]; then
        sudo userdel carol 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CAROL_FILE:-0}" = "1" ]; then
        sudo rm -f /var/home/carol/x.conf 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_CAROL_DIR:-0}" = "1" ]; then
        sudo rm -rf /var/home/carol 2> /dev/null || true
    elif [ "${TEST_CAROL_DIR_PREEXISTED:-0}" = "1" ] && [ "${TEST_CREATED_CAROL_FILE:-0}" = "1" ]; then
        sudo rmdir /var/home/carol 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_ALSA_DIR:-0}" = "1" ]; then
        sudo rmdir /var/lib/alsa 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_GHOST_DIR:-0}" = "1" ]; then
        sudo rmdir /home/ghost999 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_A1_DIR:-0}" = "1" ]; then
        sudo rmdir /home/a-1 2> /dev/null || true
    fi
    if [ "${TEST_CREATED_ALICE_DIR:-0}" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

trap cleanup_test_artifacts EXIT

manifest_shared_summary() {
    # $1=sandbox $2=target; prints "<components-json>|<component>|<was_existing>"
    # for the first record for $2, or NORECORD/NOMANIFEST. Legacy records
    # without "components" print "null" for the components field.
    python3 -c '
import json, os, sys
mp, target = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    print("NOMANIFEST")
    raise SystemExit
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        print("%s|%s|%s" % (json.dumps(r.get("components")), r.get("component"), r.get("was_existing")))
        raise SystemExit
print("NORECORD")
' "$1/manifest/install-manifest.json" "$2"
}

manifest_record_count() {
    # $1=sandbox; prints the number of records in the sandbox manifest
    python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("records", [])))' "$1/manifest/install-manifest.json"
}

manifest_ancestor_entry() {
    # $1=sandbox $2=target $3=ancestor path; prints "uid:gid:mode"
    # (mode decimal, "" when the entry carries no mode) for the
    # $3 entry of the first record for $2, or ABSENT when the record
    # has no "ancestors" field / no such entry, or NORECORD.
    python3 -c '
import json, os, sys
mp, target, path = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(mp):
    print("NORECORD")
    raise SystemExit
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        ancs = r.get("ancestors")
        if not isinstance(ancs, list):
            print("ABSENT")
            raise SystemExit
        for e in ancs:
            if isinstance(e, dict) and e.get("path") == path:
                print("%s:%s:%s" % (e.get("uid"), e.get("gid"), e.get("mode", "")))
                raise SystemExit
        print("ABSENT")
        raise SystemExit
print("NORECORD")
' "$1/manifest/install-manifest.json" "$2" "$3"
}

manifest_service_state() {
    # $1=sandbox $2=unit; prints "<was_enabled>|<was_active>" for the
    # first service entry for $2, or NOSERVICE/NOMANIFEST.
    python3 -c '
import json, os, sys
mp, name = sys.argv[1], sys.argv[2]
if not os.path.exists(mp):
    print("NOMANIFEST")
    raise SystemExit
for s in json.load(open(mp)).get("services", []):
    if isinstance(s, dict) and s.get("name") == name:
        print("%s|%s" % (s.get("was_enabled"), s.get("was_active")))
        raise SystemExit
print("NOSERVICE")
' "$1/manifest/install-manifest.json" "$2"
}

# Sandbox helper: run a backup.sh snippet with sandboxed dirs and an
# extended ALLOWED_PREFIXES so targets under the sandbox stay in scope.
run_sandboxed() {
    # $1=sandbox, remaining args passed to bash -c "$1" _ "$REPO_ROOT" "$sandbox" ...
    local sandbox="$1"
    shift
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="/tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/" \
        CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES="$sandbox/root/usr/libexec/installed-tests/ $sandbox/root/usr/share/installed-tests/" \
        LOG_FILE="$sandbox/log.txt" \
        bash -c "$1" _ "$REPO_ROOT" "$sandbox" "${@:2}"
}

# Run a sandboxed snippet, capturing combined output to $2 and echoing its
# exit code. Lets failure-path tests assert rc!=0 without tripping the
# suite's set -e.
run_sandboxed_capture() {
    local sandbox="$1" outfile="$2" snippet="$3"
    local rc=0
    set +e
    run_sandboxed "$sandbox" "$snippet" "${@:4}" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

# Like run_sandboxed, but the allowed prefixes additionally name the
# sandbox's per-user hatch homes ($sandbox/home/<user>/) explicitly, so
# user-scope writer/rollback checks accept targets there (case 137).
run_hatch_sandboxed() {
    local sandbox="$1"
    shift
    CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        CROS_ENABLEMENT_ALLOWED_PREFIXES="$sandbox/home/alice/ $sandbox/home/bob/ $sandbox/home/carol/ /tmp/rollback-test-* /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/" \
        CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES="$sandbox/root/usr/libexec/installed-tests/ $sandbox/root/usr/share/installed-tests/" \
        LOG_FILE="$sandbox/log.txt" \
        bash -c "$1" _ "$REPO_ROOT" "$sandbox" "${@:2}"
}

run_hatch_sandboxed_capture() {
    local sandbox="$1" outfile="$2" snippet="$3"
    local rc=0
    set +e
    run_hatch_sandboxed "$sandbox" "$snippet" "${@:4}" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

# Like run_sandboxed, but CROS_ENABLEMENT_ALLOWED_PREFIXES is UNSET, so
# only lib/backup.sh's built-in production defaults apply (case 134).
run_sandboxed_no_allowed_prefixes() {
    local sandbox="$1"
    shift
    env -u CROS_ENABLEMENT_ALLOWED_PREFIXES \
        CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups" \
        CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" \
        LOG_FILE="$sandbox/log.txt" \
        bash -c "$1" _ "$REPO_ROOT" "$sandbox" "${@:2}"
}

run_sandboxed_no_allowed_prefixes_capture() {
    local sandbox="$1" outfile="$2" snippet="$3"
    local rc=0
    set +e
    run_sandboxed_no_allowed_prefixes "$sandbox" "$snippet" "${@:4}" > "$outfile" 2>&1 || rc=$?
    set -e
    echo "$rc"
}

alice_home_has_non_test_content() {
    # Returns 0 when /home/alice holds any entry that is neither this
    # suite's cros-test48* artifacts nor the standard skeleton dotfiles
    # a useradd-created test home starts with (.bashrc/.bash_logout/
    # .profile) — i.e. a real user's home the suite must not touch.
    # Fail closed: a failed find (rc!=0) also returns 0 ("has content"),
    # so case 131 proceeds only on rc==0 with no non-test entries.
    [ -d /home/alice ] || return 1
    local entries="" find_rc=0
    entries="$(sudo find /home/alice -mindepth 1 -maxdepth 1 -printf '%f\n' 2> /dev/null)" || find_rc=$?
    if [ "$find_rc" -ne 0 ]; then
        return 0
    fi
    printf '%s\n' "$entries" \
        | grep -vxE 'cros-test48.*|cros48.*|\.bashrc|\.bash_logout|\.profile' | grep -q .
}

# ---------------------------------------------------------------------------
# 131. user-scoped records (#48): a record with user=alice rolls back a
#     target under /home/alice/ (recorded by the aware writer with the
#     user field); a user=bob record for the same home, and a no-user
#     (system) record for /home/alice/, stay out of scope and kept;
#     a user=root record rolls back under /root/
# ---------------------------------------------------------------------------
test_user_scoped_records() {
    # Hermeticity guard: a pre-existing /home/alice with non-test
    # content is a real home on this host — refuse to run case 131
    # against it rather than risk clobbering personal files.
    if alice_home_has_non_test_content; then
        fail "refusing to run case 131: /home/alice has non-test content"
        return 0
    fi
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice

    # alice record via the writer: user field recorded, rollback restores.
    local sandbox="/tmp/rollback-test-user-alice"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    local target="/home/alice/cros-test48.conf"
    sudo rm -f "$target"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"

    local rec_user rec_backup
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "user-scoped: aware writer records the user field"
    rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "ORIGINAL" "$(cat "$rec_backup")" "user-scoped: recorded backup holds the original bytes"

    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "user-scoped: alice record under /home/alice/ is restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "user-scoped: alice record dropped after rollback"
    # Ownership invariant (#48 finding 6): the ORIGINAL metadata is
    # authoritative — each restored entry takes the lstat owner of
    # its backup counterpart (cp -a preserved it), for user, root,
    # and system records alike; the record user is a fallback only.
    # The target/backup above are root-owned (created via sudo tee +
    # cp -a as root), so a root rollback restores ROOT-owned even
    # though the record is scoped to alice. The non-root path (no
    # chown fires) keeps the ok placeholder.
    if [ "$(id -u)" = "0" ]; then
        assert_eq "0" "$(stat -c %u "$target")" "user-scoped: root-owned backup restored ROOT-owned (backup counterpart uid preserved, not record user)"
        assert_eq "0" "$(stat -c %g "$target")" "user-scoped: root-owned backup restored with backup counterpart gid 0 (not record user gid)"
    else
        ok
    fi
    sudo rm -f "$target"

    # user=bob record targeting alice home: out of scope, wholly kept.
    sandbox="/tmp/rollback-test-user-bob"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest"
    target="/home/alice/cros-test48-bob.conf"
    sudo rm -f "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/bob.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/bob.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "bob", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    # Attributable (audio owns the record) USER-scoped out-of-scope
    # skip is a FAILURE (#48 finding 7): rc=1 via failures accounting,
    # record kept with actionable recovery wording.
    assert_eq "1" "$rc" "user=bob mismatch: attributable out-of-scope rollback FAILS rc=1 (incomplete rollback, not success)"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "user=bob mismatch: skip is reported"
    assert_contains "fix scope and re-run uninstall" "$(cat "$sandbox/out.txt")" "user=bob mismatch: actionable recovery wording reported"
    assert_eq "CUSTOM" "$(cat "$target")" "user=bob mismatch: alice-home file untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "user=bob mismatch: record kept"

    # Non-attributable rollback (power) of the same user=bob record:
    # rc=0 skip, record preserved untouched for its real owner.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "user=bob mismatch: non-attributable rollback succeeds rc=0 as a skip"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "user=bob mismatch: non-attributable rollback keeps the record untouched"
    assert_eq "CUSTOM" "$(cat "$target")" "user=bob mismatch: non-attributable rollback leaves the file untouched"

    # Dry preview mirrors the classification: attributable
    # user-scoped out-of-scope previews as would-fail, mutating
    # nothing.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "user=bob mismatch: dry preview still rc=0 (preview only)"
    assert_contains "would fail as out-of-scope" "$(cat "$sandbox/out.txt")" "user=bob mismatch: dry preview classifies attributable out-of-scope as would-fail"
    assert_eq "CUSTOM" "$(cat "$target")" "user=bob mismatch: dry preview leaves the file untouched"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "user=bob mismatch: dry preview leaves the manifest untouched"
    sudo rm -f "$target"

    # No-user (system) record targeting /home/alice/: out of scope as before.
    sandbox="/tmp/rollback-test-user-none"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest"
    target="/home/alice/cros-test48-none.conf"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/none.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/none.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "no-user /home record: rollback succeeds as an out-of-scope no-op"
    assert_contains "SKIPPED OUT-OF-SCOPE TARGET" "$(cat "$sandbox/out.txt")" "no-user /home record: skip is reported"
    assert_eq "CUSTOM" "$(cat "$target")" "no-user /home record: file untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "no-user /home record: record kept"
    sudo rm -f "$target"

    # user=root record under /root/: in scope, restored.
    sandbox="/tmp/rollback-test-user-root"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups/manual" "$sandbox/manifest"
    target="/root/cros-test48-root.conf"
    sudo rm -f "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/root.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/root.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "root", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "user=root: record under /root/ is restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "user=root: record dropped after rollback"
    sudo rm -f "$target"

    # Ownership preservation (#48 finding 6): an alice-owned backup
    # with a NON-PRIMARY group restores with that uid/gid (cp -a
    # preserved it; the record user is fallback only), and a missing
    # parent chain is recreated owned by the recorded ancestor
    # metadata and writable by alice. Root-only (chown/groupadd
    # fixtures); labeled skip otherwise.
    if [ "$(id -u)" != "0" ] || ! id alice > /dev/null 2>&1; then
        fail "Required coverage unavailable: case 131 ownership preservation: needs root + real alice account"
    else
        local grp_gid=""
        if getent group cros48grp > /dev/null 2>&1; then
            grp_gid="$(getent group cros48grp | cut -d: -f3)"
        elif groupadd cros48grp 2> /dev/null; then
            TEST_CREATED_CROS48GRP=1
            grp_gid="$(getent group cros48grp | cut -d: -f3)"
        fi
        if [ -z "$grp_gid" ]; then
            fail "Required coverage unavailable: case 131 ownership preservation: cros48grp unavailable"
        else
            # (a) alice:cros48grp original in the alice home.
            sandbox="/tmp/rollback-test-user-owned"
            rm -rf "$sandbox"
            mkdir -p "$sandbox/backups" "$sandbox/manifest"
            target="/home/alice/cros48-owned.conf"
            sudo rm -f "$target"
            printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
            sudo chown "alice:cros48grp" "$target"
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                backup_file_manifest_aware "$3" "audio" 0 "alice"
            ' "$target"
            rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
            assert_eq "$grp_gid" "$(stat -c %g "$rec_backup")" "ownership preservation: cp -a backup preserves the non-primary gid"
            printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                rollback_component "audio"
            '
            assert_eq "ORIGINAL" "$(cat "$target")" "ownership preservation: alice-owned original restored"
            assert_eq "$(id -u alice)" "$(stat -c %u "$target")" "ownership preservation: backup counterpart uid (alice) restored"
            assert_eq "$grp_gid" "$(stat -c %g "$target")" "ownership preservation: non-primary backup gid restored (not the record primary gid)"
            sudo rm -f "$target"

            # (b) missing parent chain recreated from RECORDED
            # ancestor metadata, via the REAL writer (no hand-seeded
            # backup shape): the writer must NOT chown the backup
            # tree any more (backup ancestors stay root-owned 755 —
            # the store is installer-controlled, independent of the
            # source owners), and must record each source ancestor's
            # uid/gid/mode in the manifest "ancestors" field, with a
            # distinct gid/mode per level so the metadata mapping
            # (not the record-user fallback, which would homogenise
            # to alice's primary gid, and not the root-stub backup
            # counterparts) is what lands on the recreated parents.
            # Ancestor MODES are now preserved via the metadata
            # (750/751 below), so recreated parents assert those exact
            # modes.
            sandbox="/tmp/rollback-test-user-missing-parent"
            rm -rf "$sandbox"
            mkdir -p "$sandbox/backups" "$sandbox/manifest"
            local alice_primary_gid=""
            alice_primary_gid="$(id -g alice)"
            target="/home/alice/.config/wireplumber/conf.d/cros48-miss.conf"
            TEST_CREATED_CROS48_CONFIG=1
            sudo rm -rf /home/alice/.config
            sudo mkdir -p "$(dirname "$target")"
            printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
            sudo chown "alice:cros48grp" "$target"
            sudo chown "alice:cros48grp" /home/alice/.config
            sudo chmod 750 /home/alice/.config
            sudo chown "alice:$(id -gn alice)" /home/alice/.config/wireplumber
            sudo chmod 751 /home/alice/.config/wireplumber
            sudo chown "alice:cros48grp" /home/alice/.config/wireplumber/conf.d
            sudo chmod 750 /home/alice/.config/wireplumber/conf.d
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                backup_file_manifest_aware "$3" "audio" 0 "alice"
            ' "$target"
            rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
            local backup_alice_dir=""
            backup_alice_dir="$(dirname "$(dirname "$(dirname "$(dirname "$rec_backup")")")")"
            # INVERTED vs the pre-R3-5 writer: backup-tree ancestors
            # are now root-owned 755 store dirs (mkdir defaults),
            # NOT chowned to the source ancestors — the store must
            # stay installer-controlled even for a user-owned tree.
            assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config")" "missing parent: backup-tree .config ancestor stays ROOT uid (store not chowned to source)"
            assert_eq "0" "$(stat -c %g "$backup_alice_dir/.config")" "missing parent: backup-tree .config ancestor stays ROOT gid (not source cros48grp)"
            assert_eq "755" "$(stat -c %a "$backup_alice_dir/.config")" "missing parent: backup-tree .config ancestor keeps mkdir mode 755 (not source 750)"
            assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config/wireplumber")" "missing parent: backup-tree wireplumber ancestor stays ROOT uid"
            assert_eq "0" "$(stat -c %g "$backup_alice_dir/.config/wireplumber")" "missing parent: backup-tree wireplumber ancestor stays ROOT gid (not alice primary)"
            assert_eq "755" "$(stat -c %a "$backup_alice_dir/.config/wireplumber")" "missing parent: backup-tree wireplumber ancestor keeps mkdir mode 755 (not source 751)"
            assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config/wireplumber/conf.d")" "missing parent: backup-tree conf.d ancestor stays ROOT uid"
            assert_eq "0" "$(stat -c %g "$backup_alice_dir/.config/wireplumber/conf.d")" "missing parent: backup-tree conf.d ancestor stays ROOT gid (not source cros48grp)"
            assert_eq "755" "$(stat -c %a "$backup_alice_dir/.config/wireplumber/conf.d")" "missing parent: backup-tree conf.d ancestor keeps mkdir mode 755 (not source 750)"
            # The source ancestor metadata lives in the manifest record
            # instead (mode as decimal S_IMODE: 750=488, 751=489).
            assert_eq "$(id -u alice):$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config")" "missing parent: manifest ancestors records .config uid/gid/mode(750)"
            assert_eq "$(id -u alice):$alice_primary_gid:489" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config/wireplumber")" "missing parent: manifest ancestors records wireplumber uid/gid/mode(751)"
            assert_eq "$(id -u alice):$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config/wireplumber/conf.d")" "missing parent: manifest ancestors records conf.d uid/gid/mode(750)"
            assert_eq "$grp_gid" "$(stat -c %g "$rec_backup")" "missing parent: real-writer backup file preserved with source gid"
            printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
            sudo rm -rf /home/alice/.config
            rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
                source "$1/lib/backup.sh"
                rollback_component "audio"
            ')"
            assert_eq "0" "$rc" "missing parent: rollback succeeds recreating the parent chain"
            assert_eq "ORIGINAL" "$(cat "$target")" "missing parent: file restored under recreated parents"
            assert_eq "$(id -u alice)" "$(stat -c %u "$target")" "missing parent: restored file owned by backup counterpart uid"
            assert_eq "$grp_gid" "$(stat -c %g "$target")" "missing parent: restored file owned by backup counterpart gid"
            assert_eq "$(id -u alice)" "$(stat -c %u /home/alice/.config)" "missing parent: recreated .config owned by its recorded ancestor metadata uid"
            assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config)" "missing parent: recreated .config gid from recorded ancestors metadata (cros48grp, not fallback, not root stub)"
            assert_eq "750" "$(stat -c %a /home/alice/.config)" "missing parent: recreated .config mode from recorded ancestors metadata (750, not makedirs default)"
            assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "missing parent: recreated wireplumber gid from recorded ancestors metadata (alice primary)"
            assert_eq "751" "$(stat -c %a /home/alice/.config/wireplumber)" "missing parent: recreated wireplumber mode from recorded ancestors metadata (751)"
            assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "missing parent: recreated conf.d gid from recorded ancestors metadata (cros48grp)"
            assert_eq "750" "$(stat -c %a /home/alice/.config/wireplumber/conf.d)" "missing parent: recreated conf.d mode from recorded ancestors metadata (750)"
            assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config")" "missing parent: backup-tree .config ancestor STILL root-owned after rollback (restore does not chown the store)"
            if sudo -u alice test -w /home/alice/.config/wireplumber/conf.d; then ok; else fail "missing parent: recreated parent writable by alice"; fi
            if sudo -u alice test -x /home/alice/.config/wireplumber/conf.d; then ok; else fail "missing parent: recreated parent executable by alice"; fi
            assert_eq "0" "$(manifest_record_count "$sandbox")" "missing parent: record dropped after rollback"
            sudo rm -rf /home/alice/.config/wireplumber
            sudo rmdir /home/alice/.config 2> /dev/null || true
            TEST_CREATED_CROS48_CONFIG=0

            # (b-symlink) symlinked ancestor level: .config is a
            # symlink to a real dir elsewhere in the alice home
            # (real dir gid=cros48grp; the LINK itself is owned
            # alice:primary via chown -h). The capture's stat-follow
            # semantics must record the REAL dir's uid/gid/mode for
            # the LOGICAL /home/alice/.config path in the manifest
            # (not the link owner's primary gid), while the
            # backup-tree .config level stays a root-owned store dir.
            sandbox="/tmp/rollback-test-user-symlink-ancestor"
            rm -rf "$sandbox"
            mkdir -p "$sandbox/backups" "$sandbox/manifest"
            target="/home/alice/.config/wireplumber/conf.d/cros48-miss.conf"
            TEST_CREATED_CROS48_CONFIG=1
            sudo rm -rf /home/alice/.config /home/alice/cros48-real-config
            sudo mkdir -p /home/alice/cros48-real-config/wireplumber/conf.d
            sudo ln -s /home/alice/cros48-real-config /home/alice/.config
            sudo chown -h "alice:$(id -gn alice)" /home/alice/.config
            sudo chown "alice:cros48grp" /home/alice/cros48-real-config
            sudo chmod 750 /home/alice/cros48-real-config
            sudo chown "alice:$(id -gn alice)" /home/alice/cros48-real-config/wireplumber
            sudo chmod 751 /home/alice/cros48-real-config/wireplumber
            sudo chown "alice:cros48grp" /home/alice/cros48-real-config/wireplumber/conf.d
            sudo chmod 750 /home/alice/cros48-real-config/wireplumber/conf.d
            printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
            sudo chown "alice:cros48grp" "$target"
            assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config)" "symlink ancestor fixture: the .config link itself carries alice primary gid"
            assert_eq "$grp_gid" "$(stat -L -c %g /home/alice/.config)" "symlink ancestor fixture: the real dir behind the link carries cros48grp gid"
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                backup_file_manifest_aware "$3" "audio" 0 "alice"
            ' "$target"
            rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
            backup_alice_dir="$(dirname "$(dirname "$(dirname "$(dirname "$rec_backup")")")")"
            # INVERTED vs the pre-R3-5 writer: the backup-tree level
            # is a root-owned store dir now; the real dir's metadata
            # is in the manifest record instead.
            assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config")" "symlink ancestor: backup-tree .config level stays ROOT uid (store not chowned)"
            assert_eq "0" "$(stat -c %g "$backup_alice_dir/.config")" "symlink ancestor: backup-tree .config level stays ROOT gid (store not chowned)"
            assert_eq "755" "$(stat -c %a "$backup_alice_dir/.config")" "symlink ancestor: backup-tree .config level keeps mkdir mode 755 (not real dir 750)"
            assert_eq "$(id -u alice):$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config")" "symlink ancestor: manifest ancestors for logical .config uses REAL dir uid/gid/mode (stat-follow), not link owner"
            assert_eq "$(id -u alice):$alice_primary_gid:489" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config/wireplumber")" "symlink ancestor: manifest ancestors records wireplumber real-dir metadata through the link"
            assert_eq "0" "$(stat -c %g "$backup_alice_dir/.config/wireplumber/conf.d")" "symlink ancestor: backup-tree conf.d ancestor stays ROOT gid (store not chowned)"
            assert_eq "$grp_gid" "$(stat -c %g "$rec_backup")" "symlink ancestor: backup file preserved with source gid"
            # Keep the symlink so the recorded canonical parent does not
            # change. Only missing descendants need metadata restoration.
            sudo rm -rf /home/alice/.config/wireplumber
            rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
                source "$1/lib/backup.sh"
                rollback_component "audio"
            ')"
            assert_eq "0" "$rc" "symlink ancestor: rollback recreates missing descendants"
            assert_eq "ORIGINAL" "$(cat "$target")" "symlink ancestor: file restored under recreated parents"
            assert_eq "/home/alice/cros48-real-config" "$(readlink /home/alice/.config)" "symlink ancestor: original link preserved"
            assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "symlink ancestor: recreated wireplumber gid from recorded ancestors metadata (alice primary)"
            assert_eq "751" "$(stat -c %a /home/alice/.config/wireplumber)" "symlink ancestor: recreated wireplumber mode from recorded ancestors metadata (751)"
            assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "symlink ancestor: recreated conf.d gid from recorded ancestors metadata (cros48grp)"
            assert_eq "0" "$(manifest_record_count "$sandbox")" "symlink ancestor: record dropped after rollback"
            sudo rm -f /home/alice/.config
            sudo rm -rf /home/alice/cros48-real-config
            TEST_CREATED_CROS48_CONFIG=0

            # (b-capture-failure) ancestor capture failure honesty
            # (replaces the obsolete chown-failure leg: the writer no
            # longer chowns anything, so a stub-sudo chown failure is
            # meaningless). A PATH-stub python3 fails ONLY the capture
            # invocation (marker: ancestor cursor in the -c snippet) and passes
            # every other python3 call (confinement checks, the sudo
            # manifest writer) through to the real binary. The backup
            # must still succeed (warn-only capture; cp -a is the fatal
            # boundary), the record must carry NO "ancestors" key, and
            # restore then takes the legacy branch on the root-stub
            # counterparts: content restored, recreated parents
            # root-owned with makedirs modes (documented degradation).
            sandbox="/tmp/rollback-test-user-capture-failure"
            rm -rf "$sandbox"
            mkdir -p "$sandbox/backups" "$sandbox/manifest" "$sandbox/stub"
            cat > "$sandbox/stub/python3" << 'EOF'
#!/usr/bin/env bash
for _a in "$@"; do
    case "$_a" in
        *"cursor = os.path.dirname(target)"*)
            echo "stub python3: simulated ancestor capture failure" >&2
            exit 1
            ;;
    esac
done
_stubdir="$(cd "$(dirname "$0")" && pwd)"
_oldpath="$PATH"
PATH="$(printf '%s' "$_oldpath" | tr ':' '\n' | grep -vxF "$_stubdir" | paste -sd: -)"
export PATH
exec python3 "$@"
EOF
            chmod +x "$sandbox/stub/python3"
            target="/home/alice/.config/wireplumber/conf.d/cros48-miss.conf"
            TEST_CREATED_CROS48_CONFIG=1
            sudo rm -rf /home/alice/.config
            sudo mkdir -p "$(dirname "$target")"
            printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
            sudo chown "alice:cros48grp" "$target"
            sudo chown "alice:cros48grp" /home/alice/.config
            sudo chown "alice:$(id -gn alice)" /home/alice/.config/wireplumber
            sudo chown "alice:cros48grp" /home/alice/.config/wireplumber/conf.d
            sudo chmod 750 /home/alice/.config
            sudo chmod 751 /home/alice/.config/wireplumber
            sudo chmod 750 /home/alice/.config/wireplumber/conf.d
            rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
                export PATH="$2/stub:$PATH"
                source "$1/lib/backup.sh"
                backup_file_manifest_aware "$3" "audio" 0 "alice"
            ' "$target")"
            assert_eq "0" "$rc" "capture failure: backup still succeeds (warn-only ancestor capture)"
            assert_contains "ancestor metadata not recorded" "$(cat "$sandbox/out.txt")" "capture failure: warn says ancestor metadata not recorded"
            assert_contains "restore will fall back" "$(cat "$sandbox/out.txt")" "capture failure: warn says restore will fall back"
            assert_eq "ABSENT" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config")" "capture failure: record has no ancestors metadata (legacy shape)"
            rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
            backup_alice_dir="$(dirname "$(dirname "$(dirname "$(dirname "$rec_backup")")")")"
            assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config")" "capture failure: backup ancestor stays root uid (store never chowned)"
            assert_eq "0" "$(stat -c %g "$backup_alice_dir/.config")" "capture failure: backup ancestor stays root-created"
            assert_eq "755" "$(stat -c %a "$backup_alice_dir/.config")" "capture failure: backup ancestor keeps mkdir mode 755"
            # Restore takes the legacy branch on the root-stub
            # counterparts: content + file ownership (cp -a) still
            # restored, recreated parents degraded to root/defaults.
            printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
            sudo rm -rf /home/alice/.config
            rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
                source "$1/lib/backup.sh"
                rollback_component "audio"
            ')"
            assert_eq "0" "$rc" "capture failure: rollback still succeeds via the legacy branch"
            assert_eq "ORIGINAL" "$(cat "$target")" "capture failure: file content restored under recreated parents"
            assert_eq "$grp_gid" "$(stat -c %g "$target")" "capture failure: restored file keeps its cp -a counterpart gid"
            assert_eq "0" "$(stat -c %u /home/alice/.config)" "capture failure: recreated .config takes the root-stub counterpart uid (documented degradation)"
            assert_eq "0" "$(stat -c %g /home/alice/.config)" "capture failure: recreated .config takes the root-stub counterpart gid (documented degradation)"
            assert_eq "755" "$(stat -c %a /home/alice/.config)" "capture failure: recreated .config keeps makedirs default mode (no recorded 750)"
            assert_eq "0" "$(manifest_record_count "$sandbox")" "capture failure: record dropped after rollback"
            sudo rm -rf /home/alice/.config/wireplumber
            sudo rmdir /home/alice/.config 2> /dev/null || true
            TEST_CREATED_CROS48_CONFIG=0

            # (c) pre-existing mid-parent is NOT chowned/chmodded:
            # .config exists before rollback (sentinel root:root 700,
            # unlike its alice:cros48grp 750 recorded ancestor) while
            # wireplumber/conf.d below it are missing; only the newly
            # created deeper dirs take their recorded metadata.
            sandbox="/tmp/rollback-test-user-missing-mid"
            rm -rf "$sandbox"
            mkdir -p "$sandbox/backups" "$sandbox/manifest"
            target="/home/alice/.config/wireplumber/conf.d/cros48-miss.conf"
            TEST_CREATED_CROS48_CONFIG=1
            sudo rm -rf /home/alice/.config
            sudo mkdir -p "$(dirname "$target")"
            printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
            sudo chown "alice:cros48grp" "$target"
            sudo chown "alice:cros48grp" /home/alice/.config
            sudo chmod 750 /home/alice/.config
            sudo chown "alice:$(id -gn alice)" /home/alice/.config/wireplumber
            sudo chmod 751 /home/alice/.config/wireplumber
            sudo chown "alice:cros48grp" /home/alice/.config/wireplumber/conf.d
            sudo chmod 750 /home/alice/.config/wireplumber/conf.d
            run_sandboxed "$sandbox" '
                source "$1/lib/backup.sh"
                backup_file_manifest_aware "$3" "audio" 0 "alice"
            ' "$target"
            printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
            sudo rm -rf /home/alice/.config/wireplumber
            sudo chown "root:root" /home/alice/.config
            sudo chmod 700 /home/alice/.config
            rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
                source "$1/lib/backup.sh"
                rollback_component "audio"
            ')"
            assert_eq "0" "$rc" "missing mid-parent: rollback succeeds recreating only the deeper chain"
            assert_eq "ORIGINAL" "$(cat "$target")" "missing mid-parent: file restored under recreated deeper parents"
            assert_eq "0" "$(stat -c %u /home/alice/.config)" "missing mid-parent: pre-existing .config keeps its sentinel root uid (not chowned)"
            assert_eq "0" "$(stat -c %g /home/alice/.config)" "missing mid-parent: pre-existing .config keeps its sentinel root gid (not chowned)"
            assert_eq "700" "$(stat -c %a /home/alice/.config)" "missing mid-parent: pre-existing .config keeps its sentinel mode 700 (not chmodded to recorded 750)"
            assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "missing mid-parent: recreated wireplumber takes its recorded ancestors gid"
            assert_eq "751" "$(stat -c %a /home/alice/.config/wireplumber)" "missing mid-parent: recreated wireplumber takes its recorded ancestors mode (751)"
            assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "missing mid-parent: recreated conf.d takes its recorded ancestors gid"
            assert_eq "750" "$(stat -c %a /home/alice/.config/wireplumber/conf.d)" "missing mid-parent: recreated conf.d takes its recorded ancestors mode (750)"
            assert_eq "$grp_gid" "$(stat -c %g "$target")" "missing mid-parent: restored file takes its counterpart gid"
            assert_eq "0" "$(manifest_record_count "$sandbox")" "missing mid-parent: record dropped after rollback"
            sudo rm -rf /home/alice/.config/wireplumber
            sudo rmdir /home/alice/.config 2> /dev/null || true
            TEST_CREATED_CROS48_CONFIG=0
        fi
        if [ "$TEST_CREATED_CROS48GRP" = "1" ]; then
            sudo groupdel cros48grp 2> /dev/null || true
            TEST_CREATED_CROS48GRP=0
        fi
    fi

    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 132. malformed user (#48): writers refuse an invalid user argument
#     before backing up or touching the manifest; a hand-written
#     non-string user record fails per-record on rollback (sibling
#     restored, bad record kept) and warns in the dry-run validator
# ---------------------------------------------------------------------------
test_user_malformed() {
    local sandbox="/tmp/rollback-test-user-malformed"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/etc" "$sandbox/backups" "$sandbox/manifest"
    echo "ORIGINAL" > "$sandbox/etc/demo.conf"
    echo "BAD-ORIGINAL" > "$sandbox/etc/bad.conf"

    # Good sibling is a plain system record under the sandbox prefix.
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "demo"
    '
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    local rc
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/bad.conf" "demo" 0 "../evil"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "aware must refuse a malformed user argument (rc=$rc)"; fi
    assert_contains "Invalid user" "$(cat "$sandbox/out.txt")" "malformed user argument is reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "malformed user: manifest untouched by aware"
    assert_eq "0" "$(find "$sandbox/backups" -name bad.conf 2> /dev/null | wc -l)" "malformed user: no backup created for the refused record"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/bad.conf" "demo" "1" "" "" "9bad"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "manifest_add_entry must refuse a malformed user argument (rc=$rc)"; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "malformed user: manifest untouched by manifest_add_entry"

    # Hand-written non-string user: per-record isolation on rollback.
    echo "CUSTOM" > "$sandbox/etc/demo.conf"
    echo "CUSTOMBAD" > "$sandbox/etc/bad.conf"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/bad.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": target, "component": "demo", "components": ["demo"], "user": 123, "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    if [ "$rc" -ne 0 ]; then ok; else fail "malformed user record must fail the rollback run (rc=$rc)"; fi
    assert_contains "user is not a valid username" "$(cat "$sandbox/out.txt")" "malformed user record is reported"
    assert_eq "ORIGINAL" "$(cat "$sandbox/etc/demo.conf")" "malformed user: good sibling still restored"
    assert_eq "CUSTOMBAD" "$(cat "$sandbox/etc/bad.conf")" "malformed user: bad record target left intact"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "only the malformed-user record remains"

    # Dry-run validator mirrors the user check: warns, rc=0, no mutation.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry-run malformed user: preview succeeds"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry-run malformed user: validator warns"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry-run malformed user: manifest untouched"
}

# ---------------------------------------------------------------------------
# 133. force refresh of a user-scoped record WITHOUT a user argument
#     preserves the existing "user" scope (only a non-empty user
#     re-scopes): the refreshed baseline restores under /home/<user>/
# ---------------------------------------------------------------------------
test_user_force_refresh_preserves_user() {
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice

    local sandbox="/tmp/rollback-test-user-force"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    local target="/home/alice/cros-test48-force.conf"
    sudo rm -f "$target"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"

    # Current file becomes the new baseline via a package-style
    # revert; refresh WITHOUT a user argument must keep user=alice.
    printf 'V2\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 1
    ' "$target"

    local rec_user rec_backup
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "force refresh without user: existing user scope preserved"
    rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    assert_eq "V2" "$(cat "$rec_backup")" "force refresh without user: baseline updated to V2"

    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "V2" "$(cat "$target")" "force refresh without user: rollback restores V2 under /home/alice/"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "force refresh without user: record dropped after rollback"
    sudo rm -f "$target"

    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 134. production default prefix: /var/lib/alsa/ is in lib/backup.sh's
#     built-in allowed prefixes, so an audio record for asound.state
#     rolls back with CROS_ENABLEMENT_ALLOWED_PREFIXES UNSET (only the
#     backup/manifest dirs are sandboxed). Removing the default prefix
#     from backup.sh must turn this case red.
# ---------------------------------------------------------------------------
test_production_default_alsa_prefix() {
    local target="/var/lib/alsa/asound.state"
    local marker="cros-test47-marker"
    # Guard: a real alsactl state file (normal on a dev host) has no
    # test marker — skip rather than touch it. The root CI container
    # has no such file, so the fixture is created there.
    if [ -e "$target" ] && ! grep -qxF "$marker" "$target" 2> /dev/null; then
        fail "Required coverage unavailable: case 134: $target exists without the $marker test marker; leaving the real file untouched"
        return 0
    fi
    if [ ! -d /var/lib/alsa ]; then
        TEST_CREATED_ALSA_DIR=1
    fi
    if ! sudo mkdir -p /var/lib/alsa 2> /dev/null; then
        fail "Required coverage unavailable: case 134: /var/lib/alsa is not writable even via sudo"
        return 0
    fi

    # Phase 1: pre-existing asound.state is restored from its backup.
    local sandbox
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/backups/manual"
    # Trap cleanup gate: set before the suite tees anything (the
    # marker file here, CUSTOM-47 and ALSACTL-CREATED below), so an
    # abort in any window is still cleaned up — and only then.
    TEST_ASOUND_SUITE_WRITTEN=1
    printf '%s\nORIGINAL-47\n' "$marker" | sudo tee "$target" > /dev/null
    printf '%s\nORIGINAL-47\n' "$marker" > "$sandbox/backups/manual/asound.state"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/asound.state" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    printf 'CUSTOM-47\n' | sudo tee "$target" > /dev/null

    local rc
    rc="$(run_sandboxed_no_allowed_prefixes_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "default prefix: rollback of /var/lib/alsa/asound.state succeeds with no allowed-prefixes override"
    assert_contains "RESTORING PREVIOUS BACKUP" "$(cat "$sandbox/out.txt")" "default prefix: asound.state actually restored (not skipped out of scope)"
    assert_eq "$(printf '%s\nORIGINAL-47' "$marker")" "$(cat "$target")" "default prefix: asound.state restored to the original bytes"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "default prefix: record dropped after rollback"

    # Phase 2: was_existing=false variant — the alsactl-created file
    # is removed on rollback.
    sudo rm -f "$target"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": False, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    printf 'ALSACTL-CREATED\n' | sudo tee "$target" > /dev/null

    rc="$(run_sandboxed_no_allowed_prefixes_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "default prefix: was_existing=false rollback succeeds with no allowed-prefixes override"
    if [ ! -e "$target" ]; then
        ok
    else
        fail "default prefix: alsactl-created asound.state removed on rollback"
    fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "default prefix: was_existing=false record dropped after rollback"
}

# ---------------------------------------------------------------------------
# 135. pw_dir home vs fallback home: carol's pw_dir is /var/home/carol
#     (not /home/carol), so only the pw_dir branch can scope her
#     record; a record for the account-less ghost999 resolves via the
#     KeyError fallback to /home/ghost999/
# ---------------------------------------------------------------------------
test_user_pw_dir_and_ghost_fallback() {
    # carol subcase: distinguishable only when pw_dir != /home/<user>.
    local target="/var/home/carol/x.conf"
    local carol_proceed=0
    # Recorded before any suite useradd/mkdir: cleanup below (and the
    # trap) may rm -rf the dir only when the suite created it; a
    # pre-existing dir loses only the suite's own x.conf (+ rmdir).
    if [ -e /var/home/carol ]; then
        TEST_CAROL_DIR_PREEXISTED=1
    fi
    if [ -e "$target" ]; then
        fail "Required coverage unavailable: case 135 carol: $target already exists"
    elif [ "$(id -u)" != "0" ]; then
        fail "Required coverage unavailable: case 135 carol: not running as root (useradd unavailable to the suite)"
    elif id carol > /dev/null 2>&1; then
        if [ "$(getent passwd carol | cut -d: -f6)" = "/var/home/carol" ]; then
            carol_proceed=1
        else
            fail "Required coverage unavailable: case 135 carol: pre-existing carol home is not /var/home/carol"
        fi
    elif ! command -v useradd > /dev/null 2>&1; then
        fail "Required coverage unavailable: case 135 carol: useradd unavailable"
    elif useradd -M -d /var/home/carol carol 2> /dev/null; then
        TEST_CREATED_CAROL=1
        carol_proceed=1
    else
        fail "Required coverage unavailable: case 135 carol: useradd failed"
    fi

    if [ "$carol_proceed" = "1" ]; then
        local sandbox
        make_test_sandbox
        sandbox="$LAST_TEST_SANDBOX"
        if [ "$TEST_CAROL_DIR_PREEXISTED" != "1" ]; then
            TEST_CREATED_CAROL_DIR=1
        fi
        sudo mkdir -p /var/home/carol
        TEST_CREATED_CAROL_FILE=1
        printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$3" "audio" 0 "carol"
        ' "$target"

        local rec_user
        rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
        assert_eq "carol" "$rec_user" "pw_dir home: aware writer records user=carol for the /var/home/carol target"

        printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        '
        assert_eq "ORIGINAL" "$(cat "$target")" "pw_dir home: rollback restores under pw_dir /var/home/carol (the /home/carol fallback would not match)"
        assert_eq "0" "$(manifest_record_count "$sandbox")" "pw_dir home: record dropped after rollback"
        # Ownership (#48 finding 6): the fixture target/backup are
        # root-owned (sudo tee + cp -a as root), so the restore keeps
        # the backup counterpart owner 0:0 — the record user is a
        # fallback only, never a uniform override.
        assert_eq "0" "$(stat -c %u "$target")" "pw_dir home: root-owned backup restored ROOT-owned (counterpart uid preserved)"
        assert_eq "0" "$(stat -c %g "$target")" "pw_dir home: root-owned backup restored with counterpart gid 0"

        sudo rm -f "$target"
        if [ "$TEST_CREATED_CAROL" = "1" ]; then
            sudo userdel carol 2> /dev/null || true
            TEST_CREATED_CAROL=0
        fi
        if [ "$TEST_CREATED_CAROL_DIR" = "1" ]; then
            sudo rm -rf /var/home/carol 2> /dev/null || true
        elif [ "$TEST_CAROL_DIR_PREEXISTED" = "1" ]; then
            sudo rmdir /var/home/carol 2> /dev/null || true
        fi
    fi

    # ghost999 subcase: no account, so scope resolution takes the
    # KeyError fallback prefix /home/ghost999/.
    target="/home/ghost999/g.conf"
    if [ "$(id -u)" != "0" ]; then
        fail "Required coverage unavailable: case 135 ghost999: not running as root"
    elif id ghost999 > /dev/null 2>&1; then
        fail "Required coverage unavailable: case 135 ghost999: account unexpectedly exists (fallback untestable)"
    elif [ -e "$target" ]; then
        fail "Required coverage unavailable: case 135 ghost999: $target already exists"
    else
        local gsandbox
        make_test_sandbox
        gsandbox="$LAST_TEST_SANDBOX"
        mkdir -p "$gsandbox/backups/manual"
        if [ ! -d /home/ghost999 ]; then
            TEST_CREATED_GHOST_DIR=1
        fi
        sudo mkdir -p /home/ghost999
        printf 'ORIGINAL\n' > "$gsandbox/backups/manual/g.conf"
        TEST_CREATED_GHOST_FILE=1
        printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
        sudo python3 - "$gsandbox/manifest/install-manifest.json" "$target" "$gsandbox/backups/manual/g.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "ghost999", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

        local rc
        rc="$(run_sandboxed_capture "$gsandbox" "$gsandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        ')"
        assert_eq "0" "$rc" "ghost user fallback: rollback of the user=ghost999 record succeeds via the /home/<user> fallback"
        assert_eq "ORIGINAL" "$(cat "$target")" "ghost user fallback: /home/ghost999 target restored"
        assert_eq "0" "$(manifest_record_count "$gsandbox")" "ghost user fallback: record dropped after rollback"

        sudo rm -f "$target"
        if [ "$TEST_CREATED_GHOST_DIR" = "1" ]; then
            sudo rmdir /home/ghost999 2> /dev/null || true
        fi
    fi
}

# ---------------------------------------------------------------------------
# 136. malformed-user extensions: manifest_has_target rc=2 readers, a
#     hand-written rollback isolation table (string-invalid users),
#     user="" normalisation to system, and the valid edge user a-1
# ---------------------------------------------------------------------------
test_malformed_user_extensions() {
    local sandbox
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"

    local rc
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "9bad", "was_existing": True, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "malformed user reader: manifest_has_target is rc=2 on a user=9bad-only manifest"
    assert_contains '"user" is not a valid username' "$(cat "$sandbox/out.txt")" "malformed user reader: user=9bad reported as corrupt"

    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": 123, "was_existing": True, "backup_path": ""}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_has_target "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "malformed user reader: manifest_has_target is rc=2 on a user=123-only manifest"
    assert_contains '"user" is not a valid username' "$(cat "$sandbox/out.txt")" "malformed user reader: user=123 reported as corrupt"

    # Isolation table: string-invalid users fail per-record (target
    # intact, record kept, overall rc=1); the good sibling listed
    # after them is still restored.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-9BAD\n' > "$sandbox/etc/bad9.conf"
    printf 'CUSTOM-EVIL\n' > "$sandbox/etc/evil.conf"
    printf 'CUSTOM-CAP\n' > "$sandbox/etc/cap.conf"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/good.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/good.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]

def rec(name, user, backup):
    r = {"target": os.path.join(root, "etc", name), "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup}
    if user is not None:
        r["user"] = user
    return r

records = [
    rec("bad9.conf", "9bad", ""),
    rec("evil.conf", "../evil", ""),
    rec("cap.conf", "Alice", ""),
    rec("good.conf", None, os.path.join(root, "backups", "manual", "good.conf")),
]
d = {"version": "2.0", "records": records, "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "malformed user table: overall rollback rc=1 (per-record failures)"
    assert_contains "user is not a valid username" "$(cat "$sandbox/out.txt")" "malformed user table: malformed users reported"
    assert_eq "CUSTOM-9BAD" "$(cat "$sandbox/etc/bad9.conf")" "malformed user table: user=9bad target intact"
    assert_eq "CUSTOM-EVIL" "$(cat "$sandbox/etc/evil.conf")" "malformed user table: user=../evil target intact"
    assert_eq "CUSTOM-CAP" "$(cat "$sandbox/etc/cap.conf")" "malformed user table: user=Alice target intact"
    assert_eq "ORIGINAL-GOOD" "$(cat "$sandbox/etc/good.conf")" "malformed user table: good sibling still restored"
    local remaining_users
    remaining_users="$(python3 -c 'import json,sys; print(json.dumps([r.get("user") for r in json.load(open(sys.argv[1]))["records"]]))' "$sandbox/manifest/install-manifest.json")"
    assert_contains '"9bad"' "$remaining_users" "malformed user table: user=9bad record kept"
    assert_contains '"../evil"' "$remaining_users" "malformed user table: user=../evil record kept"
    assert_contains '"Alice"' "$remaining_users" "malformed user table: user=Alice record kept"
    assert_eq "3" "$(manifest_record_count "$sandbox")" "malformed user table: only the three malformed records remain (good record dropped)"

    # user="" normalisation: reads as a system record, so under the
    # sandbox system prefix it restores and drops with rc=0.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'ORIGINAL-EMPTY\n' > "$sandbox/backups/manual/empty.conf"
    printf 'CUSTOM-EMPTY\n' > "$sandbox/etc/empty.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/empty.conf" "$sandbox/backups/manual/empty.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "empty user normalisation: user=\"\" record rolls back as system (rc=0)"
    assert_eq "ORIGINAL-EMPTY" "$(cat "$sandbox/etc/empty.conf")" "empty user normalisation: system-scoped target restored"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "empty user normalisation: record dropped after rollback"

    # Valid edge user a-1 (letter, then dash+digit): records and
    # rolls back via the /home/<user> fallback home.
    local atarget="/home/a-1/e.conf"
    if [ "$(id -u)" != "0" ]; then
        fail "Required coverage unavailable: case 136 a-1: not running as root"
    elif [ -e "$atarget" ]; then
        fail "Required coverage unavailable: case 136 a-1: $atarget already exists"
    else
        make_test_sandbox
        sandbox="$LAST_TEST_SANDBOX"
        if [ ! -d /home/a-1 ]; then
            TEST_CREATED_A1_DIR=1
        fi
        sudo mkdir -p /home/a-1
        TEST_CREATED_A1_FILE=1
        printf 'ORIGINAL\n' | sudo tee "$atarget" > /dev/null

        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$3" "audio" 0 "a-1"
        ' "$atarget"

        local rec_user
        rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
        assert_eq "a-1" "$rec_user" "valid edge user: writer records user=a-1"

        printf 'CUSTOM\n' | sudo tee "$atarget" > /dev/null
        run_sandboxed "$sandbox" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        '
        assert_eq "ORIGINAL" "$(cat "$atarget")" "valid edge user: user=a-1 record restored under /home/a-1"
        assert_eq "0" "$(manifest_record_count "$sandbox")" "valid edge user: record dropped after rollback"

        sudo rm -f "$atarget"
        if [ "$TEST_CREATED_A1_DIR" = "1" ]; then
            sudo rmdir /home/a-1 2> /dev/null || true
        fi
    fi

    # Dry-run validator scoping: per-record user/components checks
    # apply only to records attributable to the target component
    # (legacy component match OR components contains it, shared
    # included); another component's malformed user record — and any
    # groups[].user value, which real file rollback never consults —
    # must not warn in the preview.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/demo.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/demo.conf"
    printf 'CUSTOM-OTHER\n' > "$sandbox/etc/other.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": os.path.join(root, "backups", "manual", "demo.conf")},
    {"target": os.path.join(root, "etc", "other.conf"), "component": "power", "components": ["power"], "user": "9bad", "was_existing": True, "backup_path": ""},
]
groups = [{"group": "plugdev", "user": "9bad", "component": "power", "was_member": False}]
json.dump({"version": "2.0", "records": records, "services": [], "groups": groups}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: preview rc=0 with another component's malformed user record"
    if grep -qF "corrupt or unreadable" "$sandbox/out.txt"; then fail "dry validator scoping: other-component malformed user (and groups[].user) does not warn"; else ok; fi
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: demo target unchanged by the preview"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: manifest untouched by the preview"

    # The preview was accurate: a real demo rollback restores.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: real demo rollback succeeds after the clean preview"
    assert_eq "ORIGINAL-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: good demo record restored"
    assert_eq "CUSTOM-OTHER" "$(cat "$sandbox/etc/other.conf")" "dry validator scoping: other-component target untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "dry validator scoping: only the other-component record remains"

    # Same-component malformed user record: warns as before.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/demo.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/demo.conf"
    printf 'CUSTOM-BAD\n' > "$sandbox/etc/bad.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": os.path.join(root, "backups", "manual", "demo.conf")},
    {"target": os.path.join(root, "etc", "bad.conf"), "component": "demo", "components": ["demo"], "user": "9bad", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: same-component malformed preview still rc=0"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry validator scoping: same-component malformed user warns"
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: same-component preview leaves the good target unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: same-component preview leaves the manifest unchanged"

    # Shared record attributable via components (legacy component is
    # the other owner): malformed user still warns for demo.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'CUSTOM-GOOD\n' > "$sandbox/etc/demo.conf"
    printf 'ORIGINAL-GOOD\n' > "$sandbox/backups/manual/demo.conf"
    printf 'CUSTOM-SHARED\n' > "$sandbox/etc/shared.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "demo", "components": ["demo"], "was_existing": True, "backup_path": os.path.join(root, "backups", "manual", "demo.conf")},
    {"target": os.path.join(root, "etc", "shared.conf"), "component": "power", "components": ["power", "demo"], "user": "9bad", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "demo"
    ')"
    assert_eq "0" "$rc" "dry validator scoping: shared malformed preview still rc=0"
    assert_contains "attributed to demo: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "dry validator scoping: shared record attributable via components warns for demo"
    assert_eq "CUSTOM-GOOD" "$(cat "$sandbox/etc/demo.conf")" "dry validator scoping: shared preview leaves the good target unchanged"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry validator scoping: shared preview leaves the manifest unchanged"

    # Dry-run manifest_add_entry scope snippet mirrors the scoped
    # real-writer validation: malformed "components" on an unrelated
    # record must not mask a scope failure for the target being
    # added (dry rc=1 SCOPE_FAIL, like the real writer), while a
    # non-object record anywhere is INDETERMINATE (rc=0 with the
    # skipped-scope warning; the real run aborts).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    {"target": os.path.join(root, "etc", "other.conf"), "component": "power", "components": "bogus", "was_existing": True, "backup_path": ""},
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "1" "$rc" "dry scope snippet scoping: other-target malformed components does not mask SCOPE_FAIL (dry rc=1)"
    assert_contains "target is outside the effective user's home" "$(cat "$sandbox/out.txt")" "dry scope snippet scoping: SCOPE_FAIL warning reported"
    if grep -qF "scope check skipped" "$sandbox/out.txt"; then fail "dry scope snippet scoping: other-target malformed components does not warn scope-check-skipped"; else ok; fi
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry scope snippet scoping: manifest untouched by the dry SCOPE_FAIL"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
records = [
    "bogus-non-object",
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": ""},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "demo" "1" ""
    ')"
    assert_eq "0" "$rc" "dry scope snippet non-object: preview stays rc=0 with a non-object record"
    assert_contains "scope check skipped" "$(cat "$sandbox/out.txt")" "dry scope snippet non-object: skipped-scope warning reported"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "dry scope snippet non-object: manifest untouched by the preview"

    # manifest_recorded_backup_path mirrors manifest_has_target
    # scoping: "components" is validated only for the queried target
    # (unrelated malformed components still returns the recorded
    # path), while a non-object record anywhere is rc=2 corrupt.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
backup = os.path.join(root, "backups", "manual", "demo.conf")
records = [
    {"target": os.path.join(root, "etc", "other.conf"), "component": "power", "components": "bogus", "was_existing": True, "backup_path": ""},
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup_path "$2/etc/demo.conf"
    ')"
    assert_eq "0" "$rc" "recorded path scoping: rc=0 despite unrelated malformed components"
    assert_contains "$sandbox/backups/manual/demo.conf" "$(cat "$sandbox/out.txt")" "recorded path scoping: recorded backup path returned despite unrelated malformed components"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
backup = os.path.join(root, "backups", "manual", "demo.conf")
records = [
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": "bogus", "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup_path "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "recorded path scoping: rc=2 on malformed components for the queried target"
    assert_contains '"components" is not a list of non-empty strings' "$(cat "$sandbox/out.txt")" "recorded path scoping: queried-target malformed components reported corrupt"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox" << 'EOF'
import json, os, sys
mp, root = sys.argv[1], sys.argv[2]
backup = os.path.join(root, "backups", "manual", "demo.conf")
records = [
    123,
    {"target": os.path.join(root, "etc", "demo.conf"), "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup},
]
json.dump({"version": "2.0", "records": records, "services": [], "groups": []}, open(mp, "w"), indent=2)
EOF

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_recorded_backup_path "$2/etc/demo.conf"
    ')"
    assert_eq "2" "$rc" "recorded path scoping: rc=2 on a non-object record anywhere"
    assert_contains '"records" entry is not a JSON object' "$(cat "$sandbox/out.txt")" "recorded path scoping: non-object record reported corrupt"
}

# ---------------------------------------------------------------------------
# 137. user re-scope transitions, shared-by-user records, and user
#     dry-run rollback: system->user upgrade, forced re-scope (accept
#     and reject), components=[audio,power] with user=alice, and a
#     DRY_RUN=1 preview that mutates nothing
# ---------------------------------------------------------------------------
test_user_rescope_shared_and_dry() {
    local sandbox
    local rc
    local rec_user

    #   (a) system -> user upgrade via the co-owner writer path.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/alice"
    local target="$sandbox/home/alice/upgrade.conf"
    printf 'ORIGINAL\n' > "$target"

    run_hatch_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/home/alice/upgrade.conf" "audio"
    '
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "None" "$rec_user" "system-to-user upgrade: first writer records a system (no-user) record"

    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/home/alice/upgrade.conf" "audio" 0 "alice"
    ')"
    assert_eq "0" "$rc" "system-to-user upgrade: co-owner writer with user=alice succeeds"
    assert_contains "upgraded to user-scoped" "$(cat "$sandbox/out.txt")" "system-to-user upgrade: upgrade warning reported"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "system-to-user upgrade: record upgraded to user=alice"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "system-to-user upgrade: baseline fields preserved on upgrade"

    printf 'CUSTOM\n' > "$target"
    run_hatch_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "system-to-user upgrade: upgraded record rolls back under the hatch home"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "system-to-user upgrade: record dropped after rollback"

    #   (b) forced re-scope via manifest_add_entry refresh. was_existing=0
    #       reproduces the legacy "" seed semantics ("" coerced to False).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/bob" "$sandbox/backups/manual"
    target="$sandbox/home/bob/rescope.conf"
    printf 'ORIGINAL\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/rescope.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/rescope.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF

    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/home/bob/rescope.conf" "audio" "0" "" "1" "bob"
    ')"
    assert_eq "0" "$rc" "force re-scope: force refresh with user=bob on a bob-home target succeeds"
    assert_contains "overwrites existing user scope" "$(cat "$sandbox/out.txt")" "force re-scope: scope overwrite warning reported"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "bob" "$rec_user" "force re-scope: record user re-scoped to bob"

    #   (b) rejection: forcing user=bob onto an alice-home target.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/alice" "$sandbox/backups/manual"
    target="$sandbox/home/alice/rescope.conf"
    printf 'ORIGINAL\n' > "$target"
    printf 'ORIGINAL\n' > "$sandbox/backups/manual/rescope.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$target" "$sandbox/backups/manual/rescope.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"

    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/home/alice/rescope.conf" "audio" "0" "" "1" "bob"
    ')"
    assert_eq "1" "$rc" "force re-scope rejection: force user=bob on an alice-home target fails (rc=1)"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "force re-scope rejection: manifest unchanged after the refused force refresh"

    #   (c) shared-by-user: components=[audio, power], user=alice.
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice
    target="/home/alice/shared48.conf"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "power" 0 "alice"
    ' "$target"
    assert_eq '["audio", "power"]|audio|True' "$(manifest_shared_summary "$sandbox" "$target")" "shared user record: writer registers audio+power owners"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "shared user record: record carries user=alice"

    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "shared user: releasing audio succeeds"
    assert_eq "CUSTOM" "$(cat "$target")" "shared user: file kept (mutated content remains) while power still owns it"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$target")" "shared user: record remains with components=[power]"
    rec_user="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("user"))' "$sandbox/manifest/install-manifest.json")"
    assert_eq "alice" "$rec_user" "shared user: remaining record keeps user=alice"

    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    '
    assert_eq "ORIGINAL" "$(cat "$target")" "shared user: last-owner rollback restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "shared user: record dropped after the last owner rolls back"
    # Ownership (#48 finding 6): fixture backup is root-owned, so
    # the restore stays root-owned (counterpart preserved; record
    # user alice is fallback only).
    if [ "$(id -u)" = "0" ]; then
        assert_eq "0" "$(stat -c %u "$target")" "shared user: root-owned backup restored ROOT-owned (counterpart uid preserved)"
        assert_eq "0" "$(stat -c %g "$target")" "shared user: root-owned backup restored with counterpart gid 0"
    else
        ok
    fi
    sudo rm -f "$target"

    #   (d) dry-run rollback of a user=alice record mutates nothing.
    target="/home/alice/cros-test48-dry.conf"

    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    local rec_backup
    rec_backup="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0]["backup_path"])' "$sandbox/manifest/install-manifest.json")"
    cp "$rec_backup" "$sandbox/backup.before"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null

    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "user dry-run: dry rollback of the user=alice record succeeds as a preview"
    assert_eq "CUSTOM" "$(cat "$target")" "user dry-run: target unchanged by the dry rollback"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "user dry-run: record kept after the dry rollback"
    assert_file_unchanged "$rec_backup" "$sandbox/backup.before" "user dry-run: backup untouched by the dry rollback"

    sudo rm -f "$target"
    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 138. moved home / moved config dir (#48 finding 7): an attributable
#     user-scoped record whose canonical home moved (NSS pw_dir
#     change) or whose config dir became an outside symlink fails
#     rc=1 with the record kept (all owners), previews would-fail,
#     and succeeds on retry once scope is restored. Root-only;
#     labeled skip otherwise. (A symlink OF /home/<user> itself
#     cannot escape canonical scope — the target parent and the
#     fallback home prefix realpath through the same link — so the
#     home-move leg moves the NSS home and the symlink leg links
#     the config dir.) Trap-safe: the EXIT trap restores the pw_dir
#     and un-links the config dir even on an assert/early exit.
# ---------------------------------------------------------------------------
test_moved_home_scope_retry() {
    if [ "$(id -u)" != "0" ] || ! id alice > /dev/null 2>&1; then
        fail "Required coverage unavailable: case 138: needs root + real alice account"
        return 0
    fi
    if alice_home_has_non_test_content; then
        fail "Required coverage unavailable: case 138: /home/alice has non-test content"
        return 0
    fi
    local created_alice=0
    [ -d /home/alice ] || created_alice=1
    if [ "$created_alice" = "1" ]; then
        TEST_CREATED_ALICE_DIR=1
    fi
    sudo mkdir -p /home/alice

    # Leg A: NSS home moved (pw_dir -> /var/home/alice).
    local sandbox="/tmp/rollback-test-moved-home"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    local target="/home/alice/cros-test48-moved.conf"
    sudo rm -f "$target"
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null

    local orig_pw_dir rc
    orig_pw_dir="$(getent passwd alice | cut -d: -f6)"
    TEST_MOVED_PW_DIR="$orig_pw_dir"
    TEST_MOVED_PW_ACTIVE=1
    if sudo usermod -d /var/home/alice alice 2> /dev/null; then
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        ')"
        assert_eq "1" "$rc" "moved home: attributable rollback fails rc=1 while the NSS home has moved"
        assert_contains "fix scope and re-run uninstall" "$(cat "$sandbox/out.txt")" "moved home: actionable recovery wording reported"
        assert_eq "CUSTOM" "$(cat "$target")" "moved home: target untouched while out of scope"
        assert_eq "1" "$(manifest_record_count "$sandbox")" "moved home: record kept (all owners) while out of scope"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            export DRY_RUN=1
            source "$1/lib/backup.sh"
            rollback_component "audio"
        ')"
        assert_contains "would fail as out-of-scope" "$(cat "$sandbox/out.txt")" "moved home: dry preview classifies the moved-home record would-fail"
        sudo usermod -d "$orig_pw_dir" alice 2> /dev/null || true
        TEST_MOVED_PW_ACTIVE=0
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
            source "$1/lib/backup.sh"
            rollback_component "audio"
        ')"
        assert_eq "0" "$rc" "moved home: retry succeeds once the NSS home is restored"
        assert_eq "ORIGINAL" "$(cat "$target")" "moved home: retry restores the original under the restored home"
        assert_eq "0" "$(manifest_record_count "$sandbox")" "moved home: record dropped after the successful retry"
    else
        fail "Required coverage unavailable: case 138 moved-home leg: usermod -d /var/home/alice failed"
        sudo usermod -d "$orig_pw_dir" alice 2> /dev/null || true
        TEST_MOVED_PW_ACTIVE=0
    fi
    sudo rm -f "$target"

    # Leg B: config directory replaced by an outside symlink.
    sandbox="/tmp/rollback-test-moved-configdir"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    target="/home/alice/cros48-cfg/link.conf"
    sudo rm -rf /home/alice/cros48-cfg /home/alice/cros48-cfg.real /tmp/cros48-outside-dir
    sudo mkdir -p /home/alice/cros48-cfg /tmp/cros48-outside-dir
    printf 'ORIGINAL\n' | sudo tee "$target" > /dev/null
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    TEST_MOVED_LINK_ACTIVE=1
    sudo mv /home/alice/cros48-cfg /home/alice/cros48-cfg.real
    sudo ln -s /tmp/cros48-outside-dir /home/alice/cros48-cfg
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "linked config dir: attributable rollback fails rc=1 while the config dir escapes the home"
    assert_contains "fix scope and re-run uninstall" "$(cat "$sandbox/out.txt")" "linked config dir: actionable recovery wording reported"
    assert_eq "CUSTOM" "$(cat /home/alice/cros48-cfg.real/link.conf)" "linked config dir: real target untouched while out of scope"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "linked config dir: record kept while out of scope"
    sudo rm -f /home/alice/cros48-cfg
    sudo mv /home/alice/cros48-cfg.real /home/alice/cros48-cfg
    TEST_MOVED_LINK_ACTIVE=0
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "linked config dir: restoring scope alone does not remove drift quarantine"
    assert_eq "CUSTOM" "$(cat "$target")" "linked config dir: quarantined retry preserves current file"
    # A reviewed repair must verify the original referent before clearing
    # the drift marker. Preserve the trusted original canonical key.
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, os, sys
mp, target = sys.argv[1:]
data = json.load(open(mp))
rec, = data["records"]
assert rec["_canonical_key"] == os.path.realpath(target)
assert rec.pop("_rollback_quarantine")["reason"] == "drift"
json.dump(data, open(mp, "w"))
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "linked config dir: retry succeeds after verified repair"
    assert_eq "ORIGINAL" "$(cat "$target")" "linked config dir: retry restores the original"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "linked config dir: record dropped after the successful retry"
    sudo rm -rf /home/alice/cros48-cfg /tmp/cros48-outside-dir

    if [ "$created_alice" = "1" ]; then
        sudo rmdir /home/alice 2> /dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 139. transaction flag (#48 finding 3): hand-seeded removed=false
#     records preserve the current target on rollback (sole owner
#     drops the record untouched; shared release keeps the other
#     owners and the flag); removed=true keeps legacy semantics;
#     non-bool removed fails per-record kept; the
#     manifest_set_removed_flag helper honors absent/corrupt/
#     no-match without writes; removed=false is handled before the
#     scope/release checks and only for attributable records.
#     R3-2 reconciliation (h)-(p): absent+removed=false restores a
#     confined backup (last owner), drops was_existing=false, keeps
#     the record rc=1 when the backup is missing/escaping or scope
#     fails, plus manifest_add_entry $8 / aware $5 threading units.
# ---------------------------------------------------------------------------
test_transaction_removed_flag() {
    local sandbox rc

    # (a) sole-owner removed=false: dry preview + real rollback both
    # preserve V2 and drop the record rc=0 (backup holds V1).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    printf 'V2\n' > "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false sole: dry preview rc=0"
    assert_contains "never removed by install (removed=false)" "$(cat "$sandbox/out.txt")" "removed=false sole: dry preview classifies preserve-without-touch"
    assert_contains "preserving current file" "$(cat "$sandbox/out.txt")" "removed=false sole: dry preview states the file is preserved"
    assert_eq "V2" "$(cat "$sandbox/etc/demo.conf")" "removed=false sole: dry preview leaves V2 untouched"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false sole: dry preview leaves the manifest untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false sole: rollback rc=0"
    assert_eq "V2" "$(cat "$sandbox/etc/demo.conf")" "removed=false sole: target V2 preserved (never removed by install)"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false sole: record dropped without touching the file"

    # (b) shared removed=false: audio release keeps power + flag,
    # file untouched; power (last owner) drops without touching.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    printf 'V2\n' > "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio", "power"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false shared: audio release rc=0"
    assert_eq "V2" "$(cat "$sandbox/etc/demo.conf")" "removed=false shared: file untouched by the release"
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/demo.conf")" "removed=false shared: record kept for power"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "removed=false shared: flag preserved on the released record"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "removed=false shared: last-owner rollback rc=0"
    assert_eq "V2" "$(cat "$sandbox/etc/demo.conf")" "removed=false shared: last owner still preserves V2 untouched"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false shared: record dropped by the last owner"

    # (c) non-bool removed: per-record failure kept rc=1 (dry
    # preview classifies it attributed would-fail).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    printf 'V2\n' > "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": "false"}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_contains "removed is not a boolean" "$(cat "$sandbox/out.txt")" "non-bool removed: dry preview reports the malformed flag"
    assert_contains "attributed to audio: a real rollback would fail this record and keep it" "$(cat "$sandbox/out.txt")" "non-bool removed: dry preview classifies it attributed would-fail"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "non-bool removed: rollback fails rc=1"
    assert_contains "removed is not a boolean" "$(cat "$sandbox/out.txt")" "non-bool removed: failure reported"
    assert_eq "V2" "$(cat "$sandbox/etc/demo.conf")" "non-bool removed: target untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "non-bool removed: record kept for retry"

    # (d) removed=true: legacy semantics (target replaced by backup).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    printf 'V2\n' > "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": True}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=true: rollback rc=0 (legacy semantics)"
    assert_eq "V1" "$(cat "$sandbox/etc/demo.conf")" "removed=true: target restored from backup (legacy semantics)"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=true: record dropped after restore"

    # (e) manifest_set_removed_flag helper contract.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    printf 'V1\n' > "$sandbox/etc/demo.conf"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/demo.conf" "audio"
    '
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/demo.conf" "audio" false
    ')"
    assert_eq "0" "$rc" "flag helper: set false rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "flag helper: removed=false recorded"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/demo.conf" "audio" true
    ')"
    assert_eq "0" "$rc" "flag helper: set true rc=0"
    assert_eq "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "flag helper: removed=true recorded"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/demo.conf" "power" false
    ')"
    assert_eq "0" "$rc" "flag helper: non-attributable component rc=0 no-op"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "flag helper: non-attributable call leaves the manifest byte-identical"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/demo.conf" "audio" yes
    ')"
    assert_eq "1" "$rc" "flag helper: invalid bool argument rc=1"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "flag helper: invalid bool leaves the manifest untouched"
    # Attributable via "components" (legacy component is the other owner).
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/other.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": target, "component": "power", "components": ["power", "audio"], "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    printf 'V1\n' > "$sandbox/etc/other.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/other.conf" "audio" false
    ')"
    assert_eq "0" "$rc" "flag helper: components-attributable set rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/other.conf")" "flag helper: components-attributable record flagged"
    # A mismatched first owner is ambiguous. Refuse a flag update.
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/precedence.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
d["records"].append({"target": target, "component": "audio", "components": ["power"], "was_existing": True, "backup_path": ""})
json.dump(d, open(mp, "w"), indent=2)
EOF
    printf 'V1\n' > "$sandbox/etc/precedence.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/precedence.conf" "audio" false
    ')"
    assert_eq "1" "$rc" "flag helper: contradictory owners rejected"
    assert_eq "None" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/precedence.conf")" "flag helper: contradictory owners leave the record unflagged"
    # Absent manifest: rc=0, nothing created.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/demo.conf" "audio" false
    ')"
    assert_eq "0" "$rc" "flag helper: absent manifest rc=0"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "flag helper: absent manifest stays absent (no file created)"; fi
    # Corrupt manifest: rc=1, byte-identical.
    printf 'GARBAGE NOT JSON\n' > "$sandbox/manifest/install-manifest.json"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/demo.conf" "audio" false
    ')"
    assert_eq "1" "$rc" "flag helper: corrupt manifest rc=1"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "flag helper: corrupt manifest preserved byte-for-byte"

    # (f) non-attributable removed=false: other component rollback
    # leaves record + flag + file untouched rc=0.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    printf 'V2\n' > "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "removed=false non-attributable: other-component rollback rc=0"
    assert_eq "V2" "$(cat "$sandbox/etc/demo.conf")" "removed=false non-attributable: file untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "removed=false non-attributable: record kept"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "removed=false non-attributable: flag untouched"

    # (g) Do not release an unconfirmed record until its scope has
    # been checked, even if the current file is present.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/alice" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/held.conf"
    printf 'V2\n' > "$sandbox/home/alice/held.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/home/alice/held.conf" "$sandbox/backups/manual/held.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "bob", "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "removed=false out-of-scope user record: scope failure"
    assert_eq "V2" "$(cat "$sandbox/home/alice/held.conf")" "removed=false out-of-scope user record: file untouched"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "removed=false out-of-scope user record: record retained"

    # (h) R1: removed=false + ABSENT target + backup present (sole
    # owner): reconciliation restores the backup, then drops.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false absent+backup: dry preview rc=0"
    assert_contains "was never confirmed removed (removed=false) and is absent" "$(cat "$sandbox/out.txt")" "removed=false absent+backup: dry preview classifies the uncertain removal"
    assert_contains "reconciling against recorded backup" "$(cat "$sandbox/out.txt")" "removed=false absent+backup: dry preview states the reconciliation"
    assert_contains "restoring from backup" "$(cat "$sandbox/out.txt")" "removed=false absent+backup: dry preview states the restore"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false absent+backup: dry preview leaves the manifest untouched"
    if [ ! -e "$sandbox/etc/demo.conf" ] && [ ! -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false absent+backup: dry preview still leaves the target absent"; fi
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false absent+backup: rollback rc=0"
    assert_contains "UNCERTAIN REMOVAL" "$(cat "$sandbox/out.txt")" "removed=false absent+backup: rollback reports the uncertain removal"
    assert_eq "V1" "$(cat "$sandbox/etc/demo.conf")" "removed=false absent+backup: target restored from the recorded backup"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false absent+backup: record dropped after the restore"

    # (i) R2: removed=false + absent + recorded backup deleted:
    # rc=1 with the record KEPT (never silently discarded); creating
    # the backup at the recorded path makes the retry succeed.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_contains "recorded backup is missing" "$(cat "$sandbox/out.txt")" "removed=false absent+no-backup: dry preview reports the missing backup"
    assert_contains "would fail (rc=1) and keep the record" "$(cat "$sandbox/out.txt")" "removed=false absent+no-backup: dry preview classifies would-fail-keep"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false absent+no-backup: dry preview leaves the manifest untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "removed=false absent+no-backup: rollback rc=1"
    assert_contains "keeping record" "$(cat "$sandbox/out.txt")" "removed=false absent+no-backup: failure states the record is kept"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "removed=false absent+no-backup: record kept for manual recovery"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "removed=false absent+no-backup: flag preserved on the kept record"
    if [ ! -e "$sandbox/etc/demo.conf" ] && [ ! -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false absent+no-backup: target still absent"; fi
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false absent+no-backup: retry rc=0 once the backup is recreated"
    assert_eq "V1" "$(cat "$sandbox/etc/demo.conf")" "removed=false absent+no-backup: retry restores the recreated backup"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false absent+no-backup: retry drops the record"

    # (j) R3: removed=false + absent + was_existing=false: drop,
    # nothing created (nothing pre-existed to restore).
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": False, "backup_path": "", "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_contains "was_existing=false" "$(cat "$sandbox/out.txt")" "removed=false absent+created-new: dry preview states was_existing=false"
    assert_contains "drop the record without creating anything" "$(cat "$sandbox/out.txt")" "removed=false absent+created-new: dry preview states the drop"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false absent+created-new: dry preview leaves the manifest untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false absent+created-new: rollback rc=0"
    if [ ! -e "$sandbox/etc/demo.conf" ] && [ ! -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false absent+created-new: nothing created in place of the target"; fi
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false absent+created-new: record dropped"

    # (k) R4: removed=false + absent + shared (audio+power): audio
    # releases only (target stays absent, flag preserved); the last
    # owner (power) reconciles and restores.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio", "power"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_contains "was never removed by install (removed=false)" "$(cat "$sandbox/out.txt")" "removed=false absent+shared: dry preview classifies the shared release"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false absent+shared: dry preview leaves the manifest untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false absent+shared: audio release rc=0"
    if [ ! -e "$sandbox/etc/demo.conf" ] && [ ! -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false absent+shared: audio release does NOT restore (target still absent)"; fi
    assert_eq '["power"]|power|True' "$(manifest_shared_summary "$sandbox" "$sandbox/etc/demo.conf")" "removed=false absent+shared: record kept for power"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "removed=false absent+shared: flag preserved on the released record"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "power"
    ')"
    assert_eq "0" "$rc" "removed=false absent+shared: last-owner rollback rc=0"
    assert_eq "V1" "$(cat "$sandbox/etc/demo.conf")" "removed=false absent+shared: last owner restores the backup"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false absent+shared: record dropped by the last owner"

    # (l) R5: removed=false + absent + out-of-scope user (mirror of
    # (g) for the absent case): rc=1, record and owners kept, nothing
    # created outside scope.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/home/alice" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/held.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/home/alice/held.conf" "$sandbox/backups/manual/held.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "bob", "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_contains "would fail as out-of-scope for user" "$(cat "$sandbox/out.txt")" "removed=false absent+out-of-scope: dry preview classifies would-fail"
    assert_contains "keep the record (rc=1)" "$(cat "$sandbox/out.txt")" "removed=false absent+out-of-scope: dry preview states the record is kept"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false absent+out-of-scope: dry preview leaves the manifest untouched"
    rc="$(run_hatch_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "removed=false absent+out-of-scope: rollback rc=1 like present case (g)"
    assert_eq '["audio"]|audio|True' "$(manifest_shared_summary "$sandbox" "$sandbox/home/alice/held.conf")" "removed=false absent+out-of-scope: record and owners kept"
    assert_eq "False" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["records"][0].get("removed"))' "$sandbox/manifest/install-manifest.json")" "removed=false absent+out-of-scope: flag preserved on the kept record"
    if [ ! -e "$sandbox/home/alice/held.conf" ] && [ ! -L "$sandbox/home/alice/held.conf" ]; then ok; else fail "removed=false absent+out-of-scope: nothing created outside scope"; fi

    # (m) R6: removed=false + absent + recorded backup outside the
    # backup base: rc=1 keep, no restore from outside.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'OUTSIDE\n' > "$sandbox/etc/outside.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/etc/outside.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_contains "recorded backup is outside the backup base" "$(cat "$sandbox/out.txt")" "removed=false absent+escape: dry preview reports the confinement escape"
    assert_contains "would fail (rc=1) and keep the record" "$(cat "$sandbox/out.txt")" "removed=false absent+escape: dry preview classifies would-fail-keep"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "removed=false absent+escape: dry preview leaves the manifest untouched"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "1" "$rc" "removed=false absent+escape: rollback rc=1"
    assert_eq "1" "$(manifest_record_count "$sandbox")" "removed=false absent+escape: record kept"
    if [ ! -e "$sandbox/etc/demo.conf" ] && [ ! -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false absent+escape: no restore from outside the backup base"; fi
    assert_eq "OUTSIDE" "$(cat "$sandbox/etc/outside.conf")" "removed=false absent+escape: outside file untouched"

    # (n) R10: present dangling symlink counts as present (lexists)
    # -> preserve + drop; and a symlink backup (confined by parent
    # location) restores as a link for an absent target.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    printf 'V1\n' > "$sandbox/backups/manual/demo.conf"
    ln -s "no-such-target.conf" "$sandbox/etc/demo.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/demo.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false dangling-target: rollback rc=0"
    if [ -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false dangling-target: dangling symlink preserved as present"; fi
    assert_eq "no-such-target.conf" "$(readlink "$sandbox/etc/demo.conf")" "removed=false dangling-target: symlink target unchanged"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false dangling-target: record dropped"
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    ln -s "$sandbox/etc/orig-target.conf" "$sandbox/backups/manual/linkbackup.conf"
    python3 - "$sandbox/manifest/install-manifest.json" "$sandbox/etc/demo.conf" "$sandbox/backups/manual/linkbackup.conf" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "was_existing": True, "backup_path": backup, "removed": False}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "removed=false absent+symlink-backup: rollback rc=0"
    if [ -L "$sandbox/etc/demo.conf" ]; then ok; else fail "removed=false absent+symlink-backup: restored as a symlink"; fi
    assert_eq "$sandbox/etc/orig-target.conf" "$(readlink "$sandbox/etc/demo.conf")" "removed=false absent+symlink-backup: restored link target unchanged"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "removed=false absent+symlink-backup: record dropped"

    # (o) R8: manifest_add_entry $8 units. Field reads go through a
    # python helper printing the bool token / <absent> / NORECORD.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual"
    # New record + $8=false: key present False.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8a.conf" "audio" "1" "$2/backups/manual/r8a.conf" "0" "" "0" "false"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: new record with removed=false rc=0"
    assert_eq "present" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print("present" if "removed" in r else "absent")' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8a.conf")" "add_entry \$8: new record carries the removed key"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8a.conf")" "add_entry \$8: new record removed=False"
    # New record, no $8: key ABSENT (compat pin for existing callers).
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8b.conf" "audio" "1" "$2/backups/manual/r8b.conf"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: new record without \$8 rc=0"
    assert_eq "absent" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print("present" if "removed" in r else "absent")' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8b.conf")" "add_entry \$8: omitted \$8 omits the removed key entirely"
    # Merge true + $8=false: False, baseline preserved; then merge
    # with no $8 preserves the False.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8c.conf" "audio" "1" "$2/backups/manual/r8c-first.conf" "0" "" "0" "true"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: seed true record rc=0"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8c.conf" "audio" "1" "" "0" "" "0" "false"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: merge false rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8c.conf")" "add_entry \$8: merge overwrites true with False"
    assert_eq "$sandbox/backups/manual/r8c-first.conf" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8c.conf")" "add_entry \$8: merge preserves the first backup_path"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8c.conf" "audio" "1" ""
    ')"
    assert_eq "0" "$rc" "add_entry \$8: merge without \$8 rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8c.conf")" "add_entry \$8: omitted \$8 preserves an existing False"
    # Force refresh ($5=1) + $8=false: new backup_path AND False together.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8d.conf" "audio" "1" "$2/backups/manual/r8d-first.conf" "0" "" "0" "true"
        manifest_add_entry "$2/etc/r8d.conf" "audio" "1" "$2/backups/manual/r8d-second.conf" "1" "" "0" "false"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: refresh rc=0"
    assert_eq "$sandbox/backups/manual/r8d-second.conf" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8d.conf")" "add_entry \$8: refresh updates backup_path"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8d.conf")" "add_entry \$8: refresh commits removed=False in the same write"
    # Garbage $8: rc=1 byte-identical.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8a.conf" "audio" "1" "" "0" "" "0" "garbage"
    ')"
    assert_eq "1" "$rc" "add_entry \$8: garbage value rc=1"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "add_entry \$8: garbage value leaves the manifest byte-identical"
    # $7=1 + $8=false on a tracked record: merged + False, baseline kept.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8e.conf" "audio" "1" "$2/backups/manual/r8e.conf" "0" "" "0" "true"
    ')"
    assert_eq "0" "$rc" "add_entry \$7=1\$8: seed rc=0"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8e.conf" "power" "0" "" "0" "" "1" "false"
    ')"
    assert_eq "0" "$rc" "add_entry \$7=1\$8: tracked merge rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8e.conf")" "add_entry \$7=1\$8: tracked merge sets False"
    assert_eq '["audio", "power"]' "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(json.dumps(r.get("components")))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8e.conf")" "add_entry \$7=1\$8: tracked merge adds the co-owner"
    assert_eq "$sandbox/backups/manual/r8e.conf" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8e.conf")" "add_entry \$7=1\$8: tracked merge preserves the baseline"
    # register_dependency_if_tracked preserves an existing False.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        register_dependency_if_tracked "$2/etc/r8a.conf" "graphics"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: register_dependency rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8a.conf")" "add_entry \$8: register_dependency preserves False"
    assert_eq '["audio", "graphics"]' "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(json.dumps(r.get("components")))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r8a.conf")" "add_entry \$8: register_dependency adds the co-owner"
    # DRY_RUN $8=false on an existing manifest: rc=0, byte-identical.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r8a.conf" "audio" "1" "" "0" "" "0" "false"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: dry-run rc=0"
    assert_contains "removed=false" "$(cat "$sandbox/out.txt")" "add_entry \$8: dry-run preview names removed=false"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "add_entry \$8: dry-run leaves the manifest byte-identical"
    # Fresh sandbox: DRY_RUN creates nothing; $7=1 untracked rc=3
    # creates no manifest file.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "audio" "1" "" "0" "" "0" "false"
    ')"
    assert_eq "0" "$rc" "add_entry \$8: dry-run on absent manifest rc=0"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "add_entry \$8: dry-run creates no manifest file"; fi
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/demo.conf" "audio" "0" "" "0" "" "1" "false"
    ')"
    assert_eq "3" "$rc" "add_entry \$7=1\$8: untracked require-existing rc=3"
    if [ ! -f "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "add_entry \$7=1\$8: untracked require-existing creates no manifest file"; fi

    # (p) R9: backup_file_manifest_aware $5 units.
    make_test_sandbox
    sandbox="$LAST_TEST_SANDBOX"
    mkdir -p "$sandbox/etc" "$sandbox/backups/manual" "$sandbox/stub"
    printf 'V1\n' > "$sandbox/etc/r9a.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/r9a.conf" "audio" "0" "" "false"
    ')"
    assert_eq "0" "$rc" "aware \$5: first-install rc=0"
    r9a_backup="$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9a.conf")"
    assert_eq "V1" "$(cat "$r9a_backup")" "aware \$5: first-install backup holds V1"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9a.conf")" "aware \$5: first-install commits removed=False with the baseline"
    # Tracked force=0 aware(…,false) on a true record resets the
    # flag and retains the first backup_path.
    printf 'V1\n' > "$sandbox/backups/manual/r9b.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_add_entry "$2/etc/r9b.conf" "audio" "1" "$2/backups/manual/r9b.conf" "0" "" "0" "true"
    ')"
    assert_eq "0" "$rc" "aware \$5: seed true record rc=0"
    printf 'V1\n' > "$sandbox/etc/r9b.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/r9b.conf" "audio" "0" "" "false"
    ')"
    assert_eq "0" "$rc" "aware \$5: tracked force=0 rc=0"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9b.conf")" "aware \$5: tracked force=0 resets true to False"
    assert_eq "$sandbox/backups/manual/r9b.conf" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9b.conf")" "aware \$5: tracked force=0 retains the first backup_path"
    # Force=1 refresh updates backup_path and flag together.
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        manifest_set_removed_flag "$2/etc/r9b.conf" "audio" true
    ')"
    assert_eq "0" "$rc" "aware \$5: re-seed true rc=0"
    printf 'V2\n' > "$sandbox/etc/r9b.conf"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/r9b.conf" "audio" "1" "" "false"
    ')"
    assert_eq "0" "$rc" "aware \$5: force refresh rc=0"
    r9b_backup="$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9b.conf")"
    if [ "$r9b_backup" != "$sandbox/backups/manual/r9b.conf" ]; then ok; else fail "aware \$5: force refresh records a fresh backup_path"; fi
    assert_eq "V2" "$(cat "$r9b_backup")" "aware \$5: force refresh backup holds V2"
    assert_eq "False" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("removed"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9b.conf")" "aware \$5: force refresh commits removed=False with the new baseline"
    # Garbage $5: rc=1, no backup/write.
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    r9_files_before="$(find "$sandbox/backups" -type f -print | wc -l | tr -d '[:space:]')"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/r9b.conf" "audio" "1" "" "yes"
    ')"
    assert_eq "1" "$rc" "aware \$5: garbage value rc=1"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "aware \$5: garbage value leaves the manifest byte-identical"
    assert_eq "$r9_files_before" "$(find "$sandbox/backups" -type f -print | wc -l | tr -d '[:space:]')" "aware \$5: garbage value creates no backup"
    # Failing sudo-python writer: rc=1, prior record (flag+baseline)
    # byte-identical, no orphan backup left.
    cat > "$sandbox/stub/sudo" << 'EOF'
#!/usr/bin/env bash
if [[ $1 == python3 && $2 == -c && $3 == *"rec_user, require_existing_arg, prefixes, removed_arg, ancestors_arg = sys.argv[8:13]"* ]]; then
    echo "simulated manifest write failure" >&2
    exit 1
fi
exec /usr/bin/sudo "$@"
EOF
    chmod +x "$sandbox/stub/sudo"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export PATH="$2/stub:$PATH"
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$2/etc/r9b.conf" "audio" "1" "" "false"
    ')"
    assert_eq "1" "$rc" "aware \$5: failing writer rc=1"
    assert_contains "simulated manifest write failure" "$(cat "$sandbox/out.txt")" "aware failure reached the writer"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "aware \$5: failing writer leaves the prior record byte-identical"
    assert_eq "$r9b_backup" "$(python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]; print(r.get("backup_path"))' "$sandbox/manifest/install-manifest.json" "$sandbox/etc/r9b.conf")" "aware \$5: failing writer retains the prior baseline path"
    assert_eq "$r9_files_before" "$(find "$sandbox/backups" -type f -print | wc -l | tr -d '[:space:]')" "aware \$5: failing writer leaves no orphan backup"
}

# ---------------------------------------------------------------------------
# 140 helpers: fixture tree for test_backup_store_integrity_ancestors.
# Distinct uid/gid/mode per level so fallback homogenisation (record
# user primary gid, or root-stub backup counterparts) is detectable:
#   .config     alice:cros48grp        750
#   wireplumber alice:<primary>        751
#   conf.d      alice:cros48grp        750
# plus an intentional root-owned file and a non-primary-gid file.
# ---------------------------------------------------------------------------
_r35_reset_fixture() {
    local root_file="/home/alice/.config/wireplumber/conf.d/cros48-r35-root.conf"
    local owned_file="/home/alice/.config/wireplumber/conf.d/cros48-r35-owned.conf"
    sudo rm -rf /home/alice/.config
    sudo mkdir -p "$(dirname "$owned_file")"
    TEST_CREATED_CROS48_CONFIG=1
    printf 'ROOT-ORIGINAL\n' | sudo tee "$root_file" > /dev/null
    sudo chown "root:root" "$root_file"
    sudo chmod 640 "$root_file"
    printf 'OWNED-ORIGINAL\n' | sudo tee "$owned_file" > /dev/null
    sudo chown "alice:cros48grp" "$owned_file"
    sudo chmod 644 "$owned_file"
    sudo chown "alice:cros48grp" /home/alice/.config
    sudo chmod 750 /home/alice/.config
    sudo chown "alice:$(id -gn alice)" /home/alice/.config/wireplumber
    sudo chmod 751 /home/alice/.config/wireplumber
    sudo chown "alice:cros48grp" /home/alice/.config/wireplumber/conf.d
    sudo chmod 750 /home/alice/.config/wireplumber/conf.d
}

_r35_cleanup_fixture() {
    sudo rm -rf /home/alice/.config/wireplumber
    sudo rmdir /home/alice/.config 2> /dev/null || true
    TEST_CREATED_CROS48_CONFIG=0
}

# ---------------------------------------------------------------------------
# 140. backup-store integrity / ancestor metadata (#48 R3-5): the
#     backup tree stays root/admin-owned (755) after a real-root
#     backup of a user-owned tree — source ancestor uid/gid/mode is
#     recorded as manifest metadata instead, and restore applies it
#     to recreated destination parents only. Legs: (1) store
#     integrity + metadata + missing-parent restore incl. an
#     intentional root-owned file; (2) pre-existing parent untouched
#     in owner AND mode; (3) missing metadata entry -> record-user
#     fallback (never the root stub); (4) tampered metadata ->
#     per-entry warn + fallback, record still succeeds; (5) legacy
#     hand-seeded record (no ancestors field) -> counterpart branch;
#     (6) dry-run touches nothing; (7) non-UTF8 ancestor name ->
#     capture warns + skips only the unencodable levels, backup and
#     rollback still succeed (record-user fallback per skipped
#     level, recorded metadata above); (8) non-normalized target
#     ("//", "/./", "..") -> captured ancestor paths normalized.
# ---------------------------------------------------------------------------
test_backup_store_integrity_ancestors() {
    if alice_home_has_non_test_content; then
        fail "refusing to run case 140: /home/alice has non-test content"
        return 0
    fi
    if [ "$(id -u)" != "0" ] || ! id alice > /dev/null 2>&1; then
        fail "Required coverage unavailable: case 140: needs root + real alice account"
        return 0
    fi
    local grp_gid=""
    if getent group cros48grp > /dev/null 2>&1; then
        grp_gid="$(getent group cros48grp | cut -d: -f3)"
    elif groupadd cros48grp 2> /dev/null; then
        TEST_CREATED_CROS48GRP=1
        grp_gid="$(getent group cros48grp | cut -d: -f3)"
    fi
    if [ -z "$grp_gid" ]; then
        fail "Required coverage unavailable: case 140: cros48grp unavailable"
        return 0
    fi
    local alice_uid="" alice_primary_gid=""
    alice_uid="$(id -u alice)"
    alice_primary_gid="$(id -g alice)"
    local root_file="/home/alice/.config/wireplumber/conf.d/cros48-r35-root.conf"
    local owned_file="/home/alice/.config/wireplumber/conf.d/cros48-r35-owned.conf"
    local sandbox="" target="" rc=""
    local rec_backup="" root_backup="" backup_alice_dir=""
    local store_level=""

    # Leg 1: store integrity after backup + recorded metadata +
    # missing-parent restore (both files via the real writer).
    sandbox="/tmp/rollback-test-user-backup-integrity"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$root_file"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$owned_file"
    rec_backup="$(python3 -c 'import json,sys; print([x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]["backup_path"])' "$sandbox/manifest/install-manifest.json" "$owned_file")"
    root_backup="$(python3 -c 'import json,sys; print([x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]["backup_path"])' "$sandbox/manifest/install-manifest.json" "$root_file")"
    backup_alice_dir="$(dirname "$(dirname "$(dirname "$(dirname "$rec_backup")")")")"
    local timestamp_dir
    timestamp_dir="$(dirname "$(dirname "$backup_alice_dir")")"
    assert_eq "0:700" "$(stat -c %u:%a "$timestamp_dir")" "case140 user snapshot has a root-private boundary"
    # Simulate an upgrade with an exposed, user-owned original. Reinstall
    # and rollback must both refuse it until the administrator verifies
    # the original and protects the dedicated timestamp directory.
    chmod 0755 "$timestamp_dir"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before-upgrade"
    if ! sudo -u alice test -w "$rec_backup"; then fail "case140 old layout must expose the saved override to alice"; fi
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/upgrade.out" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" audio 0 alice
    ' "$owned_file")"
    assert_eq 1 "$rc" "case140 first-wins refuses an exposed backup"
    assert_contains "Unsafe backup snapshot" "$(cat "$sandbox/upgrade.out")" "case140 identifies the unsafe upgrade"
    if cmp -s "$sandbox/before-upgrade" "$sandbox/manifest/install-manifest.json"; then ok; else fail "case140 failed upgrade rewrote manifest"; fi
    assert_eq "OWNED-ORIGINAL" "$(cat "$rec_backup")" "case140 verify trusted original before migration"
    chmod 0700 "$timestamp_dir"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" audio 0 alice
    ' "$owned_file"
    assert_eq "$alice_uid" "$(sudo -u alice id -u)" "case140 probe runs as unprivileged alice"
    if ! sudo -u alice test -x "$sandbox/backups"; then
        fail "case140 probe cannot reach the backup base"
    elif sudo -u alice python3 -I -c '
import os, sys
if os.geteuid() == 0:
    sys.exit(1)
try:
    with open(sys.argv[1], "ab") as stream:
        stream.write(b"tampered")
except PermissionError:
    sys.exit(0)
sys.exit(1)
' "$rec_backup"; then
        ok
    else
        fail "case140 expected PermissionError writing the stored baseline as alice"
    fi
    assert_eq "OWNED-ORIGINAL" "$(cat "$rec_backup")" "case140 protected baseline content"
    for store_level in "$(dirname "$backup_alice_dir")" "$backup_alice_dir" "$backup_alice_dir/.config" "$backup_alice_dir/.config/wireplumber" "$backup_alice_dir/.config/wireplumber/conf.d"; do
        assert_eq "0" "$(stat -c %u "$store_level")" "case140 store after backup: $store_level is root uid (independent of source owners)"
        assert_eq "0" "$(stat -c %g "$store_level")" "case140 store after backup: $store_level is root gid (independent of source owners)"
        assert_eq "755" "$(stat -c %a "$store_level")" "case140 store after backup: $store_level keeps mkdir mode 755 (not a source 750/751)"
    done
    assert_eq "0" "$(stat -c %u "$root_backup")" "case140: backup of intentional root-owned file stays root uid (cp -a)"
    assert_eq "0" "$(stat -c %g "$root_backup")" "case140: backup of intentional root-owned file stays root gid (cp -a)"
    assert_eq "640" "$(stat -c %a "$root_backup")" "case140: backup file mode preserved by cp -a (640)"
    assert_eq "$alice_uid" "$(stat -c %u "$rec_backup")" "case140: backup of alice-owned file preserves uid (cp -a)"
    assert_eq "$grp_gid" "$(stat -c %g "$rec_backup")" "case140: backup of alice-owned file preserves non-primary gid (cp -a)"
    assert_eq "644" "$(stat -c %a "$rec_backup")" "case140: backup file mode preserved by cp -a (644)"
    assert_eq "$alice_uid:$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$owned_file" "/home/alice/.config")" "case140 metadata: owned record .config uid/gid/mode(750=488)"
    assert_eq "$alice_uid:$alice_primary_gid:489" "$(manifest_ancestor_entry "$sandbox" "$owned_file" "/home/alice/.config/wireplumber")" "case140 metadata: owned record wireplumber uid/gid/mode(751=489)"
    assert_eq "$alice_uid:$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$owned_file" "/home/alice/.config/wireplumber/conf.d")" "case140 metadata: owned record conf.d uid/gid/mode(750=488)"
    assert_eq "$alice_uid:$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$root_file" "/home/alice/.config")" "case140 metadata: root-file record also carries .config ancestor metadata"
    assert_eq "$alice_uid:$alice_primary_gid:489" "$(manifest_ancestor_entry "$sandbox" "$root_file" "/home/alice/.config/wireplumber")" "case140 metadata: root-file record also carries wireplumber ancestor metadata"
    printf 'ROOT-CUSTOM\n' | sudo tee "$root_file" > /dev/null
    printf 'OWNED-CUSTOM\n' | sudo tee "$owned_file" > /dev/null
    sudo rm -rf /home/alice/.config
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "case140 missing parents: rollback succeeds recreating the chain from recorded metadata"
    assert_eq "ROOT-ORIGINAL" "$(cat "$root_file")" "case140 missing parents: intentional root-owned file content restored"
    assert_eq "OWNED-ORIGINAL" "$(cat "$owned_file")" "case140 missing parents: alice-owned file content restored"
    assert_eq "$alice_uid" "$(stat -c %u /home/alice/.config)" "case140 missing parents: recreated .config uid from recorded metadata"
    assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config)" "case140 missing parents: recreated .config gid from recorded metadata (cros48grp, not fallback, not root stub)"
    assert_eq "750" "$(stat -c %a /home/alice/.config)" "case140 missing parents: recreated .config mode from recorded metadata (750)"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "case140 missing parents: recreated wireplumber gid from recorded metadata (alice primary)"
    assert_eq "751" "$(stat -c %a /home/alice/.config/wireplumber)" "case140 missing parents: recreated wireplumber mode from recorded metadata (751)"
    assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "case140 missing parents: recreated conf.d gid from recorded metadata (cros48grp)"
    assert_eq "750" "$(stat -c %a /home/alice/.config/wireplumber/conf.d)" "case140 missing parents: recreated conf.d mode from recorded metadata (750)"
    assert_eq "0" "$(stat -c %u "$root_file")" "case140 missing parents: restored root-owned file stays root uid via cp -a counterpart (not metadata)"
    assert_eq "0" "$(stat -c %g "$root_file")" "case140 missing parents: restored root-owned file stays root gid via cp -a counterpart (not metadata)"
    assert_eq "640" "$(stat -c %a "$root_file")" "case140 missing parents: restored root-owned file mode 640"
    assert_eq "644" "$(stat -c %a "$owned_file")" "case140 restored original mode after denied write"
    assert_eq "$alice_uid" "$(stat -c %u "$owned_file")" "case140 missing parents: restored owned file uid from cp -a counterpart"
    assert_eq "$grp_gid" "$(stat -c %g "$owned_file")" "case140 missing parents: restored owned file non-primary gid from cp -a counterpart"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "case140 missing parents: both records dropped after rollback"
    for store_level in "$backup_alice_dir/.config" "$backup_alice_dir/.config/wireplumber/conf.d"; do
        assert_eq "0" "$(stat -c %u "$store_level")" "case140 store after restore: $store_level still root uid (rollback does not chown the store)"
        assert_eq "755" "$(stat -c %a "$store_level")" "case140 store after restore: $store_level still mode 755 (rollback does not chmod the store)"
    done
    _r35_cleanup_fixture

    # Leg 2: pre-existing parent untouched in owner AND mode;
    # deeper recreated dirs take recorded metadata.
    sandbox="/tmp/rollback-test-user-backup-integrity-existing"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    target="$owned_file"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    sudo rm -rf /home/alice/.config/wireplumber
    sudo chown "root:root" /home/alice/.config
    sudo chmod 700 /home/alice/.config
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "case140 existing parent: rollback succeeds recreating only the deeper chain"
    assert_eq "OWNED-ORIGINAL" "$(cat "$target")" "case140 existing parent: file content restored"
    assert_eq "0" "$(stat -c %u /home/alice/.config)" "case140 existing parent: pre-existing .config keeps sentinel root uid (not chowned)"
    assert_eq "0" "$(stat -c %g /home/alice/.config)" "case140 existing parent: pre-existing .config keeps sentinel root gid (not chowned)"
    assert_eq "700" "$(stat -c %a /home/alice/.config)" "case140 existing parent: pre-existing .config keeps sentinel mode 700 (not chmodded)"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "case140 existing parent: recreated wireplumber gid from recorded metadata"
    assert_eq "751" "$(stat -c %a /home/alice/.config/wireplumber)" "case140 existing parent: recreated wireplumber mode from recorded metadata (751)"
    assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "case140 existing parent: recreated conf.d gid from recorded metadata"
    assert_eq "750" "$(stat -c %a /home/alice/.config/wireplumber/conf.d)" "case140 existing parent: recreated conf.d mode from recorded metadata (750)"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "case140 existing parent: record dropped after rollback"
    _r35_cleanup_fixture

    # Leg 3: missing metadata entry for conf.d -> warn + record-user
    # fallback for that level only (proves the list discriminator:
    # the root-stub counterpart is NOT consulted).
    sandbox="/tmp/rollback-test-user-backup-integrity-missing-entry"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    target="$owned_file"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
for r in d["records"]:
    if r.get("target") == target:
        r["ancestors"] = [e for e in r.get("ancestors", []) if e.get("path") != "/home/alice/.config/wireplumber/conf.d"]
json.dump(d, open(mp, "w"), indent=2)
EOF
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    sudo rm -rf /home/alice/.config
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "case140 missing entry: rollback still succeeds (fallback, not per-record failure)"
    assert_contains "ancestors metadata" "$(cat "$sandbox/out.txt")" "case140 missing entry: fallback warning names ancestors metadata"
    assert_contains "falling back to record user" "$(cat "$sandbox/out.txt")" "case140 missing entry: warning names the record-user fallback"
    assert_eq "OWNED-ORIGINAL" "$(cat "$target")" "case140 missing entry: file content restored"
    assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config)" "case140 missing entry: .config still takes recorded metadata gid (cros48grp)"
    assert_eq "750" "$(stat -c %a /home/alice/.config)" "case140 missing entry: .config still takes recorded metadata mode (750)"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "case140 missing entry: wireplumber still takes recorded metadata gid"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "case140 missing entry: conf.d falls back to record user primary gid (not recorded cros48grp, not root stub 0)"
    assert_eq "755" "$(stat -c %a /home/alice/.config/wireplumber/conf.d)" "case140 missing entry: conf.d keeps makedirs mode (no recorded mode for the fallback level)"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "case140 missing entry: record dropped after rollback"
    _r35_cleanup_fixture

    # Leg 4: tampered metadata (string uid on .config, out-of-range
    # mode on wireplumber, out-of-scope path on conf.d) -> per-entry
    # warn + fallback, rollback still succeeds and drops the record.
    sandbox="/tmp/rollback-test-user-backup-integrity-tampered"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    target="$owned_file"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'EOF'
import json, sys
mp, target = sys.argv[1], sys.argv[2]
d = json.load(open(mp))
for r in d["records"]:
    if r.get("target") == target:
        for e in r.get("ancestors", []):
            if e.get("path") == "/home/alice/.config":
                e["uid"] = "alice"
            elif e.get("path") == "/home/alice/.config/wireplumber":
                e["mode"] = 999999
            elif e.get("path") == "/home/alice/.config/wireplumber/conf.d":
                e["path"] = "/etc/passwd"
json.dump(d, open(mp, "w"), indent=2)
EOF
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    sudo rm -rf /home/alice/.config
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "case140 tampered metadata: rollback still succeeds (no per-record failure for auxiliary metadata)"
    assert_contains "ancestors" "$(cat "$sandbox/out.txt")" "case140 tampered metadata: warnings name the ancestors field"
    assert_contains 'invalid "ancestors" mode' "$(cat "$sandbox/out.txt")" "case140 tampered metadata: invalid mode is reported and dropped"
    assert_eq "OWNED-ORIGINAL" "$(cat "$target")" "case140 tampered metadata: file content still restored from the confined backup"
    assert_eq "$grp_gid" "$(stat -c %g "$target")" "case140 tampered metadata: restored file keeps cp -a counterpart gid"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config)" "case140 tampered metadata: .config (string uid dropped) falls back to record user primary gid"
    assert_eq "755" "$(stat -c %a /home/alice/.config)" "case140 tampered metadata: .config keeps makedirs mode (entry dropped)"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "case140 tampered metadata: wireplumber ownership still recorded alice primary (mode dropped only)"
    assert_eq "755" "$(stat -c %a /home/alice/.config/wireplumber)" "case140 tampered metadata: wireplumber keeps makedirs mode (invalid recorded mode not applied)"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "case140 tampered metadata: conf.d (out-of-scope path dropped) falls back to record user primary gid"
    assert_eq "755" "$(stat -c %a /home/alice/.config/wireplumber/conf.d)" "case140 tampered metadata: conf.d keeps makedirs mode"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "case140 tampered metadata: record dropped after rollback (not kept as failed)"
    _r35_cleanup_fixture

    # Leg 5: legacy hand-seeded record (manual backup with
    # old-writer chowned ancestors, manifest WITHOUT ancestors) ->
    # recreated parents take counterpart owners, modes stay default.
    sandbox="/tmp/rollback-test-user-backup-integrity-legacy"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    target="$owned_file"
    local legacy_backup="$sandbox/backups/manual/home/alice/.config/wireplumber/conf.d/cros48-r35-owned.conf"
    sudo mkdir -p "$(dirname "$legacy_backup")"
    sudo cp -a "$target" "$legacy_backup"
    sudo chown "alice:cros48grp" "$sandbox/backups/manual/home/alice/.config"
    sudo chown "alice:$(id -gn alice)" "$sandbox/backups/manual/home/alice"
    sudo chown "alice:$(id -gn alice)" "$sandbox/backups/manual/home/alice/.config/wireplumber"
    sudo chown "alice:cros48grp" "$sandbox/backups/manual/home/alice/.config/wireplumber/conf.d"
    sudo python3 - "$sandbox/manifest/install-manifest.json" "$target" "$legacy_backup" << 'EOF'
import json, sys
mp, target, backup = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"version": "2.0", "records": [{"target": target, "component": "audio", "components": ["audio"], "user": "alice", "was_existing": True, "backup_path": backup}], "services": [], "groups": []}
json.dump(d, open(mp, "w"), indent=2)
EOF
    assert_eq "ABSENT" "$(manifest_ancestor_entry "$sandbox" "$target" "/home/alice/.config")" "case140 legacy leg: hand-seeded record carries no ancestors field"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/unsafe-legacy.out" '
        source "$1/lib/backup.sh"
        rollback_component audio
    ')"
    assert_eq 1 "$rc" "case140 unsafe legacy ancestors prevent rollback"
    assert_eq "CUSTOM" "$(cat "$target")" "case140 unsafe legacy snapshot leaves the live file intact"
    assert_eq "OWNED-ORIGINAL" "$(cat "$legacy_backup")" "case140 verify trusted legacy content before migration"
    chmod 0700 "$sandbox/backups/manual"
    sudo rm -rf /home/alice/.config
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "case140 legacy leg: rollback succeeds via the counterpart branch"
    assert_eq "OWNED-ORIGINAL" "$(cat "$target")" "case140 legacy leg: file content restored"
    assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config)" "case140 legacy leg: recreated .config gid from chowned backup counterpart (cros48grp)"
    assert_eq "755" "$(stat -c %a /home/alice/.config)" "case140 legacy leg: recreated .config keeps makedirs mode (legacy branch restores no modes)"
    assert_eq "$alice_primary_gid" "$(stat -c %g /home/alice/.config/wireplumber)" "case140 legacy leg: recreated wireplumber gid from backup counterpart"
    assert_eq "$grp_gid" "$(stat -c %g /home/alice/.config/wireplumber/conf.d)" "case140 legacy leg: recreated conf.d gid from backup counterpart (cros48grp)"
    assert_eq "0" "$(manifest_record_count "$sandbox")" "case140 legacy leg: record dropped after rollback"
    _r35_cleanup_fixture

    # Leg 6: dry-run touches nothing (manifest, destination, store).
    sandbox="/tmp/rollback-test-user-backup-integrity-dry"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    target="$owned_file"
    run_sandboxed "$sandbox" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$target"
    rec_backup="$(python3 -c 'import json,sys; print([x for x in json.load(open(sys.argv[1]))["records"] if x.get("target")==sys.argv[2]][0]["backup_path"])' "$sandbox/manifest/install-manifest.json" "$target")"
    backup_alice_dir="$(dirname "$(dirname "$(dirname "$(dirname "$rec_backup")")")")"
    printf 'CUSTOM\n' | sudo tee "$target" > /dev/null
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export DRY_RUN=1
        source "$1/lib/backup.sh"
        rollback_component "audio"
    ')"
    assert_eq "0" "$rc" "case140 dry-run: preview succeeds rc=0"
    assert_file_unchanged "$sandbox/manifest/install-manifest.json" "$sandbox/manifest.before" "case140 dry-run: manifest byte-identical"
    assert_eq "CUSTOM" "$(cat "$target")" "case140 dry-run: destination file untouched"
    assert_eq "750" "$(stat -c %a /home/alice/.config)" "case140 dry-run: destination parent mode untouched"
    assert_eq "0" "$(stat -c %u "$backup_alice_dir/.config")" "case140 dry-run: backup ancestor still root uid"
    assert_eq "755" "$(stat -c %a "$backup_alice_dir/.config")" "case140 dry-run: backup ancestor still mode 755"
    _r35_cleanup_fixture

    # Leg 7: strict manifest paths reject a non-UTF8 ancestor. A failed
    # writer must leave the source intact with no unusable rollback entry.
    sandbox="/tmp/rollback-test-user-backup-integrity-nonutf8"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    local bad_dir="" bad_sub="" nonutf8_file=""
    bad_dir="$(printf '/home/alice/.config/cros48-r35-bad\xff\xfe')"
    bad_sub="$bad_dir/cros48-r35-sub"
    nonutf8_file="$bad_sub/cros48-r35-nonutf8.conf"
    sudo rm -rf /home/alice/.config
    sudo mkdir -p "$bad_sub"
    TEST_CREATED_CROS48_CONFIG=1
    printf 'NONUTF8-ORIGINAL\n' | sudo tee "$nonutf8_file" > /dev/null
    sudo chown "alice:cros48grp" "$nonutf8_file"
    sudo chmod 644 "$nonutf8_file"
    sudo chown "alice:cros48grp" "$bad_sub"
    sudo chmod 751 "$bad_sub"
    sudo chown "alice:cros48grp" "$bad_dir"
    sudo chmod 750 "$bad_dir"
    sudo chown "alice:cros48grp" /home/alice/.config
    sudo chmod 750 /home/alice/.config
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        export LC_ALL=C.UTF-8
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$nonutf8_file")"
    assert_eq "1" "$rc" "case140 nonutf8: strict manifest writer refuses non-UTF8 target"
    assert_contains "target path unusable" "$(cat "$sandbox/out.txt")" "case140 nonutf8: unencodable path is reported"
    assert_eq "NONUTF8-ORIGINAL" "$(cat "$nonutf8_file")" "case140 nonutf8: original content preserved"
    assert_eq "$grp_gid" "$(stat -c %g "$nonutf8_file")" "case140 nonutf8: original group preserved"
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "case140 nonutf8: refused path must not create manifest"; fi
    assert_eq "0" "$(find "$sandbox/backups" -type f | wc -l)" "case140 nonutf8: failed record does not leave a backup"
    sudo rm -rf "$bad_dir"
    _r35_cleanup_fixture

    # Leg 8: non-normalized target ("//", "/./" and ".." segments
    # threaded via aware directly) -> captured ancestor paths are
    # normalized (the rollback reader drops non-normalized
    # entries, which would silently lose the metadata).
    sandbox="/tmp/rollback-test-user-backup-integrity-normpath"
    rm -rf "$sandbox"
    mkdir -p "$sandbox/backups" "$sandbox/manifest"
    _r35_reset_fixture
    local norm_target="/home/alice/.config//wireplumber/./conf.d/../conf.d/cros48-r35-owned.conf"
    local norm_check=""
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out.txt" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" "audio" 0 "alice"
    ' "$norm_target")"
    assert_eq "0" "$rc" "case140 normpath: aware backup of a //./.. target succeeds rc=0"
    assert_eq "$alice_uid:$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$norm_target" "/home/alice/.config")" "case140 normpath: .config ancestor recorded at its normalized path"
    assert_eq "$alice_uid:$alice_primary_gid:489" "$(manifest_ancestor_entry "$sandbox" "$norm_target" "/home/alice/.config/wireplumber")" "case140 normpath: wireplumber ancestor recorded at its normalized path"
    assert_eq "$alice_uid:$grp_gid:488" "$(manifest_ancestor_entry "$sandbox" "$norm_target" "/home/alice/.config/wireplumber/conf.d")" "case140 normpath: conf.d ancestor recorded at its normalized path"
    norm_check="$(python3 -c '
import json, os, sys
mp, target = sys.argv[1], sys.argv[2]
for r in json.load(open(mp)).get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        paths = [e.get("path", "") for e in r.get("ancestors", []) if isinstance(e, dict)]
        print(bool(paths) and all(p == os.path.normpath(p) and "//" not in p and "/./" not in p and "/../" not in p for p in paths))
        raise SystemExit
print(False)
' "$sandbox/manifest/install-manifest.json" "$norm_target")"
    assert_eq "True" "$norm_check" "case140 normpath: manifest ancestor entries contain no //, /./ or /../ segments"
    cp "$sandbox/manifest/install-manifest.json" "$sandbox/before-reuse"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/reuse.out" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" audio 0 alice
    ' "$norm_target")"
    assert_eq 0 "$rc" "case140 normpath: first-wins can verify and reuse the stored copy"
    if cmp -s "$sandbox/before-reuse" "$sandbox/manifest/install-manifest.json"; then ok; else fail "case140 normpath: reuse replaced the original record"; fi
    _r35_cleanup_fixture

    if [ "$TEST_CREATED_CROS48GRP" = "1" ]; then
        sudo groupdel cros48grp 2> /dev/null || true
        TEST_CREATED_CROS48GRP=0
    fi
}

# Use real credentials in this disposable container. Only the test driver
# is readable by alice; the original and saved ALSA file are root-private.
test_private_alsa_probes() {
    make_test_sandbox
    local sandbox="$LAST_TEST_SANDBOX" result
    id alice > /dev/null
    chmod 755 "$sandbox"
    mkdir -m 700 "$sandbox/alsa" "$sandbox/backups/private"
    mkdir "$sandbox/audio" "$sandbox/lib"
    cp "$REPO_ROOT/audio/install-audio.sh" "$sandbox/audio/"
    cp "$REPO_ROOT"/lib/*.sh "$sandbox/lib/"
    : > "$sandbox/alsa/asound.state"
    printf 'original\n' > "$sandbox/backups/private/original"
    cat > "$sandbox/probe" << 'EOF'
#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"
export LOG_FILE=/dev/null CROS_ENABLEMENT_MANIFEST_DIR="$PWD/manifest" CROS_ENABLEMENT_BACKUP_DIR="$PWD/backups" CROS_ASOUND_STATE_FILE="$PWD/alsa/asound.state"
# shellcheck source=audio/install-audio.sh
source "$PWD/audio/install-audio.sh"
case "$1" in
    prepare)
        alsa_journal_source prepare persisted true unavailable "$BACKUP_BASE_DIR/private/original" > "$(alsa_reapply_pending_path)"
        ;;
    invalid)
        test "$EUID" = 0
        if snapshot_asound_state; then exit 1; fi
        ;;
    preview)
        DRY_RUN=1 uninstall_audio
        ;;
esac
EOF
    if sudo -u alice test -e "$sandbox/alsa/asound.state"; then
        fail "private ALSA source unexpectedly accessible to alice"
    else
        ok
    fi
    bash "$sandbox/probe" invalid > "$sandbox/invalid.log" 2>&1
    bash "$sandbox/probe" prepare
    bash "$sandbox/probe" preview > "$sandbox/verified.log" 2>&1
    assert_contains "Unsupported ALSA baseline" "$(cat "$sandbox/invalid.log")" "private empty source refused before recording"
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then ok; else fail "invalid ALSA baseline created a record"; fi
    assert_contains "Would run alsactl -I -f $sandbox/backups/private/original" "$(cat "$sandbox/verified.log")" "privileged private journal preview"
    result="$(sudo -u alice bash "$sandbox/probe" preview 2>&1)"
    assert_contains "indeterminate" "$result" "unavailable credentials leave journal status unknown"
    if [ -s "$sandbox/backups/alsa-reapply-pending" ]; then ok; else fail "preview consumed ALSA marker"; fi
}

test_private_alsa_probes

test_legacy_snapshot_reinstall() {
    local sandbox target manifest snapshot rc variant
    sandbox="$(mktemp -d /tmp/rollback-test-legacy.XXXXXX)"
    TEST_SANDBOXES+=("$sandbox")
    target="$sandbox/conf.d/file"
    manifest="$sandbox/manifest/install-manifest.json"
    snapshot="$sandbox/backups/001"
    mkdir -p "$sandbox/conf.d" "$sandbox/manifest" "$sandbox/backups"
    mkdir -m 0700 "$snapshot"
    echo installed > "$target"
    cp "$target" "$sandbox/before"
    printf '{"records":[{"component":"demo","target":"%s","was_existing":true,"backup_path":""}],"services":[]}\n' "$target" > "$manifest"
    cp "$manifest" "$sandbox/original"
    for variant in missing escaped; do
        if [ "$variant" = escaped ]; then
            mkdir -p "$sandbox/outside$target"
            ln -s "$sandbox/outside" "$sandbox/backups/000"
        fi
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out" '
            source "$1/lib/backup.sh"
            DRY_RUN=1 backup_file_manifest_aware "$3" other
        ' "$target")"
        assert_eq 0 "$rc" "$variant legacy preview"
        assert_contains "a real reinstall would abort" "$(cat "$sandbox/out")" "$variant legacy warning"
        assert_file_unchanged "$manifest" "$sandbox/original" "$variant preview preserves manifest"
        rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out" '
            source "$1/lib/backup.sh"
            backup_file_manifest_aware "$3" other
        ' "$target")"
        assert_eq 1 "$rc" "$variant legacy reinstall fails"
        assert_file_unchanged "$manifest" "$sandbox/original" "$variant preserves manifest"
        assert_file_unchanged "$target" "$sandbox/before" "$variant preserves target"
    done
    mkdir -p "$snapshot$(dirname "$target")"
    echo original > "$snapshot$target"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" other
    ' "$target")"
    assert_eq 0 "$rc" "legacy reinstall retries with a confined original"

    # Old writers preserved harmless internal aliases in the recorded suffix.
    printf '{"records":[{"component":"demo","target":"%s","was_existing":true,"backup_path":"%s"}],"services":[]}\n' \
        "$target" "$snapshot$sandbox/conf.d/../conf.d/file" > "$manifest"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out" '
        source "$1/lib/backup.sh"
        backup_file_manifest_aware "$3" demo && rollback_component demo
    ' "$target")"
    assert_eq 0 "$rc" "legacy internal alias permits reinstall and rollback"
    assert_eq original "$(cat "$target")" "legacy alias restores original"
    rc="$(run_sandboxed_capture "$sandbox" "$sandbox/out" '
        source "$1/lib/backup.sh"
        sudo() { [ "$2" = true ]; }
        path_absent "$2/missing"
    ')"
    assert_eq 2 "$rc" "failed privileged lstat means unknown"
}

test_legacy_snapshot_reinstall
test_user_scoped_records
test_user_malformed
test_user_force_refresh_preserves_user
test_production_default_alsa_prefix
test_user_pw_dir_and_ghost_fallback
test_malformed_user_extensions
test_user_rescope_shared_and_dry
test_moved_home_scope_retry
test_transaction_removed_flag
test_backup_store_integrity_ancestors

echo ""
echo "rollback tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
