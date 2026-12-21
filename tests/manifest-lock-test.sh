#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Deterministic cross-process manifest locking and timeout coverage.
set -eu
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sandbox="$(mktemp -d)"
holder=""
rollback_bg=""
stretch_release=""
fresh_a=""
fresh_b=""
cleanup() {
    [ -z "$stretch_release" ] || : >> "$stretch_release" 2> /dev/null || true
    [ -z "$rollback_bg" ] || kill "$rollback_bg" 2> /dev/null || true
    [ -z "$fresh_a" ] || kill "$fresh_a" 2> /dev/null || true
    [ -z "$fresh_b" ] || kill "$fresh_b" 2> /dev/null || true
    [ -z "$holder" ] || kill "$holder" 2> /dev/null || true
    rm -rf "$sandbox"
}
trap cleanup EXIT
export CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest"
export CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$sandbox/"
export LOG_FILE="$sandbox/log"
mkdir -p "$CROS_ENABLEMENT_MANIFEST_DIR" "$CROS_ENABLEMENT_BACKUP_DIR"
# shellcheck source=../lib/backup.sh
source "$root/lib/backup.sh"
# Tests use only sandbox paths and require no privileged commands.
sudo() { "$@"; }
fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}
# Static regression assert for the graphics standalone heredocs: their
# unquoted <<PYEOF bodies (minus the intentional lock expansion line)
# and the _GRAPHICS_MANIFEST_LOCK_PY body itself must contain no '$'
# or '`', or the shell would expand/substitute them before Python runs.
python3 - "$root/scripts/fix-graphics.sh" << 'PY' || fail 'graphics heredoc bodies contain $ or backtick'
import sys

lines = open(sys.argv[1]).read().splitlines()
lock_bodies = []
writer_bodies = []
i = 0
while i < len(lines):
    if "_GRAPHICS_MANIFEST_LOCK_PY" in lines[i] and "<< 'PY'" in lines[i]:
        body = []
        i += 1
        while i < len(lines) and lines[i] != "PY":
            body.append(lines[i])
            i += 1
        lock_bodies.append("\n".join(body))
    elif "<< PYEOF" in lines[i]:
        body = []
        i += 1
        while i < len(lines) and lines[i] != "PYEOF":
            body.append(lines[i])
            i += 1
        if any("${_GRAPHICS_MANIFEST_LOCK_PY}" in line for line in body):
            kept = [line for line in body if "${_GRAPHICS_MANIFEST_LOCK_PY}" not in line]
            writer_bodies.append("\n".join(kept))
    i += 1
assert len(lock_bodies) == 1, lock_bodies
assert len(writer_bodies) == 3, len(writer_bodies)
for body in lock_bodies + writer_bodies:
    assert "$" not in body, body
    assert "`" not in body, body
PY
lock_parent() {
    rm -f "$sandbox/ready" "$sandbox/release"
    python3 - "$CROS_ENABLEMENT_MANIFEST_DIR" "$sandbox" << 'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY)
fcntl.flock(fd, fcntl.LOCK_EX)
open(os.path.join(sys.argv[2], 'ready'), 'w').close()
deadline = time.monotonic() + 15
while not os.path.exists(os.path.join(sys.argv[2], 'release')) and time.monotonic() < deadline:
    time.sleep(.01)
os.close(fd)
PY
    holder=$!
    for _ in {1..300}; do
        [ ! -e "$sandbox/ready" ] || return 0
        kill -0 "$holder" 2> /dev/null || fail 'lock holder exited'
        sleep .01
    done
    fail 'lock holder did not start'
}
unlock_parent() {
    : > "$sandbox/release"
    wait "$holder"
    holder=""
}
check_owners() {
    python3 - "$MANIFEST_FILE" "$1" << 'PY'
import json, sys
with open(sys.argv[1]) as f:
    records = json.load(f)['records']
records = [r for r in records if r['target'] == sys.argv[2]]
assert len(records) == 1, records
assert set(records[0]['components']) == {'audio', 'graphics'}, records
PY
}
# Both an absent manifest and a previously recorded owner must merge two
# simultaneous co-owners after the externally held lock is released.
for initial in absent existing; do
    rm -f "$MANIFEST_FILE"
    target="$sandbox/$initial-file"
    if [ "$initial" = existing ]; then
        manifest_add_entry "$target" audio 0 '' 0 > /dev/null 2>&1
    fi
    lock_parent
    (manifest_add_entry "$target" audio 0 '' 0 > "$sandbox/a.out" 2>&1) &
    a=$!
    (manifest_add_entry "$target" graphics 0 '' 0 > "$sandbox/b.out" 2>&1) &
    b=$!
    sleep .3
    kill -0 "$a" 2> /dev/null || fail "$initial first writer did not block"
    kill -0 "$b" 2> /dev/null || fail "$initial second writer did not block"
    unlock_parent
    wait "$a" || fail "$initial first writer failed"
    wait "$b" || fail "$initial second writer failed"
    check_owners "$target" || fail "$initial lost co-owner"
done
# A held lock must time out and leave a pre-existing manifest byte-identical.
cp "$MANIFEST_FILE" "$sandbox/before"
lock_parent
(manifest_service_record_state demo.service audio commit > "$sandbox/probe.out" 2>&1) &
probe_pid=$!
rc=0
manifest_add_entry "$sandbox/timeout" audio 0 '' 0 > "$sandbox/timeout.out" 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail 'lock timeout unexpectedly succeeded'
probe_rc=0
wait "$probe_pid" || probe_rc=$?
[ "$probe_rc" -eq 2 ] || fail 'probe timeout was mistaken for absence'
cmp -s "$sandbox/before" "$MANIFEST_FILE" || fail 'timeout modified manifest'
unlock_parent
# Once the external lock releases, a new write succeeds: timeout did not
# strand a lock. Check that rollback also waits before touching a target.
manifest_add_entry "$sandbox/timeout" audio 0 '' 0 > /dev/null 2>&1 || fail 'write after timeout failed'
rollback_target="$sandbox/rollback-file"
printf 'keep until lock is released\n' > "$rollback_target"
manifest_add_entry "$rollback_target" keyboard 0 '' 0 > /dev/null 2>&1
lock_parent
(rollback_component keyboard > "$sandbox/rollback.out" 2>&1) &
rollback=$!
(manifest_add_entry "$sandbox/install-during-rollback" graphics 0 '' 0 > "$sandbox/install.out" 2>&1) &
install=$!
sleep .3
kill -0 "$rollback" 2> /dev/null || fail 'rollback did not block'
kill -0 "$install" 2> /dev/null || fail 'concurrent install did not block'
[ -e "$rollback_target" ] || fail 'rollback modified target before lock'
unlock_parent
wait "$rollback" || fail 'rollback failed after lock release'
wait "$install" || fail 'install failed after lock release'
manifest_has_target "$sandbox/install-during-rollback" || fail 'install record lost during rollback'
[ ! -e "$rollback_target" ] || fail 'rollback did not remove target'
# A rollback holding the lock can consume existing baselines. First-wins
# probes must wait, then read the post-rollback state before returning.
systemctl_query_state() {
    if [ "$1" = is-enabled ]; then echo enabled; else echo active; fi
}
manifest_add_service demo.service audio
manifest_add_group demo testing audio 0
lock_parent
(manifest_add_service demo.service audio > "$sandbox/service.out" 2>&1) &
service_pid=$!
(manifest_add_group demo testing audio 1 > "$sandbox/group.out" 2>&1) &
group_pid=$!
sleep .3
kill -0 "$service_pid" 2> /dev/null || fail 'service probe trusted a locked baseline'
kill -0 "$group_pid" 2> /dev/null || fail 'group probe trusted a locked baseline'
# Simulate the lock holder dropping both records before it releases.
python3 - "$MANIFEST_FILE" << 'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
assert data["services"] and data["groups"]
data.update(services=[], groups=[])
with open(sys.argv[1], "w") as f:
    json.dump(data, f)
PY
unlock_parent
wait "$service_pid" || fail 'service commit failed after rollback'
wait "$group_pid" || fail 'group commit failed after rollback'
manifest_service_record_state demo.service audio || fail 'lost service baseline'
manifest_group_recorded demo testing audio || fail 'lost group baseline'
# Deterministic rollback-holder contention: a PATH-stubbed systemctl
# blocks rollback's first service call (disable, under the manifest
# lock) until released, so both writers below must time out against a
# lock held by a real rollback -- no sleep-based synchronisation. The
# service record is legacy false/false, so stop succeeds right after
# release and the was_existing=false file record is removed afterwards.
# PermissionError -> sudo-retry rc3 is skipped: this harness's sudo
# stub only execs its arguments, so a credential-dropping denial
# cannot be simulated portably (a chmod-based denial is uid-dependent).
mkdir -p "$sandbox/bin"
stretch_ready="$sandbox/stretch-ready"
stretch_release="$sandbox/stretch-release"
export CROS_STRETCH_READY="$stretch_ready" CROS_STRETCH_RELEASE="$stretch_release"
rm -f "$stretch_ready" "$stretch_release"
cat > "$sandbox/bin/systemctl" << 'EOS'
#!/bin/sh
: > "$CROS_STRETCH_READY"
count=0
while [ ! -e "$CROS_STRETCH_RELEASE" ] && [ "$count" -lt 3000 ]; do
    sleep .01
    count=$((count + 1))
done
exit 0
EOS
chmod +x "$sandbox/bin/systemctl"
# Extract only the standalone upsert writer (plus its path helpers and
# the shared lock body) from fix-graphics.sh: sourcing the script
# itself would run its installer main path.
python3 - "$root/scripts/fix-graphics.sh" "$sandbox/graphics-writers.sh" << 'PY' || fail 'could not extract graphics standalone writer'
import sys

lines = open(sys.argv[1]).read().splitlines()

def grab_function(name):
    header = name + "() {"
    for i, line in enumerate(lines):
        if line == header:
            block = [line]
            for follow in lines[i + 1:]:
                block.append(follow)
                if follow == "}":
                    return block
            break
    sys.exit("missing function " + name)

def grab_lock():
    for i, line in enumerate(lines):
        if "_GRAPHICS_MANIFEST_LOCK_PY" in line and "<< 'PY'" in line:
            block = [line]
            for follow in lines[i + 1:]:
                block.append(follow)
                if follow == "PY":
                    return block
            break
    sys.exit("missing graphics lock block")

blocks = [
    grab_function("graphics_manifest_file"),
    grab_function("graphics_path_absent"),
    grab_lock(),
    grab_function("graphics_upsert_service_record"),
]
with open(sys.argv[2], "w") as f:
    for block in blocks:
        f.write("\n".join(block) + "\n")
PY
stretch_target="$sandbox/stretch-rollback.conf"
printf 'custom\n' > "$stretch_target"
manifest_add_entry "$stretch_target" keyboard 0 '' 0 > /dev/null 2>&1 || fail 'stretch setup file record failed'
python3 - "$MANIFEST_FILE" << 'PY' || fail 'stretch setup service record failed'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
data["services"].append({
    "name": "demo.service",
    "component": "keyboard",
    "was_enabled": False,
    "was_active": False,
})
with open(sys.argv[1], "w") as f:
    json.dump(data, f, indent=2)
PY
(
    export PATH="$sandbox/bin:$PATH"
    rollback_component keyboard > "$sandbox/stretch-rollback.out" 2>&1
) &
rollback_bg=$!
for _ in {1..1000}; do
    [ ! -e "$stretch_ready" ] || break
    kill -0 "$rollback_bg" 2> /dev/null || fail 'stretch rollback exited before systemctl stub ready'
    sleep .01
done
[ -e "$stretch_ready" ] || fail 'stretch rollback did not reach systemctl stub'
cp "$MANIFEST_FILE" "$sandbox/stretch-before"
rc=0
manifest_add_entry "$sandbox/stretch-timeout" audio 0 '' 0 > "$sandbox/stretch-lib.out" 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail 'lib writer succeeded against rollback-held lock'
grep -Fq "Error: timed out waiting for manifest lock on $MANIFEST_FILE" "$sandbox/stretch-lib.out" || fail 'lib writer did not report manifest lock timeout'
rc=0
(
    # shellcheck source=/dev/null
    source "$sandbox/graphics-writers.sh"
    graphics_upsert_service_record 0 0
) > "$sandbox/stretch-graphics.out" 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail 'graphics standalone writer succeeded against rollback-held lock'
grep -Fq "Error: timed out waiting for manifest lock on $MANIFEST_FILE" "$sandbox/stretch-graphics.out" || fail 'graphics standalone writer did not report manifest lock timeout'
cmp -s "$sandbox/stretch-before" "$MANIFEST_FILE" || fail 'writers under contention modified manifest'
[ -e "$stretch_target" ] || fail 'rollback touched target before releasing stub'
: > "$stretch_release"
wait "$rollback_bg" || fail 'stretch rollback failed after release'
rollback_bg=""
[ ! -e "$stretch_target" ] || fail 'post-rollback stretch target still exists'
python3 - "$MANIFEST_FILE" "$stretch_target" << 'PY' || fail 'post-rollback stretch records remain'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
assert not any(isinstance(r, dict) and r.get("target") == sys.argv[2] for r in data.get("records", []))
assert not any(
    isinstance(s, dict) and s.get("name") == "demo.service" and s.get("component") == "keyboard"
    for s in data.get("services", []))
PY
# Fresh-parent race: with the manifest directory gone, two first
# writers race to create it (mkdir -p before locking) and both merge.
rm -rf "$CROS_ENABLEMENT_MANIFEST_DIR"
(manifest_add_entry "$sandbox/fresh-a" audio 0 '' 0 > "$sandbox/fresh-a.out" 2>&1) &
fresh_a=$!
(manifest_add_entry "$sandbox/fresh-b" graphics 0 '' 0 > "$sandbox/fresh-b.out" 2>&1) &
fresh_b=$!
wait "$fresh_a" || fail 'fresh-parent first writer failed'
fresh_a=""
wait "$fresh_b" || fail 'fresh-parent second writer failed'
fresh_b=""
python3 - "$MANIFEST_FILE" "$sandbox/fresh-a" "$sandbox/fresh-b" << 'PY' || fail 'fresh-parent writers lost a record'
import json, sys
with open(sys.argv[1]) as f:
    records = json.load(f)["records"]
targets = {r["target"] for r in records if isinstance(r, dict)}
assert sys.argv[2] in targets and sys.argv[3] in targets, targets
PY
printf 'manifest lock tests passed\n'
