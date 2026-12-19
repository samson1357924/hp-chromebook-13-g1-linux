#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Deterministic cross-process manifest locking and timeout coverage.
set -eu
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sandbox="$(mktemp -d)"
holder=""
cleanup() {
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
printf 'manifest lock tests passed\n'
