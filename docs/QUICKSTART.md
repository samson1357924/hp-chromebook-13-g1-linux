<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# 🚀 Quick Start Guide (HP Chromebook 13 G1 - chell)

This guide walks you through enabling Linux on **HP Chromebook 13 G1 (Google `chell`, Skylake-Y)** in a few minutes.

> **First pitfall**: The Ubuntu installer will only enter the live/install UI via **Ubuntu (safe graphics)** or by pressing `e` in GRUB and appending `nomodeset` to the `linux` line. See [PITFALL-01: nomodeset for installer](pitfalls/01-safe-graphics-nomodeset.md).

## ⚡ One-Liner Setup

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git ~/projects/hp-chromebook-13-g1-linux
cd ~/projects/hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

## 🧭 Common Commands

| Purpose | Command |
| :--- | :--- |
| **Full install (keyboard + audio + power + EC + graphics fix)** | `./setup.sh --all` |
| **Audio diagnostics (AVS SSM4567/NAU8825)** | `./setup.sh --audio` or `./audio/install-audio.sh` |
| **Keyboard top-row mapping** | `./setup.sh --keyboard` |
| **Power & EC (85% battery, 90% default + suspend wake hook)** | `./setup.sh --power` / `./setup.sh --ec` |
| **Graphics fix (remove nomodeset)** | `./setup.sh --graphics` or `./scripts/fix-graphics.sh` |
| **Hardware diagnostics** | `./setup.sh --check` |
| **Dry-run preview** | `./setup.sh --all --dry-run` |
| **Uninstall & rollback** | `./setup.sh --uninstall` |

## 📝 After Install

1. **Graphics**: If you installed via safe graphics, run `./scripts/fix-graphics.sh` then `sudo reboot` to enable `i915` acceleration (verify: `lsmod | grep i915`).
2. **Audio**: `aplay -l` should show `AVS I2S SSM4567` / `AVS I2S NAU8825` / `AVS HDMI` (PCM device `0`), `arecord -l` should show `AVS DMIC` (PCM device `0`); `wpctl status` should list `* Built-in Speakers (SSM4567)` + `Internal Digital Mic (DMIC)` — only `Dummy Output` means the UCM PCM index fix is missing (run `sudo ./audio/install-audio.sh --install`).
3. **Keyboard**: The default `systemd-hwdb` maps the top row to ChromeOS/media actions (Back, Forward, Refresh, Fullscreen/F11, Overview/Scale, Brightness, Mute, Volume) — not F1-F10. For F1-F10, install the optional `keyd` config as `/etc/keyd/chell.conf`, never overwriting `/etc/keyd/default.conf`: run `./setup.sh --keyboard` first (keyd binds hwdb key names); pre-flight with `ls -l /etc/keyd/` and `sudo grep -rn --include='*.conf' -e '0001' -e '^\s*\*' /etc/keyd/ 2>/dev/null || true` (inspect every match and any `include <file>` directives; keyd applies exactly ONE config per device, explicit ids have equal rank and readdir order decides, which `keyd check` cannot detect); snapshot with `sudo rm -rf /etc/keyd.bak && sudo cp -a /etc/keyd /etc/keyd.bak` (refreshes any earlier snapshot); resolve conflicts before activation (e.g. `sudo mv /etc/keyd/default.conf /etc/keyd/default.conf.bak` if it matches the internal keyboard, or merge needed bindings into `chell.conf`); validate with `keyd.rvaiya check keyboard/keyd/cros.conf` with the Debian/Ubuntu package (service is still `keyd`) or `keyd check keyboard/keyd/cros.conf` for a source build (`/usr/local/bin/keyd`) or other distros (keyd >= 2.6; on 2.5.0, e.g. Ubuntu 26.04, it prints usage and exits 0 without validating); then `sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf`, `sudo systemctl enable keyd` and `sudo systemctl restart keyd`. Verify with `journalctl -b -u keyd | grep -E 'DEVICE: (match|ignoring)'` (expect `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`; if another file matched, move it out of `/etc/keyd/` and restart keyd); roll back with `sudo rm -f /etc/keyd/chell.conf`; if this procedure moved `default.conf` aside, restore it with `if [ -e /etc/keyd.bak/default.conf ] && [ ! -e /etc/keyd/default.conf ]; then sudo cp -a /etc/keyd.bak/default.conf /etc/keyd/default.conf; fi`; then `sudo systemctl restart keyd` (an exact-state alternative is `sudo rsync -a --delete /etc/keyd.bak/ /etc/keyd/`, which deletes post-snapshot files) (see [UNINSTALL.md](UNINSTALL.md)). Search is Meta/Super immediately while held; a tap under 200 ms with no other key pressed also emits CapsLock. Search+top-row emits F1-F10 in either release order; a top-row key alone keeps its media/action key. `k:0001:0001` scopes keyd to the AT keyboard vendor/product pair (the internal Chell keyboard), not a Chell DMI identity; USB/Bluetooth external keyboards have different ids and keep their own config (any other AT keyboard advertising `0001:0001`, e.g. PS/2 or uinput, would also match).
