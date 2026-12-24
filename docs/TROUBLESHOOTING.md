<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# 🛠️ Troubleshooting & Pitfall Guide (HP Chromebook 13 G1 - chell)

> **First install**: If the USB installer shows black screen, see [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md) - you must select **Ubuntu (safe graphics)** or add `nomodeset` via GRUB `e`.

This guide collects the most common problems encountered when installing and using Linux on the **HP Chromebook 13 G1 (Google `chell`)**, and how to resolve them at the root cause.

---

## Corrupt manifest or interrupted rollback

Stop other installers and preserve the manifest and backup tree before repair.
A corrupt manifest prevents reliable automatic rollback. Deleting it discards
recorded rollback coverage. Backups remain under the configured backup directory
(default `/var/backups/cros-enablement/<timestamp><target>`). Restore a trusted
manifest or verify records and backups for manual recovery. When a system restore replaces an existing entry and either side is a directory,
it requires `renameat2` / `RENAME_EXCHANGE` support — except a directory
backup over an existing non-directory entry, which is a reported conflict
that keeps the entry and its manifest record until the conflicting entry
is removed and the uninstall is re-run. Interrupted restores can
leave ambiguous `.rollback-*` stages containing displaced data. Inspect them
before removal. Automatic recovery sweep of interrupted marked builds only runs
under a trusted parent owned by the restoring user without group or world write
access; unmarked or ambiguous stages are retained for inspection. See [Recovering a corrupt manifest or interrupted restore](UNINSTALL.md#recovering-a-corrupt-manifest-or-interrupted-restore)
for the full recovery procedure.

## 🖥️ Graphics & Display

### 1. Black screen when selecting "Try or Install Ubuntu" from USB

* **Root cause**: `i915` KMS incompatible with chell's GOP/VBT on kernel 7.0
* **Solution**: Use **Ubuntu (safe graphics)** or edit GRUB `linux` line to append `nomodeset`, then `Ctrl+x` boot. See [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md).

### 2. After install still using simpledrm, no i915 (`lsmod | grep i915` empty)

* **Root cause**: Installer left `nomodeset` in `/etc/default/grub` (`quiet splash nomodeset`)
* **Solution**: run the project script.

  ```bash
  bash ./scripts/fix-graphics.sh
  ```

**Debian/Ubuntu manual example only** (does not install the modprobe
conf — see §11): back up `/etc/default/grub` first and abort the chain
on the first failure.

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo update-grub &&
  sudo update-initramfs -u
```

**Fedora BLS example**: save the pre-change arguments first (the
baseline is never overwritten once non-empty and the per-kernel records
are never overwritten; see §9); the repair is skipped if no verified
pre-edit record can be saved. It changes only one explicit entry (the
current default kernel), so re-apply it after kernel updates.

```bash
if sudo install -d -m 700 /var/backups/chell &&
   sudo sh -c '[ -s /var/backups/chell/grubby-before.txt ] ||
     { grubby --info=ALL > /var/backups/chell/grubby-before.txt.tmp &&
       [ -s /var/backups/chell/grubby-before.txt.tmp ] &&
       mv /var/backups/chell/grubby-before.txt.tmp /var/backups/chell/grubby-before.txt; }'; then
  kernel="$(sudo grubby --default-kernel)"
  info="$(sudo grubby --info="$kernel" 2>/dev/null)"
  cur_args="$(printf '%s\n' "$info" | sed -n 's/^args=//p')"
  record="/var/backups/chell/grubby-before.d/$(basename "$kernel").txt"
  in_baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print "yes"; exit } }
  ' /var/backups/chell/grubby-before.txt)"
  baseline_args="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { for (j = 1; j <= n; j++) if (lines[j] ~ /^args=/) { print substr(lines[j], 6); exit } } }
  ' /var/backups/chell/grubby-before.txt)"
  if [ -z "$kernel" ] || ! sudo test -e "$kernel" || [ -z "$info" ]; then
    echo "STOP: cannot resolve the default kernel entry - nothing changed." >&2
    false
  elif ! printf '%s\n' "$info" | grep -qE '^args='; then
    echo "STOP: cannot read the args line for $kernel - nothing changed." >&2
    false
  elif ! printf '%s\n' "$cur_args" | grep -qw nomodeset; then
    if sudo test -e "$record" ||
       printf '%s\n' "$baseline_args" | grep -qw nomodeset; then
      echo "nomodeset is already removed from $kernel - the initramfs rebuild may still be pending; rerunning it."
      sudo dracut --regenerate-all --force
    else
      echo "nomodeset is not set on $kernel - nothing to do."
    fi
  elif [ -n "$in_baseline" ] && [ "$baseline_args" != "$cur_args" ]; then
    echo "STOP: saved baseline args for $kernel differ from the current entry - reconcile by hand before retrying." >&2
    false
  elif [ -n "$in_baseline" ] ||
    { sudo install -d -m 700 /var/backups/chell/grubby-before.d &&
      { sudo test -e "$record" ||
        { printf '%s\n' "$info" | sudo tee "$record.tmp" >/dev/null &&
          sudo test -s "$record.tmp" &&
          sudo mv -n "$record.tmp" "$record"; }; } &&
      sudo test -s "$record" &&
      sudo grep -qxF "kernel=\"$kernel\"" "$record" &&
      [ "$(sudo sed -n 's/^args=//p' "$record")" = "$cur_args" ]; }; then
    sudo grubby --update-kernel="$kernel" --remove-args="nomodeset" &&
      info="$(sudo grubby --info="$kernel")" &&
      printf '%s\n' "$info" | grep -E '^kernel=' &&
      args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
      printf '%s\n' "$args_line" &&
      ! printf '%s\n' "$args_line" | grep -qw nomodeset &&
      sudo dracut --regenerate-all --force
  else
    echo "STOP: no verified pre-edit record for $kernel - kernel arguments unchanged." >&2
    echo "If $record exists, inspect it and /var/backups/chell/grubby-before.txt; reconcile by hand before retrying." >&2
    false
  fi
else
  echo "Baseline was not saved - aborting without changing kernel arguments." >&2
  false
fi
```

In its `nomodeset` branch the script writes the shared modprobe conf first
(a modprobe deployment or dependency-registration failure aborts before the
GRUB edit), then attempts Debian/Arch GRUB
regeneration and a Debian initramfs update, both tolerating failure
(`|| true`) — so after the script or a manual edit, install/restore all
files first, run **one** final successful regeneration and initramfs
rebuild, verify the active boot entry, and reboot only if both
succeeded (complete literals for openSUSE, Arch, NixOS and systemd-boot
are in the canonical §9 note below). After reboot, verify
`cat /proc/cmdline` shows no `nomodeset` and `lsmod | grep i915` shows
`i915`. If the Fedora block prints `STOP`, it could not prove the
pre-edit state - do not edit kernel arguments; inspect the record and
the baseline and reconcile by hand.

### 3. `xrandr` shows only `None-1` / `simpledrm` / no backlight

* **Check first**: confirm the primary driver really is `i915` and a
  backlight device exists:
  `lsmod | grep i915`,
  `readlink /sys/class/drm/card*/device/driver`, and
  `ls /sys/class/backlight/`.
* **Solution**: Same as #2 - enable `i915`, then `ls /sys/class/backlight/`
  should appear.
* **Caveat**: `xrandr` only reflects X11 / XWayland outputs — under a
  Wayland session it shows XWayland only, so `None-1`-only output there is
  an X11-scoped symptom, not proof the Wayland compositor has no display;
  rely on the driver/backlight checks above.

### 3.1 Black screen on boot with i915 loaded (CDCLK 337.5 MHz FIFO Underrun Trap)

* **Symptom**: `lsmod | grep i915` is normal (`i915` is loaded), display backlight is ON, and SSH / GDM3 and the GNOME Wayland session/background are running normally, but the physical panel (3200x1800@60Hz) outputs no image (black). `dmesg` reports `[drm] *ERROR* CPU pipe A FIFO underrun`.
* **Root cause**: MrChromebox UEFI GOP starts the display at CDCLK = 337.5 MHz. Linux `i915` fastboot handover inherits the framebuffer without a modeset. Because 3200x1800 requires Pixel Clock 361.31 MHz ($> 337.5\text{ MHz}$), the pipe underruns on cold boot.
* **Solution**:
  ```bash
  # Quick live recovery (triggers DPMS cycle / modeset to bump CDCLK to 450 MHz)
  bash ./scripts/fix-graphics.sh --cycle-dpms

  # Permanent fix (ensures kernel params + installs startup auto-fix service)
  sudo bash ./scripts/fix-graphics.sh
  ```
* **Deep-Dive**: See [docs/deep-dive/i915-graphics-cdclk.md](deep-dive/i915-graphics-cdclk.md) for full hardware analysis.

---

## 🔊 Audio (AVS SSM4567 / NAU8825 / DMIC)

### 4. No sound — only `Dummy Output` in `wpctl status` (kernel >= 6.16 UCM PCM index mismatch)

* **Check**: `wpctl status` Sinks shows only `Dummy Output` instead of `* Built-in Speakers (SSM4567)`; `pw-dump` shows every AVS card with profiles `{off, pro-audio}` and active `off`; `aplay -D hw:SSM4567,1 ...` fails with ENOENT (this ENOENT is expected on both fixed and unfixed systems because kernel >= 6.16 exposes only device `0`, so it is not the discriminator — check `wpctl status` and `grep hw:\\${CardId},` in the UCM instead). Kernel >= 6.16 exposes SSM4567/NAU8825/DMIC as PCM device `0` only; the HDMI card (`avs_hdaudio`) keeps devices `0`-`2` (HDMI1-HDMI3). The device `0` indices and the `speaker-test` example below are new-numbering examples; under legacy numbering use the `aplay -l` SSM4567 device (typically `,1`).
* **Root cause**: kernel >= 6.16 renamed the AVS cards (`AVS I2S SSM4567`, `AVS I2S NAU8825`, `AVS DMIC`, `AVS HDMI`) and renumbered the front-end PCMs; the distro UCM still references `hw:${CardId},1` (SSM4567/NAU8825) and `,2` (DMIC), so PipeWire's ACP backend cannot open the PCM, no HiFi profile is built, all cards stay on profile `off`, no hardware sink exists and PipeWire falls back to the silent `Dummy Output` — apps "play" and exit 0. Full chain: [audio/docs/root-cause.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/root-cause.md).
  * `alsaucm -c hw:SSM4567 dump text` can exit 0 and print `Verb.HiFi` while the profile still fails — parsing OK is **not** proof the PCM opens.
  * Secondary: HDMI vs speakers priority tie, fixed by `50-avs-chell.conf` (speakers 1500 > HDMI 500; mainly matters when a display with audio is attached).
* **Solution**:

  ```bash
  sudo bash ./audio/install-audio.sh --install   # conf.d symlinks + ,1/,2 -> ,0 + mixers + WirePlumber
  bash ./audio/diagnose-audio.sh
  wpctl status                              # expect Built-in Speakers (SSM4567) + Internal Digital Mic (DMIC)
  speaker-test -D plughw:SSM4567,0 -c2 -l1   # new numbering only
  ```

  > **After `alsa-ucm-conf` package updates, re-run the installer**: upgrades overwrite the patched UCM HiFi files and the stale `,1`/`,2` indices come back, and may revert the top-level SSM4567 `Hewlett_Packard-Chell-1.0.conf` BootSequence Master to `255` (+24 dB, first step near full-scale; see §4.1). Run `bash ./audio/install-audio.sh --check` first — new numbering: re-run to re-patch (BootSequence back to `191`, warned on `255` by `--check`/`diagnose-audio.sh`); legacy stock (`,1`/`,2`): re-run to re-patch the BootSequence gain within UCM (PCM indices left untouched; `conf.d` symlinks, WirePlumber configs, and mixers also run); legacy with UCM already `,0`: installer aborts at the PCM step by design, restore stock / disable obsolete per §5 instead of blindly re-running.
  Chell uses Intel AVS (`snd_soc_avs`) and needs no SOF UCM (unlike c640 `sof-rt5682`).

### 4.1 Speaker volume extremely low / silent after login

* **Root cause**: WirePlumber restores its saved node volume on login (observed as low as `0.06`) and writes it to the `DSP Volume` mixer, overriding the installer value; after reinstall/reboot `Left/Right Master` also resets to `15/255 (-66 dB)` (`-66.00 dB` hardware register at `0.375 dB/step`) and `DSP Volume` to `0` — effective mute with switches `[on]`.
* **Check**: `wpctl get-volume @DEFAULT_AUDIO_SINK@` (the diagnose script warns below `0.2`).
* **Solution**: `wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.5` is the persistent knob; if the mixer itself was reset, run `bash ./audio/install-audio.sh --check` first, then re-run `sudo bash ./audio/install-audio.sh --install` (sets Left/Right Master to `191` and reads back `<= 191` before raising `DSP 1500000000`, enabling Speaker/Boost switches, and running `alsactl store`; defensively mutes switches and skips `alsactl store` when `amixer` is present and `info` succeeds; when `amixer` is absent or `info` fails while `/proc/asound/cards` lists SSM4567 or is unreadable, it skips `alsactl store` without muting) — legacy with UCM already `,0` aborts by design, so restore stock / disable obsolete per §5 instead of blindly re-running.
* **Too loud (opposite side)**: speakers suddenly far too loud, first volume step already near full-scale. **Root cause**: the SSM4567 `BootSequence` in the top-level `/usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` sets Left/Right Master to `255` (+24 dB) on initial card setup / `alsactl init` when saved card state is absent or re-initialized (persisted into `/var/lib/alsa/asound.state`; once saved, `alsactl restore` restores saved values rather than re-running `BootSequence`; distinct from `FixedBootSequence`, verb `EnableSequence`, and live mixer values; note `install_audio` itself runs `alsactl init` before `fix_mixers()`); with the 6% first step (-24 dB at the DSP) the net gain is ≈0 dB (0 dBFS output for full-scale input) and higher steps clip. **Check**: `amixer -cSSM4567 cget name='Left Master Playback Volume'` (and Right) shows `: values=255` (distinct from the metadata `values=1`), and `grep -E "(Left|Right) Master Playback Volume" /usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`. **Solution**: re-run `sudo bash ./audio/install-audio.sh --install`, which patches the `BootSequence` `255` -> `191` (`0 dB`) in that canonical file (backed up via the manifest with `bootsequence_pkg_id` provenance [`dpkg md5sums`/`rpm -Vf`/`pacman -Qkk` per-file tri-state integrity check for pre-provenance legacy manifest records lacking `bootsequence_pkg_id`, atomic clear on `force=1`], `python3 -I` strict top-level parsing, fail-closed on symlink/non-regular/unreadable/empty/binary/malformed files and ALSA dotted/prefixed/nested overrides such as `BootSequence.1`/`!BootSequence`/`If.x.True.BootSequence`, any `FixedBootSequence` not followed by `[`, nested `{}`/`[]`, `Include`/`If` inside `BootSequence`, prefixed `cset`, and odd-backslash line continuations inside quoted `cset` arguments in top-level `BootSequence`, and atomic staging + `dev/ino/size/uid/gid/mode/SHA-256` TOCTOU checks + `mv -fT` [does not preserve xattrs/ACLs/hardlinks], so uninstall/rollback restores the original distro file). If step 1 aborts (missing/empty/unreadable/symlink/non-regular/binary/malformed), run `--uninstall` first, then check permissions/inspect/reinstall `alsa-ucm-conf` before retrying. After an `alsa-ucm-conf` update reverts Master to `255`, re-running `--install` refreshes the backup baseline before patching; when a newer package ships native `191` (including byte-identical copies detected via `bootsequence_pkg_id`), re-running `--install` refreshes the baseline so `--uninstall` preserves it instead of restoring an outdated `255` backup (manual/non-packaged byte-identical copies cannot be distinguished; running `--uninstall` *without* re-running `--install` first still restores the previously recorded baseline); when unchanged at the same package version and exact installer-patched copy, re-running is a no-op keeping the original `255` backup. `bash ./audio/install-audio.sh --check` and `bash ./audio/diagnose-audio.sh` warn explicitly on stale `255` and abnormal file/live states. The gain patch applies regardless of PCM numbering mode (legacy stock `,1`/`,2`: PCM indices left as-is, Master still patched to `191`); the only legacy exception is legacy with a UCM already rewritten to `,0`, where the installer aborts at the PCM step first and never reaches the gain patch — correct the `,0` indices first (restore the stock legacy `,1`/`,2`, or move to new numbering per §5), then re-run.

### 4.2 Internal microphone not working (DMIC) or device disappears

* **Root cause**: same UCM PCM index mismatch — DMIC capture references `hw:${CardId},2` while kernel >= 6.16 exposes device `0`; the installer rewrites `,2` -> `,0` as well.
* **Check / solution**:

  ```bash
  bash ./audio/install-audio.sh --check          # first: detected numbering + UCM mismatch
  sudo bash ./audio/install-audio.sh --install   # also fixes the DMIC CapturePCM index (new numbering)
  wpctl status                              # source: Internal Digital Mic (DMIC)
  arecord -l                                # note the listed DMIC capture device
  aplay -l                                  # note the listed SSM4567 playback device
  arecord -D plughw:DMIC,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav   # new numbering only; legacy DMIC typically ,2 — use the listed device
  aplay -D plughw:SSM4567,0 /tmp/mic.wav    # new numbering only; legacy SSM4567 typically ,1 — use the listed device, or inspect the WAV on another device
  ```

  If `--check` shows legacy numbering with UCM already `,0`, the installer aborts by design — restore stock / disable obsolete per §5 instead of blindly re-running. The DMIC NHLT warning `Endpoint format configuration not found` in `dmesg` is harmless.

### 5. Headset mic not working

* **Solution**: `arecord -l` check the listed `NAU8825` capture device;
  check Sources in `wpctl status`.
* **Verify**: the `wpctl status` source should be **Headset Mic** (not
  DMIC) and unmuted. Test capture directly:

  ```bash
  arecord -l   # note the NAU8825 capture device
  arecord -D plughw:NAU8825,0 -d2 -f S16_LE -r48000 -c2 /tmp/mic.wav   # new numbering only
  aplay -l   # note the NAU8825 playback device
  ```

  The device `0` example is new numbering only; legacy numbering may list
  NAU8825 at device `1` — use the listed device for both capture and
  playback. If the card/profile is off, run
  `bash ./audio/install-audio.sh --check` first; rerun
  `sudo bash ./audio/install-audio.sh --install` only for a mismatch repairable
  under the detected numbering (new numbering: stale `,1`/`,2`; legacy
  numbering: stock `,1`/`,2` kept). With legacy numbering but UCM already
  `,0`, the installer aborts by design — do **not** blindly reinstall;
  restore the stock UCM (reinstall `alsa-ucm-conf` or use the installer
  backup — see the obsolete-numbering procedure in
  [audio/docs/upstream.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/audio/docs/upstream.md))
  or disable `obsolete_card_names` and reboot, then rerun per §4.

### 5.1 Headset plugged in but speakers keep playing (no auto-switch)

* **Solution**: Restart the current user's WirePlumber service (first try):

  ```bash
  systemctl --user restart wireplumber
  ```

* **Verify**: `wpctl status` should show Headphones as the default sink.
  Also check jack detection (`amixer -c NAU8825` — look for the Jack /
  Headphone switch). Auto-switching is **not fully verified** on this
  hardware, so a manual `wpctl set-default <Headphones-id>` may be needed.

### 5.2 Audio muted after suspend/resume

* **Solution**:

  ```bash
  systemctl --user restart pipewire wireplumber
  ```

* **Verify**: check `wpctl status` / run `bash ./audio/diagnose-audio.sh`. If
  still muted, recheck the §4.1 mixer values (`Left/Right Master`,
  `DSP Volume`).

---

## ⌨️ Keyboard

### 6. Top-row ChromeOS keys (Back / Refresh / Brightness / Volume) not mapped

* **Root cause**: The system is missing the
  `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` scancode mapping. The default
  `systemd-hwdb` mapping provides ChromeOS/media actions (Back, Forward,
  Refresh, Fullscreen/F11, Overview/Scale, Brightness, Mute, Volume) — it
  does **not** emit F1-F10 by itself. (#42 gate: see 'Install refused' below)
* **Solution**:

  ```bash
  bash ./setup.sh --keyboard
  ```

### 6.1 Need F1-F10 from the top row, or Delete from Search+Backspace, or set Search to tap CapsLock / hold Super/Meta?

* **Solution**: The default `hwdb` mapping (item 6) is a prerequisite: install it
  first with `bash ./setup.sh --keyboard`, because the `keyd` config binds hwdb key
  names. Then follow the canonical `keyd` procedure in
  [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md):
  read-only inspection, decision gate (for a new install, an existing
  `chell.conf` means STOP — do not overwrite it; an existing sole-owner
  config is instead updated only via the "Updating an existing
  installation" subsection; a wildcard-only `default.conf` does not
  conflict), unique snapshot, validation
  before activation, current-invocation verification and full rollback. It
  installs the optional config as `/etc/keyd/chell.conf` and never replaces
  `/etc/keyd/default.conf`; migration backs it up and edits only Chell's
  ownership in `[ids]` (a single matching id line, or an ordered exclusion
  while keeping broader ids), leaving all other ids and bindings intact.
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

* **Check**: `ls -l /dev/cros_ec`. On stock permissions it may be
  `crw-------` root-only — use `sudo ectool` in that case. After
  `./ec/install-ec.sh` expect `crw-rw----+` root `plugdev` (mode `0660`;
  the trailing `+` is the `uaccess` ACL from the installed udev rule, not
  part of the mode).
* **Solution**: Ensure MrChromebox UEFI, not stock ChromeOS firmware.
* **If the node is missing entirely**, check before assuming firmware:
  `lsmod | grep cros_ec`, `dmesg | grep cros_ec`, and the
  `/sys/class/chromeos/cros_ec` binding.

### 8. Battery charges past the chosen limit (90% default) or `ERROR: Old EC doesn't support sustainer`

* **Symptom**: `ectool chargecontrol normal 80 90` prints
  `ERROR: Old EC doesn't support sustainer`, or the battery charges past
  your chosen limit (90% by default; pass e.g. `85` if you want 85%)
  after a reboot or suspend/resume.
* **Root cause**: Chell EC v1 firmware (`chell_v1.9.425`) only supports the
  basic charge states (`normal`, `idle`, `discharge`) — there is no
  sustainer algorithm that holds a charge percentage range in firmware.
  Enforcement is userspace polling: the daemon polls every 30 s while
  awake, and the sleep hook re-evaluates once on resume. Transient
  windows therefore remain: (a) at boot, before the daemon starts;
  (b) **during sleep itself** when suspending on AC below the limit —
  the last awake evaluation selected `auto`/`normal`, userspace is
  frozen during sleep, and the EC can keep charging in `normal` past
  the limit until the resume hook inhibits it (e.g. suspending at
  80% against an 85% limit); and (c) at resume, until the post hook
  re-evaluates. If suspending already at/above the limit, the last
  awake evaluation selected `inhibit-charge`/`idle`; that carried-in
  state is what the resume hook re-asserts on wake (per that
  evaluation, not an absolute sysfs guarantee).
* **Solution**: Enable the project's battery-limit service and sleep hook
  (valid range 20–95, default 90):

  ```bash
  ./ec/install-ec.sh --enable-battery-limit   # default 90%; pass e.g. 85 for 85%
  ```

  The service (`WantedBy=multi-user.target`) runs
  `c640-ec-control battery-daemon` (limit read from
  `/etc/default/c640-battery-limit` at startup) and starts at
  `multi-user.target` — there is a brief pre-daemon window at boot before
  the daemon starts. `c640-ec-sleep.sh` re-evaluates once on resume via
  the system-sleep post hook. It re-reads the percentage fresh from
  `/etc/default/c640-battery-limit` only if the service is active, the
  config is supported and valid, and the daemon's published snapshot still
  matches it. If the service is inactive or its state cannot be confirmed,
  the hook stands down and does not re-evaluate, so a manually set
  `battery-full`/`battery-idle` persists across resume. If the service is
  active but the config is unsupported or invalid, or the snapshot does not
  match, it skips evaluation and the running daemon remains authoritative.
  When it does evaluate, this ends overshoot after wake but
  cannot undo charging that crossed the limit during sleep. It attempts
  the AC bypass (`idle` / `inhibit-charge`) without relying on EC
  sustainer (best-effort, see verification note).
* **Changing the threshold later**: re-running
  `--enable-battery-limit <pct>` updates
  `/etc/default/c640-battery-limit`; if the service is already running,
  the installer itself restarts it and verifies the fresh invocation and
  the published limit before claiming the new value is effective — no
  separate restart is needed on that path. A manual restart remains the
  fallback after a hand-edit (e.g. `sudoedit
  /etc/default/c640-battery-limit`) or when the installer reports a
  failure: `systemctl enable --now` alone does **not** restart the running
  daemon, which keeps the old percentage it read at start (its loop is
  30 s) and can re-enable charging within 30 s, while the resume hook
  defers unless the service is active and its snapshot matches the new
  file — the two then disagree until the restart below, which is then
  **required**:

  ```bash
  sudo systemctl restart c640-battery-limit.service
  journalctl -u c640-battery-limit   # verify the startup limit
  cat /sys/class/power_supply/BAT0/charge_behaviour
  ```

  `c640-ec-control status` prints no charging current, so do not look
  for one there. With AC connected and capacity at/above the limit,
  `charge_behaviour` should show `[inhibit-charge]` (on battery it
  resets to `auto`/`normal`). Enforcement is best-effort and silently
  ignores failures on each channel independently: an absent
  `charge_behaviour` file, a failed sysfs write, or missing/failing
  `ectool` is ignored (one channel being unavailable may still work
  via the other). If the file is absent or does not show
  `[inhibit-charge]` on AC at/above the limit, do not assume the
  limit is enforced. Note `battery-limit` / `battery-eval` are
  one-shot evaluations of the current AC/capacity only — they do not
  monitor, and an active daemon overrides them on its next loop.

#### A charge-limit change failed

If enablement or verification fails, the installer tries to restore the
configuration and service state from immediately before this attempt.
A concurrent change to `/etc/default/c640-battery-limit` can prevent this.
If the error lists a recovery copy, compare it with the current file before
replacing anything. Keep the chosen `BATTERY_LIMIT` between 20 and 95.

Check `systemctl is-enabled c640-battery-limit.service` and
`systemctl is-active c640-battery-limit.service` separately. Only `enabled`
confirms persistent enablement. If the unit was running and you have
recovered the intended file, restart it to load the chosen limit.
A resume hook that cannot obtain the service lock skips that evaluation.
A running daemon checks again on its next poll.

### 9. Lid closed overnight drains more than 5–8% in sleep

* **Context**: Chell exposes `[s2idle] deep` (s2idle is the default, deep
  is available) with **no hardware S0ix** Modern Standby — see
  [power-and-suspend.md](deep-dive/power-and-suspend.md). Do not assume a
  guaranteed Package C10 (SLP_S0#) root cause, and do not assume ASPM is
  the fault: measure first, then change one thing at a time.

  1. **Diagnostics first** — record a baseline drain (battery % before and
     after a comparable lid-closed period), then check:

     ```bash
     bash ./scripts/check-s0ix.sh
     bash ./power/install-power.sh --check
     cat /sys/power/mem_sleep
     cat /sys/module/pcie_aspm/parameters/policy
     iw phy                     # find the phy name if phy0 is wrong
     iw phy phy0 wowlan show
     ```

     `iw` may need installing from your distro's packages. Note the
     shipped TLP profile already sets `PCIE_ASPM_ON_BAT=powersupersave`
     (`power/tlp/99-hp-chell.conf`), so ASPM on battery is normally
     already at its most aggressive setting.

  2. **Disable Wi-Fi wake** (Intel 7265 WoWLAN):

     ```bash
     sudo iw phy phy0 wowlan disable
     ```

     This is **runtime-only**: it resets on reboot and on interface
     reset, so reapply it after rebooting, or persist it via your
     network manager. Remeasure the drain after this change alone.

  3. **Ensure a power daemon is active**: `bash ./setup.sh --power` on
     Debian/Fedora/Arch/openSUSE families tries to install `thermald` +
     `tlp`. The installer captures their service state first (both captures
     are attempted) and aborts before enabling either service if either
     service-state capture fails (it does not enable without persisted
     baselines), then enables them
     with `systemctl enable --now thermald` and
     `systemctl enable --now tlp`; it returns 1 if either capture fails or
     either enable fails (both enables are attempted and failures are
     logged; a failed `systemctl enable` is not transactional, so enablement
     state may be partially changed) and does not print its success section,
     which fails the power install and an `--all` run via setup's `set -e`.
     A rerun reuses the saved baseline (first record wins). On
     NixOS/unsupported distros it does not install packages (install
     them declaratively/manually) though the config files are still
     deployed. Verify with `systemctl is-active thermald tlp` —
     `bash ./power/install-power.sh --check` warns about an inactive
     `thermald` but does not report an inactive `tlp` or
     `power-profiles-daemon`. Use `power-profiles-daemon` **or** TLP,
     not both.

  4. **Last-resort experiment only — `pcie_aspm=force`**: forcing ASPM
     may cause system lockups (kernel documentation), so do not persist
     it unconditionally and do not assume it will fix the drain or
     reach C10. Test it with a **temporary one-boot edit (GRUB `e` menu on
     GRUB systems)** (append `pcie_aspm=force` to the `linux` line for
     that boot only); if it hangs, remove it there and boot normally. Only if a
     one-boot / one-sleep-cycle test actually helps, persist it via the
     canonical note below (Fedora: use the (b) ASPM experiment block,
     which pins and records the exact kernel path for the documented
     rollback; never `DEFAULT` or `ALL`;
     Debian/Ubuntu/openSUSE/Arch: add it to `GRUB_CMDLINE_LINUX_DEFAULT` in
     `/etc/default/grub`, then regenerate and rebuild per the note; NixOS:
     add it to `boot.kernelParams`; systemd-boot: use the ASPM experiment
     block in the systemd-boot section, which saves an `aspm-` backup),
     verify the active boot entry, reboot only if
     generation and the initramfs rebuild both succeeded, and remeasure.
     Removal: undo only that token the same way (Fedora: the same
     recorded kernel path with `--remove-args="pcie_aspm=force"`; never
     `DEFAULT`), regenerate and rebuild, reboot only if both succeeded,
     and remeasure. Measure before/after in every case.

**Distro boot-config note (canonical): this §9 note is the canonical
procedure; the short forms in Quick Start step 1, §2 above and §11 below, and
[UNINSTALL.md](UNINSTALL.md) link here.**

* **Order rule — all files first, then one final rebuild:** install or
  restore **all** files first (the modprobe conf **and** the kernel
  arguments), then run **one** final successful bootloader regeneration
  **and** initramfs rebuild, verify the active boot entry, and
  reboot **only if both succeeded** (the scripts' `|| true` attempts do not
  count as success). After reboot, verify: `cat /proc/cmdline` (no
  `nomodeset`; `pcie_aspm=force` only if you persisted that §9
  experiment), `lsmod | grep i915`, and
  `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc`
  (expect `0 0 0` when the shipped modprobe conf applies).
* **Script scope:** in its `nomodeset` branch `fix-graphics.sh` writes
  the shared modprobe conf first (a modprobe deployment or
  dependency-registration failure aborts before the GRUB edit), then
  attempts Debian/Arch GRUB regeneration and a Debian initramfs update,
  both tolerating failure (`|| true`);
  `power/install-power.sh` writes the same modprobe conf with **no**
  rebuild at all — so a manual final rebuild (below) is required even
  after a "successful" script run, once every file is in place.

**Debian/Ubuntu:**

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo update-grub &&
  sudo update-initramfs -u
```

For the §9 experiment, instead add `pcie_aspm=force` to
`GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub` (and remove only
that token there to undo it) **after the same backup**, then regenerate
and rebuild as above.

**openSUSE (traditional GRUB, no BLS):**

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo grub2-mkconfig -o /boot/grub2/grub.cfg &&
  sudo dracut --regenerate-all --force
```

Add/remove `pcie_aspm=force` via `GRUB_CMDLINE_LINUX_DEFAULT` as for
Debian/Ubuntu above (after the same backup).

**Arch:**

```bash
backup="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)" &&
  [ ! -e "$backup" ] &&
  sudo cp -a /etc/default/grub "$backup" &&
  sudo sed -i 's/ *nomodeset//g' /etc/default/grub &&
  sudo grub-mkconfig -o /boot/grub/grub.cfg &&
  sudo mkinitcpio -P
```

If you use dracut on Arch instead of mkinitcpio, run
`sudo dracut --regenerate-all --force` instead of the `mkinitcpio`
line. Add/remove `pcie_aspm=force` via `GRUB_CMDLINE_LINUX_DEFAULT`
(after the same backup).

**Fedora (traditional BLS): kernel arguments are per-BLS-entry via `grubby`**

Plain `grub2-mkconfig` alone is **not reliable** here: it may leave the
BLS entries unchanged unless `--update-bls-cmdline` is supported and
passed through, and a rewrite from `GRUB_CMDLINE_LINUX` can drop
grubby-only arguments — so run `grubby` **last** and verify. Save the
current arguments first (BLS/`grubby` edits, including manual ones, are
**not** in the install manifest). This baseline is never overwritten
once non-empty; read it with
`sudo less /var/backups/chell/grubby-before.txt`. Per-kernel pre-edit
records for later kernels live in
`/var/backups/chell/grubby-before.d/` (also write-once). Any
later/current snapshot goes to a different file, e.g.
`/var/backups/chell/grubby-current.txt`.

**(a) Normal graphics repair** (remove `nomodeset`, verify, rebuild;
the repair is skipped if the baseline or a verified per-kernel record
cannot be saved):

```bash
if sudo install -d -m 700 /var/backups/chell &&
   sudo sh -c '[ -s /var/backups/chell/grubby-before.txt ] ||
     { grubby --info=ALL > /var/backups/chell/grubby-before.txt.tmp &&
       [ -s /var/backups/chell/grubby-before.txt.tmp ] &&
       mv /var/backups/chell/grubby-before.txt.tmp /var/backups/chell/grubby-before.txt; }'; then
  kernel="$(sudo grubby --default-kernel)"
  info="$(sudo grubby --info="$kernel" 2>/dev/null)"
  cur_args="$(printf '%s\n' "$info" | sed -n 's/^args=//p')"
  record="/var/backups/chell/grubby-before.d/$(basename "$kernel").txt"
  in_baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print "yes"; exit } }
  ' /var/backups/chell/grubby-before.txt)"
  baseline_args="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { for (j = 1; j <= n; j++) if (lines[j] ~ /^args=/) { print substr(lines[j], 6); exit } } }
  ' /var/backups/chell/grubby-before.txt)"
  if [ -z "$kernel" ] || ! sudo test -e "$kernel" || [ -z "$info" ]; then
    echo "STOP: cannot resolve the default kernel entry - nothing changed." >&2
    false
  elif ! printf '%s\n' "$info" | grep -qE '^args='; then
    echo "STOP: cannot read the args line for $kernel - nothing changed." >&2
    false
  elif ! printf '%s\n' "$cur_args" | grep -qw nomodeset; then
    if sudo test -e "$record" ||
       printf '%s\n' "$baseline_args" | grep -qw nomodeset; then
      echo "nomodeset is already removed from $kernel - the initramfs rebuild may still be pending; rerunning it."
      sudo dracut --regenerate-all --force
    else
      echo "nomodeset is not set on $kernel - nothing to do."
    fi
  elif [ -n "$in_baseline" ] && [ "$baseline_args" != "$cur_args" ]; then
    echo "STOP: saved baseline args for $kernel differ from the current entry - reconcile by hand before retrying." >&2
    false
  elif [ -n "$in_baseline" ] ||
    { sudo install -d -m 700 /var/backups/chell/grubby-before.d &&
      { sudo test -e "$record" ||
        { printf '%s\n' "$info" | sudo tee "$record.tmp" >/dev/null &&
          sudo test -s "$record.tmp" &&
          sudo mv -n "$record.tmp" "$record"; }; } &&
      sudo test -s "$record" &&
      sudo grep -qxF "kernel=\"$kernel\"" "$record" &&
      [ "$(sudo sed -n 's/^args=//p' "$record")" = "$cur_args" ]; }; then
    sudo grubby --update-kernel="$kernel" --remove-args="nomodeset" &&
      info="$(sudo grubby --info="$kernel")" &&
      printf '%s\n' "$info" | grep -E '^kernel=' &&
      args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
      printf '%s\n' "$args_line" &&
      ! printf '%s\n' "$args_line" | grep -qw nomodeset &&
      sudo dracut --regenerate-all --force
  else
    echo "STOP: no verified pre-edit record for $kernel - kernel arguments unchanged." >&2
    echo "If $record exists, inspect it and /var/backups/chell/grubby-before.txt; reconcile by hand before retrying." >&2
    false
  fi
else
  echo "Baseline was not saved - aborting without changing kernel arguments." >&2
  false
fi
```

`--update-kernel="$kernel"` changes one explicit BLS entry only: it
does not rewrite the shared defaults (`/etc/kernel/cmdline`,
`GRUB_CMDLINE_LINUX`), and the change is lost when a kernel update
creates a new entry - re-apply it after kernel updates. Never use
`ALL` here unless you have your own pre-change record of those shared
defaults. Restore **only your own** changes per the saved baseline or
per-kernel record, per token: re-add `nomodeset` only if the saved
record had it and you removed it, via that exact kernel path:

```bash
sudo less /var/backups/chell/grubby-before.txt   # compare with the current entries
sudo grubby --info=ALL | grep -E '^(kernel|args)='
# Example for one entry that had nomodeset before (the exact kernel= path is required):
kernel='/boot/vmlinuz-<version>'   # replace <version> with the exact kernel version
baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
  { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print; exit } }
' /var/backups/chell/grubby-before.txt)"
if [ -z "$baseline" ]; then
  baseline="$(sudo awk -v RS='index=' -v want="kernel=\"$kernel\"" '
    { n = split($0, lines, "\n"); for (i = 1; i <= n; i++) if (lines[i] == want) { print; exit } }
  ' "/var/backups/chell/grubby-before.d/$(basename "$kernel").txt" 2>/dev/null)"
fi
if [ -z "$baseline" ]; then
  echo "STOP: $kernel is not in the saved baseline or a per-kernel record - not re-adding nomodeset." >&2
  false
elif ! printf '%s\n' "$baseline" | grep -E '^args=' | grep -qw nomodeset; then
  echo "STOP: nomodeset was not in the saved record for $kernel - not re-adding it." >&2
  false
else
  sudo grubby --update-kernel="$kernel" --args="nomodeset" &&
    sudo grubby --info="$kernel" | grep -E '^(kernel|args)=' &&
    sudo grubby --info="$kernel" | grep -E '^args=' | grep -qw nomodeset
fi
```

On Silverblue/CoreOS (rpm-ostree) the repair is
`sudo rpm-ostree kargs --delete=nomodeset`; reboot only if the kargs
change succeeded and verify with `rpm-ostree kargs` and
`cat /proc/cmdline`.

**(b) OPTIONAL ASPM experiment** — only after a successful one-boot
test, behind this decision gate:

Do this **only** if the one-boot test in item 4 above **actually
helped** and you accept that forcing ASPM may lock the system up;
otherwise stop here. Keep at least one known-good entry untouched as a
fallback, target only the entry you tested, and never use `DEFAULT` or
`ALL` for this experiment. The block below pins the exact kernel path
once (from the running kernel; paste the tested path instead if it
differs), records it in `/var/backups/chell/aspm-kernel.txt`, and
verifies that entry before and after the change:

```bash
record=/var/backups/chell/aspm-kernel.txt
sudo install -d -m 700 /var/backups/chell
kernel="/boot/vmlinuz-$(uname -r)"   # or paste the exact kernel path you tested
info="$(sudo grubby --info="$kernel" 2>/dev/null)"
if ! sudo test -e "$kernel" || [ -z "$info" ]; then
  echo "STOP: cannot resolve the exact kernel entry." >&2
  false
elif sudo test -e "$record"; then
  echo "STOP: $record exists - finish the previous ASPM rollback first:" >&2
  sudo cat "$record" >&2
  false
elif printf '%s\n' "$info" | grep -E '^args=' | grep -qw pcie_aspm=force; then
  echo "pcie_aspm=force is already on $kernel - not adding it twice." >&2
  false
else
  printf '%s\n' "$kernel" | sudo tee "$record" >/dev/null &&
    printf '%s\n' "$info" | grep -E '^(kernel|args)=' &&
    sudo grubby --update-kernel="$kernel" --args="pcie_aspm=force" &&
    sudo grubby --info="$kernel" | grep -E '^(kernel|args)=' &&
    sudo grubby --info="$kernel" | grep -E '^args=' | grep -qw pcie_aspm=force &&
    sudo dracut --regenerate-all --force
fi
```

The experiment records the exact kernel path in
`/var/backups/chell/aspm-kernel.txt`, so the rollback cannot drift to a
newer default at the next kernel update. Reboot only if the grubby
update and the initramfs rebuild both succeeded, verify the active boot
entry, and remeasure. On Silverblue/CoreOS use
`sudo rpm-ostree kargs --append=pcie_aspm=force`.

**Rollback of the ASPM experiment** (same recorded entry only):

```bash
record=/var/backups/chell/aspm-kernel.txt
kernel="$(sudo cat "$record" 2>/dev/null)"
if [ -z "$kernel" ] || ! sudo test -e "$kernel"; then
  echo "STOP: no recorded kernel (or it no longer exists) - reconcile by hand; never re-resolve DEFAULT." >&2
  false
else
  sudo grubby --update-kernel="$kernel" --remove-args="pcie_aspm=force" &&
    info="$(sudo grubby --info="$kernel")" &&
    printf '%s\n' "$info" | grep -E '^kernel=' &&
    args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
    printf '%s\n' "$args_line" &&
    ! printf '%s\n' "$args_line" | grep -qw pcie_aspm=force &&
    sudo dracut --regenerate-all --force &&
    sudo rm -f "$record" ||
    { echo "STOP: removal was not verified or rebuild failed - $record kept; inspect the entry." >&2; false; }
fi
```

If the recorded kernel no longer exists, stop and reconcile by hand;
never re-resolve `DEFAULT`. On Silverblue/CoreOS use
`sudo rpm-ostree kargs --delete=pcie_aspm=force`. Reboot only if the
rollback and the rebuild both succeeded, and remeasure.

**NixOS:**

Set kernel parameters and modprobe options declaratively in
`configuration.nix` — `boot.kernelParams` (e.g. `pcie_aspm=force` for
the §9 experiment; simply do not list `nomodeset`) and
`boot.extraModprobeConfig` with the shipped lines
`options i915 enable_psr=0 enable_fbc=0 enable_dc=0` and
`options iwlwifi power_save=1 uapsd_disable=0` — then run
`sudo nixos-rebuild switch`. Do not persist these via hand-edited
`/etc/default/grub` or `/etc/modprobe.d`; removal is deleting the
tokens/lines in `configuration.nix` and running
`sudo nixos-rebuild switch` again.

**systemd-boot:**

`sudo bootctl list` shows the entry paths and types. Type #1 entries are
the mutable text files under `$entries/*.conf` (their
`options` line can be edited); Type #2 entries are UKIs/generated
`.efi` images whose command line is built into the image — never edit
those, change `/etc/kernel/cmdline` (or your ukify/kernel-install
config) and regenerate with `kernel-install`/your distro's tooling,
verifying with `bootctl`.

Back up the selected entry first and edit it only if the copy succeeded.
`entries` resolves the boot partition in this order: the boot path
(`bootctl --print-boot-path`; XBOOTLDR when present, otherwise the ESP),
then the ESP (`bootctl --print-esp-path`), then `/boot` as a last resort.
Replace `ENTRY_ID` with the full entry file name from `bootctl list`
(e.g. `arch.conf`), including its extension:

```bash
sudo install -d -m 700 /var/backups/chell/systemd-boot
sudo bootctl list
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # Type #1 entry only
sudo cp -a -n "$entry" /var/backups/chell/systemd-boot/ &&
  sudo cmp -s "$entry" "/var/backups/chell/systemd-boot/$(basename "$entry")" &&
  sudo sed -i '/^options /s/ *nomodeset//g' "$entry" &&
  sudo grep -H '^options' "$entry"
```

Only if the saved copies prove **every** entry carries the token may
you apply the same edit to all Type #1 entries; copy them all first so
a failed backup aborts before any edit:

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
if sudo cp -a -n "$entries"/*.conf /var/backups/chell/systemd-boot/; then
  stale=
  for f in "$entries"/*.conf; do
    sudo cmp -s "$f" "/var/backups/chell/systemd-boot/$(basename "$f")" || stale="$stale $f"
  done
  if [ -n "$stale" ]; then
    echo "STOP: stale backup - restore/archive it first:$stale" >&2
    false
  else
    sudo sed -i '/^options /s/ *nomodeset//g' "$entries"/*.conf &&
      sudo grep -H '^options' "$entries"/*.conf
  fi
else
  echo "STOP: backup failed - entries left unchanged." >&2
  false
fi
```

If an edit fails (for example an immutable entry), stop and restore
only the `options` lines of the entries you already changed (same
diff-first procedure as the restore block below) before continuing.

Backups are write-once, so never copy a whole entry back: after a
kernel update the backup may be stale and would revert `kernel=`/
`initrd=`, not just `options`. Redefine `entries` and `entry` if you are
in a new shell and diff the read-only backup against the current entry:
the block below undoes only the token this procedure changed, and if
the options differ by anything else it stops and asks you to reconcile
by hand (later additions such as `resume=` are preserved). Then verify:

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # same entry as above
backup_name="$(basename "$entry")"   # §9 ASPM: backup_name="aspm-$(basename "$entry")"
token="nomodeset"                   # §9 ASPM: token="pcie_aspm=force"
op=remove                           # §9 ASPM: op=add
backup="/var/backups/chell/systemd-boot/$backup_name"   # read-only: never edit it
if ! sudo test -r "$backup" || ! sudo test -r "$entry"; then
  echo "STOP: cannot read $backup or $entry - nothing restored (after a completed ASPM rollback the backup is archived as $backup.done.*)." >&2
  false
elif ! back_rest="$(sudo sed '/^options /d' "$backup")"; then
  echo "STOP: cannot read $backup - nothing restored." >&2
  false
elif ! cur_rest="$(sudo sed '/^options /d' "$entry")"; then
  echo "STOP: cannot read $entry - nothing restored." >&2
  false
elif [ "$back_rest" != "$cur_rest" ]; then
  echo "STOP: backup and entry differ in more than the options line - fix this entry by hand:" >&2
  sudo diff -u "$backup" "$entry" >&2
  false
else
  old_count="$(sudo grep -c '^options ' "$backup" || true)"
  cur_count="$(sudo grep -c '^options ' "$entry" || true)"
  if [ "${old_count:-0}" -eq 1 ] && [ "${cur_count:-0}" -eq 1 ]; then
    ok=1
    old="$(sudo sed -n 's/^options //p' "$backup")" || ok=
    cur="$(sudo sed -n 's/^options //p' "$entry")" || ok=
    d_raw="$(diff -u <(printf '%s\n' "$old" | tr ' ' '\n' | sed '/^$/d' | sort) \
                    <(printf '%s\n' "$cur" | tr ' ' '\n' | sed '/^$/d' | sort))"
    rc=$?
    d="$(printf '%s\n' "$d_raw" | grep -E '^[+-][^+-]' || true)"
    if [ -z "$ok" ] || [ "$rc" -gt 1 ]; then
      echo "STOP: could not read or diff the options lines - reconcile by hand." >&2
      false
    elif [ "$d" = "-$token" ] && [ "$op" = remove ]; then
      sudo sed -i '/^options /s/$/ '"$token"'/' "$entry" &&   # removed by the repair: put it back
        sudo grep -H '^options' "$entry"
    elif [ "$d" = "+$token" ] && [ "$op" = add ]; then
      sudo sed -i -E '/^options /{s/(^| )'"$token"'( |$)/\1/; s/ +$//}' "$entry" &&   # added by the experiment: remove it
        sudo grep -H '^options' "$entry" &&
        sudo mv "$backup" "$backup.done.$(date +%Y%m%d%H%M%S)"
    elif [ -z "$d" ]; then
      if [ "$op" = add ] && sudo grep -E '^options ' "$entry" | grep -qw "$token"; then
        echo "STOP: $token is still in $entry but matches the backup - stale aspm- backup? reconcile by hand." >&2
        false
      elif [ "$op" = add ]; then
        echo "Nothing to undo for $token - archiving the blocking backup $backup."
        sudo mv "$backup" "$backup.done.$(date +%Y%m%d%H%M%S)" &&
          sudo grep -H '^options' "$entry"
      else
        echo "Nothing to undo for $token."
        sudo grep -H '^options' "$entry"
      fi
    else
      echo "STOP: entry changed since the backup - reconcile by hand:" >&2
      printf '%s\n' "$d" >&2
      false
    fi
  else
    echo "STOP: $backup or $entry does not have exactly one options line - reconcile by hand." >&2
    false
  fi
fi
```

If the diff shows anything other than the `options` line, stop and
fix that entry by hand: the backup is stale for it.

This per-entry restore does not cover the shared default command line:
if you ran `--update-kernel=ALL` yourself, it may also have changed
`/etc/kernel/cmdline` (Fedora/BLS) or `GRUB_CMDLINE_LINUX` in
`/etc/default/grub` (Debian/GRUB). Compare them with your own
pre-change record and restore them if changed (the repair procedure
leaves a write-once `/etc/default/grub.bak.*` backup), then regenerate
the bootloader and initramfs.

For the §9 experiment only (after the one-boot test helped), save a
distinct pre-experiment copy first, then reuse the restore block above
with the `aspm-` values (`backup_name="aspm-$(basename "$entry")"`,
`token="pcie_aspm=force"`, `op=add`); never reuse the `nomodeset` backup:

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # the Type #1 entry you tested
backup="/var/backups/chell/systemd-boot/aspm-$(basename "$entry")"
opts="$(sudo grep -c '^options ' "$entry" 2>/dev/null || true)"
if sudo test -e "$backup" || sudo test -L "$backup"; then
  echo "STOP: $backup already exists - finish the previous ASPM rollback first." >&2
  false
elif ! sudo test -r "$entry"; then
  echo "STOP: cannot read $entry - entry left unchanged." >&2
  false
elif sudo grep -E '^options ' "$entry" | grep -qw pcie_aspm=force; then
  echo "STOP: pcie_aspm=force is already in $entry - not adding it twice." >&2
  false
elif [ "${opts:-0}" -ne 1 ]; then
  echo "STOP: $entry does not have exactly one options line - reconcile by hand." >&2
  false
elif ! sudo cp -a -n "$entry" "$backup" || ! sudo test -r "$backup"; then
  echo "STOP: backup failed - entry left unchanged." >&2
  false
else
  sudo sed -i '/^options /s/$/ pcie_aspm=force/' "$entry" &&
    sudo grep -H '^options' "$entry" &&
    sudo grep -E '^options ' "$entry" | grep -qw pcie_aspm=force
fi
```

If `bootctl` reports no boot path and your ESP is at `/efi` or
`/boot/efi`, use that prefix instead of the `/boot` fallback. Then run
your distro's initramfs generator (e.g. `sudo update-initramfs -u`,
`sudo dracut --regenerate-all --force`, or `sudo mkinitcpio -P`).

### 10. Closing the lid does not suspend

* **Solution**: Confirm `/etc/systemd/logind.conf.d/99-hp-chell-lid.conf`
  (installed by `bash ./power/install-power.sh`), or `/etc/systemd/logind.conf`,
  sets:

  ```ini
  [Login]
  HandleLidSwitch=suspend
  HandleLidSwitchExternalPower=suspend
  HandleLidSwitchDocked=ignore
  LidSwitchIgnoreInhibited=yes
  ```

  The shipped drop-in also sets `HandleLidSwitchDocked=ignore` and
  `LidSwitchIgnoreInhibited=yes` (the last two lines above). On NixOS,
  set `services.logind` `lidSwitch` in `configuration.nix` and
  rebuild, and reboot only if the rebuild succeeded, instead of
  editing the generated `/etc` files.

  > **After changing logind settings, reboot — do not run
  > `systemctl restart systemd-logind`**: restarting `systemd-logind` during
  > an active desktop session logs out every logged-in user (the session
  > leader is lost during deserialization, the GNOME session collapses and it
  > looks like a system crash). The new setting takes effect at the next
  > boot only, so reboot (save your work first). Logging out of the
  > desktop and back in is **not** enough: it does not restart the
  > system `systemd-logind`.

  ```bash
  # Do not do this:
  # sudo systemctl restart systemd-logind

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
    keypress is still needed — the project treats this as a known
    limitation, not verified behaviour).

    **Primary — one-variable PSR-only trial:** test the PSR candidate
    alone with a trial file containing **only**
    `options i915 enable_psr=0`. The wholesale shipped conf also sets
    FBC/DC and iwlwifi, so a change (or no change) after copying it
    wholesale cannot be attributed to PSR alone.

    Inspect the baseline first — record what is already in effect
    before adding the trial file:

    ```bash
    sudo grep -RHE '^[[:space:]]*options[[:space:]]+i915([[:space:]]|$)' /etc/modprobe.d/ 2>/dev/null || true
    grep i915.enable_psr= /proc/cmdline || true
    sudo cat /sys/module/i915/parameters/enable_psr
    ```

    Record the `enable_psr` baseline from the sysfs read above: if it
    is already `0`, this trial adds nothing. On NixOS, use
    `boot.extraModprobeConfig` in `configuration.nix` instead of
    `/etc/modprobe.d` (see the canonical §9 note).

    Create the trial file only if it does not exist yet and PSR is not
    already off. This guard never overwrites an existing file or a
    dangling symlink:

    ```bash
    trial=/etc/modprobe.d/99-hp-chell-psr-trial.conf
    psr=/sys/module/i915/parameters/enable_psr
    val="$(sudo cat "$psr" 2>/dev/null)"
    if [ -e "$trial" ] || [ -L "$trial" ]; then
      echo "STOP: $trial already exists - run the Restore block first if it is from an earlier trial, otherwise inspect or remove it by hand." >&2
      false
    elif [ ! -e "$psr" ]; then
      echo "STOP: $psr is missing - is i915 loaded? Nothing written." >&2
      false
    elif [ "$val" = 0 ]; then
      echo "STOP: enable_psr is already 0 - the trial adds nothing." >&2
      false
    elif [ -z "$val" ]; then
      echo "STOP: could not read $psr - nothing written." >&2
      false
    elif [ "$val" != -1 ] && [ "$val" != 1 ] && [ "$val" != 2 ]; then
      echo "STOP: unexpected enable_psr value '$val' - nothing written." >&2
      false
    else
      printf '%s\n' 'options i915 enable_psr=0' | sudo tee "$trial" >/dev/null &&
        sudo chmod 0644 "$trial"
    fi
    ```

    Then run ONE final successful initramfs rebuild with your
    distro's generator AFTER placing the file (canonical §9 note;
    Debian/Ubuntu example below). Reboot manually only if it
    succeeded, then continue with the checks after reboot:

    ```bash
    sudo update-initramfs -u   # Debian/Ubuntu example — see §9 distro note
    ```

    After reboot, verify the trial actually took effect:

    ```bash
    sudo cat /sys/module/i915/parameters/enable_psr
    grep i915.enable_psr= /proc/cmdline || true
    ```

    Expect `0` from the sysfs read. The cmdline grep is unchanged by
    this trial (it only sets a modprobe option): a cmdline
    `i915.enable_psr=` value or a later-sorting modprobe file can
    override the trial file, so if sysfs is not `0` the result says
    nothing about PSR — resolve that conflict first. Other i915
    parameters set by other files still apply.

    **Restore:** confirm the trial file still contains exactly what
    this trial wrote, then remove it:

    ```bash
    trial=/etc/modprobe.d/99-hp-chell-psr-trial.conf
    if [ "$(cat "$trial" 2>/dev/null)" = 'options i915 enable_psr=0' ]; then
      sudo rm -f "$trial"
    else
      echo "STOP: $trial is not the file this trial created - inspect it by hand." >&2
      false
    fi
    ```

    Then rebuild the initramfs AGAIN (your distro's generator, per
    §9). This block is safe to re-run on its own if the rebuild fails;
    reboot manually only after it succeeded:

    ```bash
    if [ ! -e /etc/modprobe.d/99-hp-chell-psr-trial.conf ] && [ ! -L /etc/modprobe.d/99-hp-chell-psr-trial.conf ]; then
      sudo update-initramfs -u   # Debian/Ubuntu example — see §9 distro note
    else
      echo "STOP: /etc/modprobe.d/99-hp-chell-psr-trial.conf still exists - restore it first; no rebuild done." >&2
      false
    fi
    ```

    After reboot, compare with the baseline: the trial file must be
    gone, the modprobe listing must match what you recorded at the
    start, and sysfs must be back at the recorded value:

    ```bash
    sudo grep -RHE '^[[:space:]]*options[[:space:]]+i915([[:space:]]|$)' /etc/modprobe.d/ 2>/dev/null || true
    grep i915.enable_psr= /proc/cmdline || true
    sudo cat /sys/module/i915/parameters/enable_psr
    if [ ! -e /etc/modprobe.d/99-hp-chell-psr-trial.conf ] && [ ! -L /etc/modprobe.d/99-hp-chell-psr-trial.conf ]; then
      echo "trial file removed"
    else
      echo "STOP: trial file still present - the restore did not complete." >&2
      false
    fi
    ```

    **Combined experiment (secondary, not an isolated PSR trial):**
    the shipped conf remains available as a combined experiment — it
    also sets FBC/DC and iwlwifi
    (`options iwlwifi power_save=1 uapsd_disable=0`), so any change
    cannot be attributed to PSR alone. If you try it wholesale, back
    up the existing destination first (the suffix is not `.conf`, so
    modprobe ignores the backup): a manual `install -D` is not
    manifest-tracked, so `--uninstall` will not restore it, and the
    write below is skipped if the backup fails:

    ```bash
    dest=/etc/modprobe.d/99-hp-chell-power.conf
    backup="$dest.bak.$(date +%Y%m%d%H%M%S).$$"   # note this path for the undo step
    if [ -e "$backup" ] || [ -L "$backup" ]; then
      echo "STOP: $backup already exists - not overwriting it." >&2
      false
    elif [ -e "$dest" ] || [ -L "$dest" ]; then
      if sudo cp -a "$dest" "$backup"; then
        sudo install -D -m 0644 power/modprobe.d/99-hp-chell-power.conf "$dest"
      else
        echo "STOP: backup failed - $dest left unchanged." >&2
        false
      fi
    else
      sudo install -D -m 0644 power/modprobe.d/99-hp-chell-power.conf "$dest"
    fi
    ```

    Then run the final rebuild per §9 (Debian/Ubuntu example below)
    and reboot only if it succeeded:

    ```bash
    sudo update-initramfs -u   # Debian/Ubuntu example — see §9 distro note
    ```

    To undo, restore the recorded backup, rebuild the initramfs
    again, and reboot only if that rebuild succeeded:

    ```bash
    dest=/etc/modprobe.d/99-hp-chell-power.conf
    backup="$dest.bak.<timestamp>.<pid>"   # the path noted at backup time
    if [ -e "$backup" ]; then
      sudo cp -a "$backup" "$dest" &&
        sudo update-initramfs -u   # Debian/Ubuntu example — see §9 distro note
    else
      echo "STOP: $backup not found - not touching $dest." >&2
      false
    fi
    ```

    Only if no backup was made (the destination did not exist before
    the experiment): remove the file this experiment installed. The
    content check keeps you from deleting something else, and the
    removal needs its own rebuild:

    ```bash
    dest=/etc/modprobe.d/99-hp-chell-power.conf
    if [ "$(cat "$dest" 2>/dev/null)" = "$(cat power/modprobe.d/99-hp-chell-power.conf)" ]; then
      sudo rm -f "$dest" &&
        sudo update-initramfs -u   # Debian/Ubuntu example — see §9 distro note
    else
      echo "STOP: $dest does not match the shipped conf - inspect it by hand." >&2
      false
    fi
    ```

    Then reboot only if the rebuild succeeded and re-run the baseline
    i915 listing to verify.

    Note `bash ./power/install-power.sh` additionally tries to
    install/enable `tlp` + `thermald` (supported families; see §9),
    deploys the TLP profile, the lid drop-in, and the
    WirePlumber anti-pop rule — it changes many variables, so it is not an
    isolated PSR trial. Its modprobe deployment is
    manifest-tracked and backed up.

    !!! note
        The shipped `99-hp-chell-power.conf` simply omits the
        upstream-removed (>= 7.0) `iwlwifi d0i3_disable` option — do not
        re-add it. The installer copies the file unchanged on all kernels;
        there is no kernel-conditional removal (see the header comment in
        that file).
* **If the panel is still black with `enable_psr=0`**: try
  `MUTTER_DEBUG_FORCE_KMS_MODE=simple` in `/etc/environment` (isolates the
  atomic-KMS resume path, see drm/i915/kernel#16825), or watch for a
  post-resume screen-off event with
  `busctl monitor org.gnome.SettingsDaemon.Power` (would confirm the
  user-layer re-blackening hypothesis). Report to GNOME/mutter#4111.

---

## 📌 Other

* **Install refused: "refusing to mutate unverified hardware"**: the #42 DMI gate blocks system mutations unless exact-tier Chell DMI is detected (`product_name` `Chell` (any vendor), or `HP Chromebook 13 G1` with an HP-family anchored vendor including `HP`/`Hewlett-Packard` prefix variants; board is decisive only if product is empty/generic); related Lars/Glados hardware is blocked except keyboard (see below); diagnostics (`--check`) and uninstall/rollback remain available. If you intentionally want device-specific settings on another machine, re-run with `--allow-unverified` or `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1` (e.g. `bash setup.sh --all --allow-unverified`). Beyond the exact tier, keyboard-only needs no opt-in only when `sys_vendor`+`product_name` match a shipped hwdb rule (Google `Chell`/`Glados`/`Lars`/`Dratini`/`Hatch`; HP/Hewlett-Packard `Chell`, `HP Chromebook 13 G1`, `c640`) — board/family-only Lars/Glados does not qualify; raw vendor/product case and hyphenation must also match the shipped hwdb rules (e.g. `Lars` not `lars`, `Hewlett-Packard` with hyphen), other spellings need `--allow-unverified`. A `CROS_DMI_DIR` fixture counts as simulated (not a real DMI source) and also needs `--allow-unverified` for a real install (dry-run preview is OK without it). Put the flag after `sudo` (`sudo bash setup.sh --all --allow-unverified`); `VAR=1 sudo ...` is stripped by default sudoers `env_reset` (use the flag or `sudo env VAR=1 ...`, e.g. `sudo env CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 bash setup.sh --all`).
* **Shared file still present after a single-module uninstall**: expected while another module still owns the file — rollback logs `[KEPT SHARED FILE]` (and `[MATERIALIZED CO-OWNER]` when a legacy single-owner record is reconciled from other manifest evidence). The two shared files are `/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf` (audio + power) and `/etc/modprobe.d/99-hp-chell-power.conf` (power + graphics). Check the `components` owners for the target record in `/var/lib/cros-enablement/install-manifest.json` (`bash ./scripts/backup-restore.sh --list` shows all `components` owners when the list is non-empty, and uses the legacy `component` when it is absent or empty), then uninstall the remaining module(s) or run the full `bash ./setup.sh --uninstall` to restore/remove it. Duplicate valid records for one target are corrupt state, not auto-merged: target lookup, validation, and writers refuse them (`bash ./scripts/backup-restore.sh --list` still lists duplicates rather than refusing them), and rollback of that target keeps all duplicate copies, fails, and marks `_rollback_quarantine` on the selected copy or copies (a single-component rollback marks only the copies selected for that component; copies belonging to other components are untouched until their rollback); repair or quarantine the manifest manually (see [UNINSTALL](UNINSTALL.md)). A non-empty `components` owner list must start with the legacy `component` field; a record whose first owner contradicts `component` is malformed/corrupt state rejected by validation, readers, writers, and global service/group/remove preflights (`bash ./scripts/backup-restore.sh --list` labels the first-owner mismatch as untrusted), isolated/kept by rollback (attributed by its legacy `component` or `all`), and previewed per record (see [UNINSTALL](UNINSTALL.md)).
* **`fix-graphics.sh` refuses to enable the CDCLK service without a verified service-state baseline**: the installer runs `systemctl daemon-reload` after writing the unit, captures the unit's prior enable/active state, and confirms a usable matching service-state record exists in the install manifest before enabling. It fails fast — exits nonzero and prints no success line — when the reload fails; when `manifest_add_service` fails, for example because the manifest's global validation rejects an unrelated malformed `components` record, a matching malformed or duplicate service record exists, a systemd state query is unclassifiable, or the service-record write fails (it logs `Could not record chell-cdclk-fix.service state in the install manifest ...`; an unreadable manifest may abort earlier during manifest access with its own error); when the post-capture check reports the matching record is missing or unusable; or when `systemctl enable` fails or cannot see the installed unit (`Failed to enable chell-cdclk-fix.service ...`). `systemctl` stderr is preserved for reload and enable failures. This is application policy, not a systemd-wide guarantee: the installer does not call `systemctl enable` without a saved baseline so rollback can restore the prior state, but a failed `systemctl enable` is not transactional and may have partially changed the unit's enablement; reruns reuse the saved baseline (first record wins). Fix the manifest/unit/systemd error printed above and rerun `bash ./scripts/fix-graphics.sh` on a booted system with working systemd — a plain rerun re-enters the service step when the unit file, service record, or enabled state is missing, and `bash ./scripts/fix-graphics.sh --install-service` does the same explicitly. Offline/chroot environments vary: state queries or `daemon-reload` may be unavailable so capture typically fails fast, while filesystem-based enablement may still succeed depending on the environment; the installer aborts rather than enabling without a captured baseline, so complete the service step on first boot with working systemd and do not manually enable the unit before the installer records its baseline. Failures after the script/unit files have been written (reload, service-state capture, record verification, or enable) leave them tracked, so a plain rerun first is the normal recovery (preflight failures before those writes do not); if a script/unit file later has no manifest record while an install manifest exists, uninstall keeps it in place (see [UNINSTALL](UNINSTALL.md)). Uninstall also performs checked `systemctl disable`/`stop` (confirmed disabled/absent and inactive/absent, with `systemctl` stderr preserved) for an older manifest that has a confirmed single-owner installer-created unit file (`was_existing: false`) but no matching service record, and for a genuine no-manifest legacy leftover; failure, unknown state, or malformed/duplicate/ambiguous service or record state retains files, records, and the pending marker and exits nonzero (the marker is updated atomically and non-regular/symlink marker paths are rejected before rollback). The #42 hardware gate still applies to these install paths (diagnostics/runtime and uninstall remain available); overriding it requires the explicit `--allow-unverified` flag or `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1`.
* **Wi-Fi 7265 not found**: `lspci -k | grep 7265` -> `iwlwifi` should bind;
  after disconnecting, reload with
  `sudo modprobe -r iwlmvm iwlwifi && sudo modprobe iwlmvm`, or reboot.
* **Fingerprint**: HP Chromebook 13 G1 has no fingerprint sensor (see
  [COMPATIBILITY.md](COMPATIBILITY.md)); this repo ships no fingerprint
  installer, and c640-only fingerprint docs/code do not apply to chell.
* **More**: See [PITFALL-01: Safe Graphics / nomodeset](pitfalls/01-safe-graphics-nomodeset.md)
