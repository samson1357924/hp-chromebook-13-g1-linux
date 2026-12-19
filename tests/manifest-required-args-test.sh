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
[ ! -e "$sandbox/query" ]
cmp -s "$sandbox/before" "$MANIFEST_FILE"
printf 'manifest required-argument tests passed\n'
