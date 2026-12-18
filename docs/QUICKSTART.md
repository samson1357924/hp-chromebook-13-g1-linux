<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# 🚀 Quick Start Guide (HP Chromebook 13 G1 - chell)

This guide walks you through enabling Linux on **HP Chromebook 13 G1 (Google `chell`, baseboard `lars` family, Skylake-Y)** in a few minutes.

> **First pitfall**: The Ubuntu installer will only enter the live/install UI via **Ubuntu (safe graphics)** or by pressing `e` in GRUB and appending `nomodeset` to the `linux` line. See [PITFALL-01: nomodeset for installer](pitfalls/01-safe-graphics-nomodeset.md).

## ⚡ One-Liner Setup

Copy and run the commands below to automatically install the keyboard top-row mapping, the ALSA UCM2 audio configuration (AVS), power and EC tuning, and the graphics fix:

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git ~/projects/hp-chromebook-13-g1-linux
cd ~/projects/hp-chromebook-13-g1-linux
bash setup.sh --all
```

## 🧭 Common Commands

| Purpose | Command |
| :--- | :--- |
| **Full install (keyboard + audio + power + EC + graphics fix)** | `bash setup.sh --all` |
| **Audio install/fix (AVS SSM4567/NAU8825)** | `bash setup.sh --audio` or `bash ./audio/install-audio.sh --install` |
| **Audio diagnostics only** | `bash ./audio/install-audio.sh --check` |
| **Keyboard top-row mapping** | `bash setup.sh --keyboard` or `bash ./keyboard/install-keyboard.sh` |
| **Power tuning** | `bash setup.sh --power` |
| **EC utility only** | `bash setup.sh --ec` |
| **Battery-limit service (default 90%; e.g. 85%; installer restarts it if already running)** | `./ec/install-ec.sh --enable-battery-limit 85` |
| **Graphics fix (remove nomodeset; script: Debian/Arch GRUB + Debian initramfs only — other distros: see step 1 below and Troubleshooting §9)** | `bash setup.sh --graphics` or `bash ./scripts/fix-graphics.sh` |
| **Hardware diagnostics** | `bash setup.sh --check` or `bash ./scripts/detect-hardware.sh` |
| **Diagnostic bundle** | `bash setup.sh --sysreport` |
| **Dry-run preview** | `bash setup.sh --all --dry-run` |
| **Unverified hardware (gate #42)** | Mutating installs require exact-tier Chell DMI (`product_name` Chell (any vendor); or HP-family vendor + `chromebook 13 g1` product sequence (incl. full `HP Chromebook 13 G1`; HP-family incl. prefix variants like HP Inc); or board Chell when product is empty/generic) and refuse otherwise; `--check`/`--uninstall` stay available. Override deliberately with `bash setup.sh --all --allow-unverified` or `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 bash setup.sh --all`. Beyond the exact tier, keyboard-only needs no opt-in only when `sys_vendor`+`product_name` match a shipped hwdb rule (Google Chell/Glados/Lars/Dratini/Hatch; HP/Hewlett-Packard Chell, `HP Chromebook 13 G1`, c640) — board/family-only Lars/Glados does not qualify; raw vendor/product case and hyphenation must also match the shipped hwdb rules (e.g. `Lars` not `lars`, `Hewlett-Packard` with hyphen), other spellings need `--allow-unverified`. A `CROS_DMI_DIR` fixture counts as simulated and also needs opt-in for a real install; `--dry-run` preview is OK without it. |
| **Uninstall & rollback** | `bash setup.sh --uninstall` |

## 📝 After Install

Fedora only: save the pre-change baseline once before any manual `grubby`
change (the guarded write never overwrites a non-empty baseline; if the block reports that
the baseline was not saved, stop and do not change kernel arguments):

```bash
if sudo install -d -m 700 /var/backups/chell &&
   sudo sh -c '[ -s /var/backups/chell/grubby-before.txt ] ||
     { grubby --info=ALL > /var/backups/chell/grubby-before.txt.tmp &&
       [ -s /var/backups/chell/grubby-before.txt.tmp ] &&
       mv /var/backups/chell/grubby-before.txt.tmp /var/backups/chell/grubby-before.txt; }'; then
  echo "Baseline is saved (or already exists) - safe to edit kernel arguments."
else
  echo "Baseline was not saved - aborting without changing kernel arguments." >&2
  false
fi
```

Kernels installed later are not in this baseline: the §9(a) repair block in
the [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md) saves a per-kernel
record under `/var/backups/chell/grubby-before.d/` before it first edits such
a kernel, and never overwrites it.

1. **Graphics**: If you installed via safe graphics, run `bash ./scripts/fix-graphics.sh`
   first to enable `i915` acceleration. Script scope: in its `nomodeset`
   branch it writes the shared modprobe conf first (a modprobe/dependency
   failure aborts before the GRUB edit), then attempts Debian/Arch GRUB
   regeneration and a Debian initramfs update, both tolerating failure
   (`|| true`), and `power/install-power.sh` writes the same
   modprobe conf with no rebuild
   — so finish manually on every distro, with all files in place first:
   Fedora — save the pre-change baseline once with the block above (a non-empty baseline is never overwritten), then run the guarded Fedora block in §9(a) of the [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md) to remove `nomodeset`: it saves and verifies the per-kernel record first, changes one explicit entry only, verifies the entry and rebuilds initramfs (one explicit entry only: re-apply after kernel updates; use `--update-kernel=ALL` only if you have your own record of `/etc/kernel/cmdline` and `GRUB_CMDLINE_LINUX`);
   Debian/Ubuntu, Arch and openSUSE — back up first, then chain the edit
   with regeneration, e.g. Debian/Ubuntu:
   `backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)"; [ ! -e "$backup" ] && sudo cp -a /etc/default/grub "$backup" && sudo sed -i 's/ *nomodeset//g' /etc/default/grub && sudo update-grub && sudo update-initramfs -u`
   (Arch/openSUSE: same `cp -a` backup and `sed`, then `sudo grub-mkconfig -o /boot/grub/grub.cfg` / `sudo grub2-mkconfig -o /boot/grub2/grub.cfg` respectively);
   NixOS — set `boot.kernelParams` in `configuration.nix`; systemd-boot —
   edit the entry `options` line. Complete literals and the full order
   rule are in the canonical §9 note in the
   [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md). Then run **one**
   final initramfs rebuild (`sudo update-initramfs -u` / `sudo dracut --regenerate-all --force` / `sudo mkinitcpio -P` / `sudo nixos-rebuild switch`, as applicable for your distro) **after** all files are in place, verify the active boot entry no longer has `nomodeset`, and reboot **only if** regeneration and the rebuild both succeeded. After reboot verify `cat /proc/cmdline` (no `nomodeset`), `lsmod | grep i915`, and `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc` (expect `0 0 0` when the shipped modprobe conf applies).
2. **Audio**: Use the devices `aplay -l` / `arecord -l` actually list.
   Numbering is installer-detected, in order: the live `obsolete_card_names`
   parameter (`/sys/module/snd_soc_avs/parameters/obsolete_card_names`), then
   an explicit cmdline/`modprobe` setting (cmdline beats `modprobe.d`), then
   the kernel >= 6.16 fallback — not kernel version alone. Under new
   numbering, `aplay -l` should show `AVS I2S SSM4567` /
   `AVS I2S NAU8825` (PCM device `0`) / `AVS HDMI` (devices `0-2`),
   `arecord -l` should show `AVS DMIC` (PCM device `0`), and — as a
   new-numbering example — a quick listen test is
   `speaker-test -D plughw:SSM4567,0 -c2 -l1`. With legacy numbering (e.g.
   kernel < 6.16 fallback or `obsolete_card_names=1`), use the device
   `aplay -l` shows (SSM4567 typically device `1`, e.g.
   `plughw:SSM4567,1`). In either case, `wpctl status` should list
   `* Built-in Speakers (SSM4567)` + `Internal Digital Mic (DMIC)`; only
   `Dummy Output` **may** indicate a missing/mismatched UCM PCM fix — run
   `bash ./audio/install-audio.sh --check` and see Troubleshooting §4 before
   `--install`.
3. **EC & battery**: After `bash setup.sh --all` (or `bash setup.sh --ec`), the EC utility is
   installed as `c640-ec-control`. `c640-ec-control status` shows battery via
   sysfs always; fan and thermals only when ectool is present (the EC installer
   does not supply ectool unless you placed `ec/bin/ectool`).
   `c640-ec-control battery-limit 85` is one-shot only: it checks the current AC
   state and capacity and inhibits charging only if on AC and capacity>=85%
   (otherwise auto/normal, including when unplugged); it does not monitor future
   changes, does not write `/etc/default/c640-battery-limit`, and an active
   daemon overrides it (re-evaluates every 30s). For
   persistent protection across reboot/resume, enable the service instead:
   `./ec/install-ec.sh --enable-battery-limit 85` (default 90 without an argument;
   valid 20-95). If the service is already running, the installer itself
   restarts it and verifies the fresh invocation and the published limit; a
   manual `sudo systemctl restart c640-battery-limit.service` is the fallback
   only after a hand-edit to `/etc/default/c640-battery-limit` or if the
   installer reports a failure. Verify the new limit in
   `journalctl -u c640-battery-limit -n 20` and
   `cat /sys/class/power_supply/BAT0/charge_behaviour` (expect
   `[inhibit-charge]` only on AC at/above the limit; otherwise auto/normal).
   Polling runs only while awake (every 30 s, plus once on resume), so
   suspending on AC below the limit can let auto/normal charging continue
   past the limit during sleep until the resume hook inhibits it.
   Enforcement is best-effort via sysfs charge_behaviour and/or ectool;
   if charge_behaviour is missing or not [inhibit-charge] on AC at/above
   the limit, do not assume it is enforced (see Troubleshooting §8).
   Optional and temporary,
   for light load only: `c640-ec-control fan-silent` sets fan duty to 0 via
   ectool (requires ectool); the script does no temperature monitoring or
   time-limit — restore with `c640-ec-control fan-auto` afterwards, or if
   temperatures rise use `c640-ec-control fan-auto`.
4. **Keyboard**: The default `systemd-hwdb` maps the top row to ChromeOS/media actions (Back, Forward, Refresh, Fullscreen/F11, Overview/Scale, Brightness, Mute, Volume) — not F1-F10. For F1-F10, run `bash setup.sh --keyboard` first (keyd binds hwdb key names), then follow the canonical `keyd` procedure in [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md): read-only inspection, decision gate (for a new install, an existing `chell.conf` means STOP — do not overwrite it; an existing sole-owner config is updated only via the staged-copy "Updating an existing installation" subsection; a wildcard-only `default.conf` does not conflict), unique snapshot, validation before activation, current-invocation verification and full rollback. It installs the optional config as `/etc/keyd/chell.conf` and never replaces `/etc/keyd/default.conf`; migration backs it up and edits only Chell's ownership in `[ids]`, leaving all other ids and bindings intact. Search is Meta/Super immediately while held (`overload(meta, capslock)` + `overload_tap_timeout=200`: tap → CapsLock, hold → Meta layer `[meta:M]`); a tap under 200 ms with no other key pressed also emits CapsLock. Search+top-row emits F1-F10 in either release order; a top-row key alone keeps its media/action key. In the same `[meta:M]` layer, hold Search/Meta + Backspace → `Delete` (plain Backspace stays Backspace); Left Alt+Backspace → `Delete` is an optional commented-out `[alt:A]` block, inactive by default and only enabled by uncommenting both lines (`# [alt:A]` and `# backspace = delete`) — in the repo `cros.conf` for a fresh canonical install, or in the staged owning config for an existing installation (if that installed file predates the commented block, add/merge the `[alt:A]` block as described in the Updating subsection; never edit a live file under `/etc/keyd/` directly, and never copy the repo `cros.conf` over an existing/customized config); it can coexist with the Search binding (see [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) for the terminal word-delete trade-off). `k:0001:0001` scopes keyd to the AT keyboard vendor/product pair (the internal Chell keyboard), not a Chell DMI identity; USB/Bluetooth external keyboards keep their own config (any other AT keyboard advertising `0001:0001`, e.g. PS/2 or uinput, would also match).

## 📖 Next Steps

* Encounter trouble? See the [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md).
* MrChromebox firmware flashing and write-protect removal? See the [Firmware flashing & restore guide](FIRMWARE.md).
* Distribution-specific guide? See [Ubuntu/Debian](distros/ubuntu-debian.md),
  [Fedora](distros/fedora.md), [Arch](distros/arch-linux.md),
  [NixOS](distros/nixos.md), [openSUSE](distros/opensuse.md).
