<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

# 🔄 Uninstallation & Rollback Guide (chell)

`./setup.sh --uninstall` removes the components this project installed.
Files changed by the installers are backed up to
`/var/backups/cros-enablement/` with a manifest (`install-manifest.json` in
`/var/lib/cros-enablement/`). Rollback restores the recorded file backups
and recorded systemd service states when restoration succeeds (see the
qualified notes below); it is not a whole-system snapshot.

Before uninstalling, inspect what is recorded:

```bash
./scripts/backup-restore.sh --list
```

Run uninstall as your normal user (the scripts use `sudo` internally) or
with `sudo ./setup.sh --uninstall` from the same account you installed
from. A pure root shell can skip adding/removing the invoking user from
`plugdev` and skip user-session cleanup.

## One-Click Full Uninstall

```bash
./setup.sh --uninstall
```

Removes: (list order is not execution order)

1. Audio AVS configs (`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`, `50-disable-suspend.conf` and `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlinks; PCM index fixes are rolled back via manifest)
2. Keyboard `hwdb` `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` (after
   rollback, `systemd-hwdb update` and a udev trigger regenerate the hwdb
   database)
3. Power tuning (logind settings)
4. EC utilities, the battery-limit service (default 90%; pass e.g. `85`
   for a 20–95 value) and the `c640-ec-sleep.sh` sleep/resume hook
5. Graphics fix (nomodeset removal).
   **Limitation: graphics uninstall restores/removes only the
   manifest-recorded files (including a recorded `/etc/default/grub`) and
   disables `chell-cdclk-fix.service`; power uninstall likewise rolls
   back only recorded files (including the shared modprobe conf if power
   owns its record); neither regenerates the bootloader configuration or
   the initramfs, and manual Fedora BLS/`grubby` edits are not in the
   manifest. After rollback has restored/removed the files, run one
   final successful regeneration and initramfs rebuild per the canonical
   §9 note in the [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md)
   (Debian/Ubuntu: `sudo update-grub` + `sudo update-initramfs -u`;
   Fedora: save with `sudo grubby --info=ALL | tee ~/chell-grubby-before.txt`, restore only your own saved changes (e.g. re-add only a `nomodeset` the saved file had and you removed with `sudo grubby --update-kernel=ALL --args="nomodeset"`, or remove only a `pcie_aspm=force` you added with `sudo grubby --update-kernel=ALL --remove-args="pcie_aspm=force"`), verify with `sudo grubby --info=ALL | grep -E '^(kernel|args)='`, then `sudo dracut --regenerate-all --force`;
   openSUSE: `sudo grub2-mkconfig -o /boot/grub2/grub.cfg` + `sudo dracut --regenerate-all --force`;
   Arch: `sudo grub-mkconfig -o /boot/grub/grub.cfg` + `sudo mkinitcpio -P`;
   NixOS: restore `boot.kernelParams` / `boot.extraModprobeConfig` in `configuration.nix` + `sudo nixos-rebuild switch`;
   systemd-boot: restore the entry `options` line + the distro initramfs rebuild), verify the active
   boot entry, and reboot only if regeneration and the rebuild both
   succeeded — until then a restored `nomodeset` or modprobe conf may
   not be active. After reboot verify `cat /proc/cmdline` and `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc`.**
   The fallback cleanup afterwards also removes
   `/usr/local/bin/chell-cdclk-fix.sh` and
   `/etc/systemd/system/chell-cdclk-fix.service` unconditionally, so it can
   delete a pre-existing copy that rollback had just restored, or one
   rollback left intact because no backup was recorded. Check the command
   output: `./setup.sh --uninstall` does not fail or report an error if the
   graphics step fails.
6. Restores the recorded backups and recorded systemd service states
   (`thermald`, `tlp`, `c640-battery-limit.service`, ...), and removes
   `plugdev` memberships the installer added (memberships that pre-existed
   are kept).

   Rollback restores only the manifest-recorded file backups; normally a
   reinstall keeps the earliest recorded backup, so rollback restores the
   pre-project version. **Exception:** before re-patching a changed file
   (e.g. audio UCM/PCM files after an `alsa-ucm-conf` or other package
   upgrade, or a package-/user-replaced file) the installer refreshes that
   backup, so rollback then restores the refreshed, newer package version.
   Rollback covers only the recorded targets and recorded service states
   when restoration succeeds — it is not an unconditional whole-system
   snapshot, and untracked side effects are not covered. For `plugdev`,
   uninstall removes membership only for the invoking/recorded user
   (`SUDO_USER`/`get_real_user`), only if the installer added it (a
   pre-existing membership is kept), and only if no other rule in
   `/etc/udev/rules.d/` still references `GROUP="plugdev"`.

Full uninstall also removes the logind drop-in, so reboot before expecting
the previous lid policy to be restored.

## Per-Module

Some files are shared between components (the power/graphics modprobe conf
and the audio/power `50-disable-suspend.conf`) and are recorded under one
component — the first installer to record a shared file owns its record (a
later non-force reinstall keeps the original record/backup) — so per-module
uninstall of the other component may leave the shared file in place; the
full-uninstall order handles them.

* **Audio only**:

  ```bash
  ./audio/install-audio.sh --uninstall
  ```

* **Keyboard only**:

  ```bash
  ./keyboard/install-keyboard.sh --uninstall
  ```

* **Power only** (logind settings, TLP settings, thermald
  service enablement):

    !!! warning
        After removing the power module, reboot before expecting the lid
        policy to change — do **not** run `systemctl restart systemd-logind`:
        with an active desktop session that logs everyone out (the session
        leader is lost during deserialization) and looks exactly like a
        system crash (observed on HP Chromebook 13 G1, 2026-08-18).

  ```bash
  ./power/install-power.sh --uninstall
  ```

* **EC only** (including the battery-limit service
  `c640-battery-limit.service` (default 90%; pass e.g. `85` for a 20–95
  value) and `c640-ec-sleep.sh`):

  ```bash
  ./ec/install-ec.sh --uninstall
  ```

* **Graphics only** (**see the graphics limitation in the one-click list
  above**; after rollback, run one final successful bootloader
  regeneration and initramfs rebuild per Troubleshooting §9, and
  reboot only if both succeeded; the shared modprobe conf may remain if it is
  recorded under power, and if power later removes/restores it, run the
  regeneration and rebuild again after that and reboot only if both
  succeeded; Fedora BLS/`grubby`
  edits are not in the manifest — restore only your own saved changes
  per §9):

  ```bash
  ./scripts/fix-graphics.sh --uninstall
  ```

## keyd Rollback (optional F1-F10 layer)

The keyboard installer and `setup.sh --uninstall` only handle the `hwdb` file;
the optional `keyd` config is managed separately. If you followed
[keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md),
use the snapshot path it printed (`/etc/keyd.bak.XXXXXXXX`) and the service
state you recorded before installing. Run the blocks below in a subshell or a
dedicated root shell: an `exit 1` closes the shell it runs in.

```bash
snap=/etc/keyd.bak.XXXXXXXX   # snapshot printed during install
[ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap" >&2; exit 1; }

# Recover the changed-file list persisted at staging time: the array itself
# does not survive a fresh shell or reboot.
if sudo test -e "$snap/changed.list"; then
  mapfile -t changed < <(sudo cat "$snap/changed.list")
else
  echo "WARNING: $snap/changed.list is missing: files you changed may NOT be restored" >&2
fi
files=(/etc/keyd/chell.conf ${changed[@]+"${changed[@]}"})
for f in "${files[@]}"; do
  case "$f" in
    /etc/keyd/*)
      rel=${f#/etc/keyd/}
      if sudo test -e "$snap/$rel"; then
        sudo cp -a "$snap/$rel" "$f"
      else
        sudo rm -f "$f"   # did not exist before -> remove
      fi
      ;;
    *)
      echo "SKIP $f: outside the snapshot; restore it from your own backup" >&2
      ;;
  esac
done
for f in "${files[@]}"; do
  sudo rm -f "$f.staged"   # staged copies were never active
done

# Restore the prior service state (all four cases)
: "${was_enabled:?record the prior state}"   # from `systemctl is-enabled keyd`
: "${was_active:?record the prior state}"    # from `systemctl is-active keyd`
case "${was_enabled}-${was_active}" in
  enabled-active)    sudo systemctl enable keyd && sudo systemctl restart keyd ;;
  enabled-inactive)  sudo systemctl enable keyd && sudo systemctl stop keyd ;;
  disabled-active)   sudo systemctl disable keyd && sudo systemctl restart keyd ;;
  disabled-inactive) sudo systemctl stop keyd && sudo systemctl disable keyd ;;
  *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2 ;;
esac
```

Do not delete an older snapshot. `sudo rsync -a --delete --exclude='/.complete' --exclude='/changed.list' "${snap:?set snapshot path}/" /etc/keyd/`
is a last resort only: it deletes files created after the snapshot, so review
it first (it is not required).

Without a usable snapshot the rollback cannot restore anything: do **not**
delete live files as part of a rollback. Manually removing
`/etc/keyd/chell.conf` (only if you created it) is cleanup outside the
rollback guarantee; otherwise restore from your own backup and re-create the
edited `[ids]` lines by hand. Files outside `/etc/keyd` are never in the
snapshot (the `SKIP` branch): restore them from your own backup.

If a bad config makes typing unusable, keyd's panic sequence (hold
`Backspace` + `Escape` + `Enter`) is an **emergency stop only**: it does not
restore files, and while the service stays enabled the bad config returns on
the next start or boot. Keep a root shell or a second TTY open. X11 users may
need to reapply `setxkbmap` after restarting keyd.

## Battery-Limit Service Note

`./ec/install-ec.sh --enable-battery-limit` installs and enables
`c640-battery-limit.service`, holding the charge limit at the chosen value
(default 90%; pass e.g. `85` for 85%) to extend battery life. It is removed
by `./ec/install-ec.sh --uninstall` or `./setup.sh --uninstall`.

!!! note
    **State after uninstall**: when `/usr/local/bin/c640-ec-control` is still
    present, uninstall runs `battery-full` (standard 100% full charging) and
    `fan-auto` (automatic fan control) on a best-effort basis — `fan-auto`
    additionally requires `ectool`. Verify afterwards with
    `./scripts/c640-ec-control.sh status` (the installed copy may have been
    removed). The `plugdev` group itself is not removed
    (other components or distro packages may still need it) — only the
    invoking/recorded user's membership is removed, and only if the installer
    added it (a pre-existing membership is kept) and no other rule in
    `/etc/udev/rules.d/` still references `GROUP="plugdev"`. `/dev/cros_ec`
    keeps its `0660` permissions until the device is replugged or the system
    reboots.
