<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# 🚀 Quick Start Guide (HP Chromebook 13 G1 - chell)

This guide walks you through enabling Linux on **HP Chromebook 13 G1 (Google `chell`, baseboard `lars` family, Skylake-Y)** in a few minutes.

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
| **Keyboard top-row mapping** | `./setup.sh --keyboard` or `./keyboard/install-keyboard.sh` |
| **Power tuning** | `./setup.sh --power` |
| **EC utility only** | `./setup.sh --ec` |
| **Battery-limit service (default 90%; e.g. 85%)** | `./ec/install-ec.sh --enable-battery-limit 85` |
| **Graphics fix (remove nomodeset)** | `./setup.sh --graphics` or `./scripts/fix-graphics.sh` |
| **Hardware diagnostics** | `./setup.sh --check` or `./scripts/detect-hardware.sh` |
| **Dry-run preview** | `./setup.sh --all --dry-run` |
| **Uninstall & rollback** | `./setup.sh --uninstall` |

## 📝 After Install

1. **Graphics**: If you installed via safe graphics, run `./scripts/fix-graphics.sh` then `sudo reboot` to enable `i915` acceleration (verify: `lsmod | grep i915`).
2. **Audio**: `aplay -l` should show `AVS I2S SSM4567` / `AVS I2S NAU8825` /
   `AVS HDMI` (PCM device `0`), `arecord -l` should show `AVS DMIC` (PCM device
   `0`); `wpctl status` should list `* Built-in Speakers (SSM4567)` +
   `Internal Digital Mic (DMIC)` — only `Dummy Output` means the UCM PCM index
   fix is missing (run `sudo ./audio/install-audio.sh --install`). Quick listen
   test: `speaker-test -D plughw:SSM4567,0 -c2 -l1`.
3. **EC & battery**: After `./setup.sh --all` (or `./setup.sh --ec`), the EC utility is
   installed as `c640-ec-control`. `c640-ec-control status` shows battery, fan and
   thermals; `c640-ec-control battery-limit 85` applies an 85% charge limit once
   (20–95, default 90); `c640-ec-control fan-silent` sets the fan to 0 RPM for quiet
   typing. For persistent protection across reboot/suspend, enable the service
   instead: `./ec/install-ec.sh --enable-battery-limit 85` (default 90 without an
   argument).
4. **Keyboard**: The default `systemd-hwdb` maps the top row to ChromeOS/media actions (Back, Forward, Refresh, Fullscreen/F11, Overview/Scale, Brightness, Mute, Volume) — not F1-F10. For F1-F10, run `./setup.sh --keyboard` first (keyd binds hwdb key names), then follow the canonical `keyd` procedure in [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md): read-only inspection, decision gate (for a new install, an existing `chell.conf` means STOP — do not overwrite it; an existing sole-owner config is updated only via the staged-copy "Updating an existing installation" subsection; a wildcard-only `default.conf` does not conflict), unique snapshot, validation before activation, current-invocation verification and full rollback. It installs the optional config as `/etc/keyd/chell.conf` and never replaces `/etc/keyd/default.conf`; migration backs it up and removes only the Chell id line. Search is Meta/Super immediately while held (`overload(meta, capslock)` + `overload_tap_timeout=200`: tap → CapsLock, hold → Meta layer `[meta:M]`); a tap under 200 ms with no other key pressed also emits CapsLock. Search+top-row emits F1-F10 in either release order; a top-row key alone keeps its media/action key. In the same `[meta:M]` layer, hold Search/Meta + Backspace → `Delete` (plain Backspace stays Backspace); Left Alt+Backspace → `Delete` is an optional commented-out `[alt:A]` block, inactive by default and only enabled by uncommenting both lines (`# [alt:A]` and `# backspace = delete`) — in the repo `cros.conf` for a fresh canonical install, or in the staged owning config for an existing installation (if that installed file predates the commented block, add/merge the `[alt:A]` block as described in the Updating subsection; never edit a live file under `/etc/keyd/` directly, and never copy the repo `cros.conf` over an existing/customized config); it can coexist with the Search binding (see [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) for the terminal word-delete trade-off). `k:0001:0001` scopes keyd to the AT keyboard vendor/product pair (the internal Chell keyboard), not a Chell DMI identity; USB/Bluetooth external keyboards keep their own config (any other AT keyboard advertising `0001:0001`, e.g. PS/2 or uinput, would also match).

## 📖 Next Steps

* Encounter trouble? See the [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md).
* MrChromebox firmware flashing and write-protect removal? See the [Firmware flashing & restore guide](FIRMWARE.md).
* Distribution-specific guide? See [Ubuntu/Debian](distros/ubuntu-debian.md),
  [Fedora](distros/fedora.md), [Arch](distros/arch-linux.md),
  [NixOS](distros/nixos.md), [openSUSE](distros/opensuse.md).
