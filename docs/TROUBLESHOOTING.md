<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# 🛠️ Troubleshooting & Pitfall Guide (HP Chromebook 13 G1 - chell)

> **First install**: If the USB installer shows black screen, see [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md) - you must select **Ubuntu (safe graphics)** or add `nomodeset` via GRUB `e`.

## 🖥️ Graphics & Display

### 1. Black screen when selecting "Try or Install Ubuntu" from USB

* **Root cause**: `i915` KMS incompatible with chell's GOP/VBT on kernel 7.0
* **Solution**: Use **Ubuntu (safe graphics)** or edit GRUB `linux` line to append `nomodeset`, then `Ctrl+x` boot. See `docs/pitfalls/01-safe-graphics-nomodeset.md`

### 2. After install still using simpledrm, no i915 (`lsmod | grep i915` empty)

* **Root cause**: Installer left `nomodeset` in `/etc/default/grub` (`quiet splash nomodeset`)
* **Solution**:
  ```bash
  ./scripts/fix-graphics.sh
  # or
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub && sudo update-grub && sudo reboot
  ```

### 3. `xrandr` shows only `None-1` / `simpledrm` / no backlight

* **Solution**: Same as #2 - enable `i915`, then `ls /sys/class/backlight/` should appear.

### 3.1 Black screen on boot with i915 loaded (CDCLK 337.5 MHz FIFO Underrun Trap)

* **Symptom**: `i915` is loaded, display backlight is ON, SSH / GDM3 is fully running, but screen outputs no image (black). `dmesg` reports `[drm] *ERROR* CPU pipe A FIFO underrun`.
* **Root cause**: MrChromebox UEFI GOP starts the display at CDCLK = 337.5 MHz. Linux `i915` fastboot handover inherits the framebuffer without a modeset. Because 3200x1800 requires Pixel Clock 361.31 MHz ($> 337.5\text{ MHz}$), the pipe underruns on cold boot.
* **Solution**:
  ```bash
  # Quick live recovery (triggers DPMS cycle / modeset to bump CDCLK to 450 MHz)
  ./scripts/fix-graphics.sh --cycle-dpms

  # Permanent fix (ensures kernel params + installs startup auto-fix service)
  sudo ./scripts/fix-graphics.sh
  ```
* **Deep-Dive**: See [docs/deep-dive/i915-graphics-cdclk.md](deep-dive/i915-graphics-cdclk.md) for full hardware analysis.

## 🔊 Audio (AVS SSM4567 / NAU8825 / DMIC)

### 4. No sound — only `Dummy Output` in `wpctl status` (kernel >= 6.16 UCM PCM index mismatch)

* **Check**: `wpctl status` Sinks shows only `Dummy Output` instead of `* Built-in Speakers (SSM4567)`; `pw-dump` shows every AVS card with profiles `{off, pro-audio}` and active `off`; `aplay -D hw:SSM4567,1 ...` fails with ENOENT (this ENOENT is expected on both fixed and unfixed systems because kernel >= 6.16 exposes only device `0`, so it is not the discriminator — check `wpctl status` and `grep hw:\\${CardId},` in the UCM instead). Kernel >= 6.16 exposes SSM4567/NAU8825/DMIC as PCM device `0` only; the HDMI card (`avs_hdaudio`) keeps devices `0`-`2` (HDMI1-HDMI3).
* **Root cause**: kernel >= 6.16 renamed the AVS cards (`AVS I2S SSM4567`, `AVS I2S NAU8825`, `AVS DMIC`, `AVS HDMI`) and renumbered the front-end PCMs; the distro UCM still references `hw:${CardId},1` (SSM4567/NAU8825) and `,2` (DMIC), so PipeWire's ACP backend cannot open the PCM, no HiFi profile is built, all cards stay on profile `off`, no hardware sink exists and PipeWire falls back to the silent `Dummy Output` — apps "play" and exit 0. Full chain: [audio/docs/root-cause.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/root-cause.md).
  * `alsaucm -c hw:SSM4567 dump text` can exit 0 and print `Verb.HiFi` while the profile still fails — parsing OK is **not** proof the PCM opens.
  * Secondary: HDMI vs speakers priority tie, fixed by `50-avs-chell.conf` (speakers 1500 > HDMI 500; mainly matters when a display with audio is attached).
* **Solution**:

  ```bash
  sudo ./audio/install-audio.sh --install   # conf.d symlinks + ,1/,2 -> ,0 + mixers + WirePlumber
  ./audio/diagnose-audio.sh
  wpctl status                              # expect Built-in Speakers (SSM4567) + Internal Digital Mic (DMIC)
  speaker-test -D plughw:SSM4567,0 -c2 -l1
  ```

  > **After `alsa-ucm-conf` package updates, re-run the installer**: upgrades overwrite the patched UCM HiFi files and the stale `,1`/`,2` indices come back.
  Chell uses Intel AVS (`snd_soc_avs`) and needs no SOF UCM (unlike c640 `sof-rt5682`).

### 4.1 Speaker volume extremely low / silent after login

* **Root cause**: WirePlumber restores its saved node volume on login (observed as low as `0.06`) and writes it to the `DSP Volume` mixer, overriding the installer value; after reinstall/reboot `Left/Right Master` also resets to `15/255 (-65dB)` and `DSP Volume` to `0` — effective mute with switches `[on]`.
* **Check**: `wpctl get-volume @DEFAULT_AUDIO_SINK@` (the diagnose script warns below `0.2`).
* **Solution**: `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5` is the persistent knob; re-run `sudo ./audio/install-audio.sh --install` if the mixer itself was reset (sets `Left/Right Master 191`, `DSP 1500000000`, `alsactl store`).

### 4.2 Internal microphone not working (DMIC)

* **Root cause**: same UCM PCM index mismatch — DMIC capture references `hw:${CardId},2` while kernel >= 6.16 exposes device `0`; the installer rewrites `,2` -> `,0` as well.
* **Check / solution**:

  ```bash
  sudo ./audio/install-audio.sh --install   # also fixes the DMIC CapturePCM index
  wpctl status                              # source: Internal Digital Mic (DMIC)
  arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav
  aplay -D plughw:SSM4567,0 /tmp/mic.wav    # or inspect the WAV on another device
  ```

  The DMIC NHLT warning `Endpoint format configuration not found` in `dmesg` is harmless.

### 5. Headset mic not working

* **Solution**: `arecord -l` check `NAU8825` capture; `wpctl status` sources

### 5.1 Headset plugged in but speakers keep playing (no auto-switch)

* **Solution**: Restart the current user's WirePlumber service:

  ```bash
  systemctl --user restart wireplumber
  ```

### 5.2 Audio muted after suspend/resume

* **Solution**:

  ```bash
  systemctl --user restart wireplumber pipewire
  ```

---

## ⌨️ Keyboard

### 6. Top-row ChromeOS keys not mapped

* **Solution**: `./setup.sh --keyboard` installs
  `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb`. The default `systemd-hwdb`
  mapping provides ChromeOS/media actions (Back, Forward, Refresh,
  Fullscreen/F11, Overview/Scale, Brightness, Mute, Volume) — it does **not**
  emit F1-F10 by itself.

### 6.1 Need F1-F10 from the top row, or Delete from Search+Backspace?

* **Solution**: The default `hwdb` mapping (item 6) is a prerequisite: install it
  first with `./setup.sh --keyboard`, because the `keyd` config binds hwdb key
  names. Then follow the canonical `keyd` procedure in
  [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md):
  read-only inspection, decision gate (for a new install, an existing
  `chell.conf` means STOP — do not overwrite it; an existing sole-owner
  config is instead updated only via the "Updating an existing
  installation" subsection; a wildcard-only `default.conf` does not
  conflict), unique snapshot, validation
  before activation, current-invocation verification and full rollback. It
  installs the optional config as `/etc/keyd/chell.conf` and never replaces
  `/etc/keyd/default.conf`; migration backs it up and removes only the Chell id
  line.
* **Behavior**: Search is Meta/Super immediately while held
  (`overload(meta, capslock)` + `[global] overload_tap_timeout=200`: tap →
  CapsLock, hold → Meta layer); a tap shorter than
  200 ms with no other key pressed while Search is down also emits CapsLock (at
  >=200 ms, or after another key press, it does not). Search+top-row emits
  F1-F10 in either release order; a top-row key pressed alone keeps its
  media/action key. In the same `[meta:M]` layer, hold Search/Meta + Backspace
  → `Delete` (this is active by default in `cros.conf`); plain Backspace alone
  stays Backspace.
* **Optional Left Alt+Backspace → `Delete` (inactive by default)**: never
  edit a live file under `/etc/keyd/` directly, and never copy the repo
  `cros.conf` over an existing or customized config. Follow only the
  self-contained "Updating an existing installation" subsection in
  [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md):
  it stages and validates only the single owning config and activates only
  that file; if the commented pair is present, uncomment both lines, and
  if the pair is absent, add or merge the `[alt:A]` block as described
  there (STOP on a conflicting local `backspace` binding); it preserves
  the recorded service state (a stopped or disabled service is not enabled
  or started for a mere update, and live verification is deferred until
  it is next started — the verify block then judges the state at that
  time: active verifies, still inactive defers, failed/unknown or
  unexpectedly stopped fails and rolls back), verifies that the new
  current invocation still matches the same owner, and rolls back only
  that owner on error. Do not substitute
  the install or migration activation/rollback steps for it; revert via
  the same subsection. It can coexist with the Search binding, and Right
  Alt/AltGr (`rightalt`/`altgr`) is unchanged. Trade-off: Left
  Alt+Backspace normally deletes the previous word in terminals, so
  enabling it overrides that system-wide on the internal keyboard.
* `k:0001:0001` scopes keyd to the AT keyboard vendor/product pair (the
  internal keyboard on Chell) — not a Chell DMI identity. USB/Bluetooth
  external keyboards have different ids and keep their own config; any other
  AT keyboard advertising `0001:0001` (for example PS/2 or uinput) would also
  match.
* **Device discovery / journal evidence**: if the internal keyboard id is
  unclear, stop `keyd` (`sudo systemctl stop keyd`), run
  `sudo keyd.rvaiya monitor` (Debian/Ubuntu package) or `sudo keyd monitor`
  (source build), press Search and a top-row key, note the FULL printed device
  id, then `sudo systemctl start keyd`. For the current service run, inspect
  `journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"`.
* `keyd check` requires keyd >= 2.6. `keyd.rvaiya` is the Debian/Ubuntu
  **package** binary (the service is still `keyd`); a source build installs
  `keyd` at `/usr/local/bin/keyd`, so `keyd check ...` applies there. Ubuntu
  26.04 ships 2.5.0, where the command prints usage and exits 0 **without
  validating anything** — the canonical procedure's fallback covers this.
* X11 users may need to reapply `setxkbmap` after restarting `keyd`. If a bad
  config makes typing unusable, keyd's panic sequence (hold `Backspace` +
  `Escape` + `Enter`) is an **emergency stop only**: it does not restore files,
  and while the service stays enabled the bad config returns on the next start
  or boot. Keep a root shell or a second TTY open.

---

## 🔋 EC / Power

### 7. `/dev/cros_ec` missing

* **Check**: `ls -l /dev/cros_ec` should be `crw-------` (MrChromebox 2606.1 OK)
* **Solution**: Ensure MrChromebox UEFI, not stock ChromeOS firmware

### 8. Battery charges past the limit (85% local / 90% default) or `ERROR: Old EC doesn't support sustainer`

* **Symptom**: `ectool chargecontrol normal 80 90` prints
  `ERROR: Old EC doesn't support sustainer`, or the battery charges past the
  limit (85% local, 90% default) after a reboot or suspend/resume.
* **Root cause**: Chell EC v1 firmware only supports the basic charge states
  (`normal`, `idle`, `discharge`) — there is no sustainer algorithm that holds
  a charge percentage range in firmware. Without an early-boot daemon and a
  resume hook there is a transient window at boot/resume where the default
  `normal` charging applies.
* **Solution**: Enable the project's battery-limit service and sleep hook:

  ```bash
  ./ec/install-ec.sh --enable-battery-limit   # default 90%; pass e.g. 85 for 85%
  ```

  The service runs `c640-ec-control battery-daemon` (limit from
  `/etc/default/c640-battery-limit`), is enabled at boot, and
  `c640-ec-sleep.sh` reapplies it on resume via the system-sleep hook. It
  drives the 0 mA AC bypass (`idle` / `inhibit-charge`) without relying on EC
  sustainer. Verify with `c640-ec-control status` or `ectool battery` —
  charging current should be `0 mA` at or above the limit.

### 9. Lid closed overnight drains more than 5–8% in sleep

* **Root cause**: Intel 7265 Wi-Fi wake-on-wireless-LAN (WoWLAN) or PCIe ASPM
  power saving not fully enabled, so the SoC cannot reach the low-power
  Package C10 (SLP_S0#) state.
* **Solution**:

  1. Disable Wi-Fi wake:

     ```bash
     sudo iw phy phy0 wowlan disable
     ```

  2. Add `pcie_aspm=force` to `GRUB_CMDLINE_LINUX_DEFAULT` in
     `/etc/default/grub`, then run `sudo update-grub`.
  3. Ensure a power daemon is active: `./setup.sh --power` already installs
     and enables `tlp` and `thermald` (`./power/install-power.sh --check`
     reports status); otherwise install `tlp` or `power-profiles-daemon`.

### 10. Closing the lid does not suspend

* **Solution**: Confirm `/etc/systemd/logind.conf.d/99-hp-chell-lid.conf`
  (installed by `./power/install-power.sh`), or `/etc/systemd/logind.conf`,
  sets:

  ```ini
  [Login]
  HandleLidSwitch=suspend
  HandleLidSwitchExternalPower=suspend
  ```

  > **After changing logind settings, reboot — do not run
  > `systemctl restart systemd-logind`**: restarting `systemd-logind` during
  > an active desktop session logs out every logged-in user (the session
  > leader is lost during deserialization, the GNOME session collapses and it
  > looks like a system crash). The new setting only takes effect at the next
  > boot/login anyway, so rebooting (or logging out and back in) is the safe
  > way to apply it.

  ```bash
  # Do not do this:
  sudo systemctl restart systemd-logind

  # Do this instead — the lid rule takes effect after reboot:
  sudo systemctl reboot
  ```

  *(Observed 2026-08-18 on HP Chromebook 13 G1: restarting systemd-logind
  triggered a full logout storm that looked like a system crash.)*

### 11. Black screen after opening the lid (needs a keypress/tap to light up)

* **Symptom**: After lid suspend (sleep mode `[s2idle] deep` — s2idle is
  the default, deep is available; system has resumed, `PM: suspend exit`)
  the panel stays **black** until a
  keypress or tap. Input reaches the lock screen normally — not a crash.
* **Root cause candidates (2026-08-18)**:
  1. **GNOME user layer re-blackens the screen** (most likely, matches the
     "keypress recovers it" symptom): `gsd-power` turns the panel off during
     suspend; the screen-shield lock animation stalls while the display is
     off and, on resume, completes and the power plugin turns the screen
     **off again** (GNOME/mutter#4111, candidate fix gnome-shell!3742 — not
     yet merged).
  2. **Skylake i915 PSR resume bug** (drm/i915) or a kernel 7.0 eDP backlight
     regression (drm/i915/kernel#16791, #16825) — less likely, as those would
     not recover on keypress.
* **Project mitigation**: `power/install-power.sh` deploys the modprobe
  tuning `options i915 enable_psr=0 enable_fbc=0 enable_dc=0` as a candidate
  fix for suspend/resume black screens. Installed and rebooted on this unit
  2026-08-19, it did **not** resolve the local lid-open black screen (a
  keypress is still needed — accepted behaviour; see
  [verification.md](verification.md)). To try it manually:

  ```bash
  ./power/install-power.sh   # or manually:
   sudo install -D -m 0644 power/modprobe.d/99-hp-chell-power.conf \
      /etc/modprobe.d/99-hp-chell-power.conf
  sudo update-initramfs -u
  sudo systemctl reboot
  ```

  > [!NOTE]
  > On kernel ≥ 7.0 the installer automatically removes the upstream-removed
  > `iwlwifi d0i3_disable` parameter (see the header comment in that file).
* **If the panel is still black with `enable_psr=0`**: try
  `MUTTER_DEBUG_FORCE_KMS_MODE=simple` in `/etc/environment` (isolates the
  atomic-KMS resume path, see drm/i915/kernel#16825), or watch for a
  post-resume screen-off event with
  `busctl monitor org.gnome.SettingsDaemon.Power` (would confirm the
  user-layer re-blackening hypothesis). Report to GNOME/mutter#4111.

---

## 📌 Other

* **Wi-Fi 7265 not found**: `lspci -k | grep 7265` -> `iwlwifi` should bind, reload `sudo modprobe iwlwifi`
* **Fingerprint**: HP Chromebook 13 G1 has no fingerprint sensor (see
  [COMPATIBILITY.md](COMPATIBILITY.md)); this repo ships no fingerprint
  installer, and c640-only fingerprint docs/code do not apply to chell.
* **More**: See `docs/pitfalls/01-safe-graphics-nomodeset.md`
