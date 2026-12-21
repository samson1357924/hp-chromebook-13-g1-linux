#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Check invalid manifest writer arguments fail before observation or mutation.
set -eu
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
export CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest" LOG_FILE="$sandbox/log"
mkdir -p "$CROS_ENABLEMENT_MANIFEST_DIR"
printf '{"version":"2.0","records":[],"services":[],"groups":[]}\n' > "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json"
cp "$CROS_ENABLEMENT_MANIFEST_DIR/install-manifest.json" "$sandbox/before"
# shellcheck source=../lib/backup.sh
source "$root/lib/backup.sh"
sudo() {
    echo called >> "$sandbox/query"
    return 1
}
manifest_records_components_preflight() {
    echo called >> "$sandbox/query"
    return 1
}
manifest_service_record_state() {
    echo called >> "$sandbox/query"
    return 1
}
manifest_path_absent() {
    echo called >> "$sandbox/query"
    return 1
}
manifest_group_recorded() {
    echo called >> "$sandbox/query"
    return 1
}
group_contains_member() {
    echo called >> "$sandbox/query"
    return 1
}
id() {
    echo called >> "$sandbox/query"
    return 1
}
check() {
    local rc=0
    "$@" || rc=$?
    if [ "$rc" -ne 4 ] || [ -e "$sandbox/query" ] || ! cmp -s "$sandbox/before" "$MANIFEST_FILE"; then
        printf 'FAIL: %s returned %s or performed a query/write\n' "$*" "$rc" >&2
        exit 1
    fi
}
check_rc() {
    local expect="$1" rc=0
    shift
    "$@" || rc=$?
    if [ "$rc" -ne "$expect" ] || [ -e "$sandbox/query" ] || ! cmp -s "$sandbox/before" "$MANIFEST_FILE"; then
        printf 'FAIL: %s returned %s (expected %s) or performed a query/write\n' "$*" "$rc" "$expect" >&2
        exit 1
    fi
}
check_dry() {
    local expect="$1" rc=0
    shift
    DRY_RUN=1 "$@" || rc=$?
    if [ "$rc" -ne "$expect" ] || [ -e "$sandbox/query" ] || ! cmp -s "$sandbox/before" "$MANIFEST_FILE"; then
        printf 'FAIL: DRY_RUN=1 %s returned %s (expected %s) or performed a query/write\n' "$*" "$rc" "$expect" >&2
        exit 1
    fi
}
check manifest_add_entry '' component 0 ''
check manifest_add_entry /tmp/target '' 0 ''
check manifest_add_entry /tmp/target component
check manifest_add_service '' component
check manifest_add_service unit ''
check manifest_add_service_user '' component user
check manifest_add_service_user unit '' user
check manifest_add_service_user unit component ''
check manifest_add_group '' user component
check manifest_add_group group user ''
check manifest_remove_group_record '' user component
check manifest_remove_group_record group '' component
check manifest_remove_group_record group user ''
check remove_group_membership '' user component
check remove_group_membership group user ''
# was_existing empty/bogus is a usage error (rc4) in create/default and
# force-refresh modes alike; it must never coerce to false.
check manifest_add_entry /tmp/target component '' ''
check manifest_add_entry /tmp/target component bogus ''
check manifest_add_entry /tmp/target component 2 ''
check manifest_add_entry /tmp/target component '' '' 1 bob
check manifest_add_entry /tmp/target component '' '' 1 bob 1
# manifest_pending_set: every flag must be 0/1 (rc4 before any write).
check manifest_pending_set '' 0 0
check manifest_pending_set 0 bogus 0
check manifest_pending_set 0 0 2
check manifest_pending_set 0 0
check manifest_pending_set
# manifest_set_removed_flag: empty target/component/flag rc4 per field;
# a non-empty bogus flag keeps the historical rc1.
check manifest_set_removed_flag '' component false
check manifest_set_removed_flag /tmp/target '' false
check manifest_set_removed_flag /tmp/target component ''
check_rc 1 manifest_set_removed_flag /tmp/target component yes
# manifest_clear_deploy_pending: empty component / no service-or-target rc4.
check manifest_clear_deploy_pending '' '' demo.service ''
check manifest_clear_deploy_pending ec '' '' '' ''
check manifest_clear_deploy_pending
# backup_file_manifest_aware: empty target/component rc4 before any
# manifest query or backup copy (query file must stay absent).
check backup_file_manifest_aware '' component
check backup_file_manifest_aware /tmp/target ''
check backup_file_manifest_aware
# Empty and root users are intentional no-ops for group recording.
manifest_add_group '' '' ''
manifest_add_group '' root ''
remove_group_membership '' '' ''
remove_group_membership '' root ''
DRY_RUN=1 manifest_add_group '' user ''
DRY_RUN=1 manifest_add_service '' ''
DRY_RUN=1 manifest_remove_group_record '' '' ''
DRY_RUN=1 manifest_add_service
DRY_RUN=1 manifest_remove_group_record
DRY_RUN=1 remove_group_membership '' user
DRY_RUN=1 manifest_add_group '' user
# Dry-run rc pins: entry/service-user style guards stay strict (rc4)
# under DRY_RUN, while functions whose dry-run preview returns before
# their argument guards keep that current rc0 (do not weaken either).
check_dry 4 manifest_add_entry /tmp/target component '' ''
check_dry 4 manifest_add_entry /tmp/target component bogus ''
check_dry 4 manifest_pending_set '' 0 0
check_dry 4 manifest_set_removed_flag '' component false
check_dry 4 manifest_set_removed_flag /tmp/target component ''
check_dry 4 backup_file_manifest_aware '' component
check_dry 4 backup_file_manifest_aware /tmp/target ''
check_dry 0 manifest_clear_deploy_pending '' '' '' '' ''
check_dry 0 manifest_clear_deploy_pending ec
[ ! -e "$sandbox/query" ]
cmp -s "$sandbox/before" "$MANIFEST_FILE"
# Legal internal empty was_existing: the require-existing merge used by
# register_dependency_if_tracked ("" + $5=0 + $7=1) stays rc0. This needs
# the real sudo/path (the query stubs above would fake-fail the writer),
# so run it last against a freshly tracked record.
sudo() {
    "$@"
}
rm -f "$sandbox/query"
export CROS_ENABLEMENT_ALLOWED_PREFIXES='/tmp/ '
manifest_add_entry /tmp/legal-target component 0 ''
cp "$MANIFEST_FILE" "$sandbox/legal-before"
rc=0
manifest_add_entry /tmp/legal-target component "" "" "0" "" "1" || rc=$?
[ "$rc" -eq 0 ] || {
    printf 'FAIL: legal empty was_existing merge returned %s\n' "$rc" >&2
    exit 1
}
cmp -s "$sandbox/legal-before" "$MANIFEST_FILE" || {
    printf 'FAIL: legal empty was_existing merge rewrote the manifest\n' >&2
    exit 1
}
rc=0
register_dependency_if_tracked /tmp/legal-target component || rc=$?
[ "$rc" -eq 0 ] || {
    printf 'FAIL: register_dependency_if_tracked returned %s\n' "$rc" >&2
    exit 1
}
cmp -s "$sandbox/legal-before" "$MANIFEST_FILE" || {
    printf 'FAIL: register_dependency_if_tracked rewrote the manifest\n' >&2
    exit 1
}
rc=0
DRY_RUN=1 manifest_add_entry /tmp/legal-target component "" "" "0" "" "1" || rc=$?
[ "$rc" -eq 0 ] || {
    printf 'FAIL: dry-run legal empty was_existing merge returned %s\n' "$rc" >&2
    exit 1
}
printf 'manifest required-argument tests passed\n'
