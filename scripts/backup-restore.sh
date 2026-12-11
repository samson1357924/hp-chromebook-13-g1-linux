#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/backup-restore.sh - Backup Inspector & Rollback Utility
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --list, -l          List all manifest records and backups (default)"
    echo "  --rollback [COMP]   Rollback a specific component (audio, fingerprint, keyboard, all)"
    echo "  --help, -h          Show this help message"
}

list_backups() {
    log_section "HP Chromebook 13 G1 Linux Enablement Manifest & Backup Records"

    # shellcheck disable=SC2154 # MANIFEST_FILE is defined by lib/backup.sh
    if [ -f "$MANIFEST_FILE" ]; then
        log_info "Manifest file: $MANIFEST_FILE"
        if command -v python3 > /dev/null 2>&1; then
            if ! python3 -c '
import json, sys
manifest_path = sys.argv[1]
try:
    with open(manifest_path, "r") as f:
        data = json.load(f)
except Exception as e:
    print(f"Error: could not read manifest {manifest_path}: {e}", file=sys.stderr)
    sys.exit(1)
if not isinstance(data, dict):
    print(f"Error: manifest {manifest_path} is corrupt: expected a JSON object", file=sys.stderr)
    sys.exit(1)
records = data.get("records", [])
if not isinstance(records, list):
    print(f"Error: manifest {manifest_path} is corrupt: records is not a list", file=sys.stderr)
    sys.exit(1)
if any(not isinstance(rec, dict) for rec in records):
    print(f"Error: manifest {manifest_path} is corrupt: a record is not a JSON object", file=sys.stderr)
    sys.exit(1)
total = len(records)
print(f"Total installed entries: {total}")
for i, rec in enumerate(records, 1):
    component = rec.get("component")
    target = rec.get("target")
    installed_at = rec.get("installed_at")
    print(f"  [{i}] Component: {component} | Target: {target} | Installed: {installed_at}")
' "$MANIFEST_FILE"; then
                log_error "Failed to list manifest records; manifest may be corrupt: $MANIFEST_FILE"
                return 1
            fi
        else
            cat "$MANIFEST_FILE"
        fi
    else
        log_info "No install manifest found at $MANIFEST_FILE."
    fi

    # shellcheck disable=SC2154 # BACKUP_BASE_DIR is defined by lib/backup.sh
    if [ -d "$BACKUP_BASE_DIR" ]; then
        log_info "Backup storage: $BACKUP_BASE_DIR"
        ls -la "$BACKUP_BASE_DIR"
    else
        log_info "No backup directory found at $BACKUP_BASE_DIR."
    fi
}

case "${1:-list}" in
    --list | -l | list)
        list_backups
        ;;
    --rollback | -r | rollback)
        shift
        comp="${1:-all}"
        rollback_component "$comp"
        ;;
    --help | -h)
        show_help
        ;;
    *)
        log_error "Unknown option: $1"
        show_help
        exit 1
        ;;
esac
