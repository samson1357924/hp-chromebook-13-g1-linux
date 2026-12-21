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
    echo "  --rollback [COMP]   Rollback a specific component (audio, ec, graphics, keyboard, power, all)"
    echo "  --help, -h          Show this help message"
}

list_backups() {
    log_section "HP Chromebook 13 G1 Linux Enablement Manifest & Backup Records"

    # shellcheck disable=SC2154 # MANIFEST_FILE is defined by lib/backup.sh
    if [ -f "$MANIFEST_FILE" ]; then
        log_info "Manifest file: $MANIFEST_FILE"
        if command -v python3 > /dev/null 2>&1; then
            local py_rc=0
            python3 -c '
import json, os, sys, unicodedata
manifest_path = sys.argv[1]
try:
    # Deterministic UTF-8 decoding, independent of locale. Plain utf-8
    # (not utf-8-sig) rejects a BOM, matching the locale-default open()
    # readers in lib/backup.sh; the installer writes ASCII JSON, no BOM.
    with open(manifest_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception as e:
    print(f"Error: could not read manifest {manifest_path}: {e}", file=sys.stderr)
    sys.exit(1)
# --list is intentionally stricter than lib/backup.sh rollback/writers, which
# repair missing keys on write (setdefault): producers always emit records,
# services and groups, so a missing "records" key means corruption here, not
# an empty manifest. The "version" field is intentionally unvalidated (no
# consumer reads it; legacy 1.0 manifests stay listable), and unknown extra
# keys are allowed because the writers round-trip them.
if not isinstance(data, dict):
    print(f"Error: manifest {manifest_path} is corrupt: expected a JSON object", file=sys.stderr)
    sys.exit(1)
if "records" not in data:
    print(f"Error: manifest {manifest_path} is corrupt: records is missing", file=sys.stderr)
    sys.exit(1)
records = data["records"]
if not isinstance(records, list):
    print(f"Error: manifest {manifest_path} is corrupt: records is not a list", file=sys.stderr)
    sys.exit(1)
for key in ("services", "groups"):
    if key in data and not isinstance(data[key], list):
        print(f"Error: manifest {manifest_path} is corrupt: {key} is not a list", file=sys.stderr)
        sys.exit(1)
if any(not isinstance(rec, dict) for rec in records):
    print(f"Error: manifest {manifest_path} is corrupt: a record is not a JSON object", file=sys.stderr)
    sys.exit(1)
for rec in records:
    if not isinstance(rec.get("component"), str) or not isinstance(rec.get("target"), str) or ("installed_at" in rec and not isinstance(rec.get("installed_at"), str)):
        print(f"Error: manifest {manifest_path} is corrupt: a record is corrupt: component/target/installed_at must be strings", file=sys.stderr)
        sys.exit(1)
    if "components" in rec and (not isinstance(rec["components"], list) or any(not isinstance(owner, str) or not owner for owner in rec["components"])):
        print(f"Error: manifest {manifest_path} is corrupt: components must be a list of non-empty strings", file=sys.stderr)
        sys.exit(1)
# Escape backslash first so literal "\n" text is distinguishable from an
# actual newline. Beyond C0/DEL above, o>=128 categories: Cc=C1 controls,
# Cf=format/bidi controls, Zl/Zp=line/paragraph separators, Cs=surrogates.
def field(value):
    if value is None:
        return "-"
    escaped = []
    for ch in value:
        o = ord(ch)
        if ch == "\\":
            escaped.append("\\\\")
        elif ch == "\n":
            escaped.append("\\n")
        elif ch == "\r":
            escaped.append("\\r")
        elif ch == "\t":
            escaped.append("\\t")
        elif o < 32 or o == 127:
            escaped.append("\\x%02x" % o)
        elif o >= 128 and unicodedata.category(ch) in ("Cc", "Cf", "Zl", "Zp", "Cs"):
            if o <= 0xFFFF:
                escaped.append("\\u%04x" % o)
            else:
                escaped.append("\\U%08x" % o)
        else:
            escaped.append(ch)
    return "".join(escaped)
try:
    lines = ["Total installed entries: %s" % len(records)]
    for i, rec in enumerate(records, 1):
        line = "  [%d] Component: %s | Target: %s | Installed: %s" % (i, field(rec.get("component")), field(rec.get("target")), field(rec.get("installed_at")))
        owners = rec.get("components", [])
        if owners:
            # Quote each escaped string so separators inside names are unambiguous.
            rendered = ", ".join("\"" + field(owner).replace("\"", "\\\"") + "\"" for owner in owners)
            label = "Owners" if owners[0] == rec["component"] else "Owners (untrusted: first owner differs from component)"
            line += " | %s: [%s]" % (label, rendered)
        lines.append(line)
    payload = ("\n".join(lines) + "\n").encode(getattr(sys.stdout, "encoding", None) or "utf-8", errors="backslashreplace")
except Exception as e:
    print(f"Error: could not render manifest {manifest_path}: {e}", file=sys.stderr)
    sys.exit(1)
try:
    buffer = getattr(sys.stdout, "buffer", None)
    if buffer is None:
        raise OSError("stdout is unavailable")
    buffer.write(payload)
    buffer.flush()
except BrokenPipeError:
    try:
        devnull_fd = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull_fd, 1)
    except OSError:
        pass
    sys.exit(2)
except OSError as e:
    try:
        devnull_fd = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull_fd, 1)
    except OSError:
        pass
    print(f"Error: could not write manifest listing: {e}", file=sys.stderr)
    sys.exit(3)
' "$MANIFEST_FILE" || py_rc=$?
            if [ "$py_rc" -eq 2 ]; then
                return 1
            fi
            if [ "$py_rc" -eq 3 ]; then
                log_error "Failed to write manifest listing for: $MANIFEST_FILE"
                return 1
            fi
            if [ "$py_rc" -ne 0 ]; then
                log_error "Failed to list manifest records; manifest may be corrupt: $MANIFEST_FILE"
                return 1
            fi
        else
            # Fail closed without python3: a raw cat would dump corrupt/binary
            # manifests with rc 0, bypassing validation. lib/backup.sh rollback
            # machinery already requires python3 throughout (its no-python
            # paths return 1), so align --list with that.
            log_error "python3 not found; cannot list manifest records: $MANIFEST_FILE"
            return 1
        fi
    elif [ -e "$MANIFEST_FILE" ] || [ -L "$MANIFEST_FILE" ]; then
        log_error "Manifest path exists but is not a regular file: $MANIFEST_FILE"
        return 1
    else
        log_info "No install manifest found at $MANIFEST_FILE."
    fi

    # shellcheck disable=SC2154 # BACKUP_BASE_DIR is defined by lib/backup.sh
    if [ -d "$BACKUP_BASE_DIR" ]; then
        log_info "Backup storage: $BACKUP_BASE_DIR"
        # Guard ls: an unguarded failure under set -e (standalone dispatch
        # below) would abort with raw ls rc/message, skipping diagnostics.
        ls -la -- "$BACKUP_BASE_DIR" || {
            log_error "Failed to list backup directory: $BACKUP_BASE_DIR"
            return 1
        }
    else
        log_info "No backup directory found at $BACKUP_BASE_DIR."
    fi
}

case "${1:-list}" in
    --list | -l | list)
        # list_backups is the final statement, so its return status becomes
        # the script's. Do not call it in a condition: that would suppress
        # errexit inside the function.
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
