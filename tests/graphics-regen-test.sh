#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Exercise the real default-flow boot input ordering with isolated paths.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
export sandbox root
python3 - "$root/scripts/fix-graphics.sh" "$sandbox/flow" << 'PY'
import sys
s = open(sys.argv[1]).read()
start = '# Register or deploy the shared power/graphics configuration' if '# Register or deploy the shared power/graphics configuration' in s else '# 1. Check and fix nomodeset'
s = s[s.index(start):s.index('# 3. Check CDCLK frequency status')]
s = s.replace('GRUB_FILE="/etc/default/grub"', 'GRUB_FILE="$sandbox/grub"')
open(sys.argv[2], 'w').write(s)
PY
# Exercise the actual backup guard with a simulated unsearchable timestamp
# directory. The unprivileged lstat fails even when the saved entry exists.
(
    # shellcheck disable=SC1090
    source <(sed -n '/^graphics_backup_checked() {/,/^}/p; /^graphics_path_absent() {/,/^}/p' "$root/scripts/fix-graphics.sh")
    backup_file_manifest_aware() { BACKUP_LAST_PATH="$sandbox/private/saved"; }
    log_error() { :; }
    python3() { return 1; }
    sudo() {
        [ "$1 $2 $3" = "-n python3 -c" ] && [ "$5" = "$sandbox/private/saved" ] || return 1
        printf '%s\n' "$probe_result"
    }
    probe_result=present
    graphics_backup_checked "$sandbox/grub" graphics
    for probe_result in absent unknown; do
        if graphics_backup_checked "$sandbox/grub" graphics; then
            echo "Unexpected overwrite permission after backup probe: $probe_result" >&2
            exit 1
        fi
    done
)
cat > "$sandbox/run" << 'SH'
#!/usr/bin/env bash
set -e
ROOT_DIR="$root"
MODPROBE_CONF="$sandbox/modprobe"
GRUB_FILE="$sandbox/grub"
CMDLINE_FILE="$sandbox/cmdline"
DRY_RUN=0
log_info() { :; }
log_success() { :; }
log_warn() { :; }
log_error() { :; }
graphics_pending_regen_exists() { test -e "$sandbox/pending-${1:-regen}"; }
graphics_pending_regen_write() { touch "$sandbox/pending-${1:-regen}"; }
graphics_pending_regen_clear() { rm -f "$sandbox/pending-${1:-regen}"; }
graphics_backup_checked() { :; }
register_dependency_if_tracked() { return 1; }
graphics_refuse_nonregular() { :; }
graphics_atomic_install_file() { cp "$1" "$2"; }
graphics_atomic_write_file() { cat > "$1"; }
sudo() { "$@"; }
graphics_regenerate_boot_config() {
    echo grub >> "$sandbox/grublog"
    graphics_regenerate_initramfs
}
graphics_regenerate_initramfs() {
    grep -q enable_psr=0 "$MODPROBE_CONF" || return 1
    echo regen >> "$sandbox/log"
    test ! -e "$sandbox/fail"
}
source "$sandbox/flow"
SH
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet nomodeset"\n' > "$sandbox/grub"
touch "$sandbox/fail"
if bash "$sandbox/run"; then
    echo "FAIL: failed regeneration returned success"
    exit 1
fi
test -f "$sandbox/pending-regen"
test -f "$sandbox/pending-initramfs-regen"
test -f "$sandbox/modprobe"
rm "$sandbox/fail"
bash "$sandbox/run"
test ! -e "$sandbox/pending-regen"
test ! -e "$sandbox/pending-initramfs-regen"
test "$(wc -l < "$sandbox/log")" -eq 2
rm "$sandbox/grub" "$sandbox/modprobe" "$sandbox/grublog"
before_initramfs="$(wc -l < "$sandbox/log")"
bash "$sandbox/run"
test ! -e "$sandbox/grublog"
test "$(wc -l < "$sandbox/log")" -eq "$((before_initramfs + 1))"
touch "$sandbox/pending-regen"
if bash "$sandbox/run"; then
    echo "FAIL: missing GRUB file cleared pending work"
    exit 1
fi
test -e "$sandbox/pending-regen"
# Exercise ownership against the actual manifest reader and canonical keys.
mkdir -p "$sandbox/bin" "$sandbox/manifest"
cat > "$sandbox/bin/sudo" << 'SH'
#!/usr/bin/env bash
[ "${1:-}" = -n ] && shift
exec "$@"
SH
chmod +x "$sandbox/bin/sudo"
export PATH="$sandbox/bin:$PATH"
export CROS_ENABLEMENT_MANIFEST_DIR="$sandbox/manifest"
export CROS_ENABLEMENT_BACKUP_DIR="$sandbox/backups"
export CROS_GRAPHICS_MODPROBE_CONF="$sandbox/modprobe"
export MODPROBE_CONF="$CROS_GRAPHICS_MODPROBE_CONF"
# Source the library plus just the function under test.
source "$root/lib/backup.sh"
python3 - "$root/scripts/fix-graphics.sh" "$sandbox/tracked" << 'PYCODE'
import sys
s = open(sys.argv[1]).read()
start = s.index("graphics_modprobe_tracked() {")
end = s.index("\ngraphics_regenerate_initramfs()", start)
open(sys.argv[2], "w").write(s[start:end])
PYCODE
source "$sandbox/tracked"
python3 - "$MANIFEST_FILE" "$CROS_GRAPHICS_MODPROBE_CONF" << 'PYCODE'
import json, sys
p, target = sys.argv[1:]
with open(p, "w") as f:
    json.dump({"version": "2.0", "records": [{"target": target, "component": "power",
        "was_existing": False, "backup_path": ""}], "services": [], "groups": []}, f)
PYCODE
if graphics_modprobe_tracked; then
    echo "FAIL: power-only record claimed as graphics"
    exit 1
fi
python3 - "$MANIFEST_FILE" << 'PYCODE'
import json, sys
p = sys.argv[1]
with open(p) as f: data = json.load(f)
data["records"][0]["components"] = ["power", "graphics"]
with open(p, "w") as f: json.dump(data, f)
PYCODE
graphics_modprobe_tracked || {
    echo "FAIL: shared graphics ownership missed"
    exit 1
}
echo "graphics regeneration ordering and retry passed"
