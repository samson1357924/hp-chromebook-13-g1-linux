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
3. **Keyboard**: The default `systemd-hwdb` maps the top row to ChromeOS/media actions (Back, Forward, Refresh, Fullscreen/F11, Overview/Scale, Brightness, Mute, Volume) — not F1-F10. For F1-F10, install optional `keyd`, copy `keyboard/keyd/cros.conf` to `/etc/keyd/default.conf`, enable and restart `keyd`, then press a top-row key while holding Search (the `overloadt2` Meta hold layer) → F1-F10 (see `keyboard/README.md`).
