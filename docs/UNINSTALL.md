<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

# 🔄 Uninstallation & Rollback Guide (chell)

`bash setup.sh --uninstall` removes the components this project installed.
Files changed by the installers are backed up to
`/var/backups/cros-enablement/` with a manifest (`install-manifest.json` in
`/var/lib/cros-enablement/`). Rollback restores the recorded file backups
and recorded systemd service states on a best-effort basis (see the
qualified notes below); it is not a whole-system snapshot. Service-state
records are consumed even if `systemctl` fails, so verify a service manually
if it did not come back.

Before uninstalling, inspect what is recorded:

```bash
bash ./scripts/backup-restore.sh --list
```

Run uninstall as your normal user (the scripts use `sudo` internally) or
with `sudo bash setup.sh --uninstall` from the same account you installed
from. The scripts resolve the invoking user via `get_real_user()`, which
prefers `SUDO_USER` but ignores it when it is `root`, so `sudo -i` from
your account still counts as you. In a **root** shell with `SUDO_USER`
unset (e.g. `su -` or console root), the invoking user is `root`: the
user-session block still runs (as `root`) instead of being skipped, and
`plugdev` removal is skipped for `root` (membership is kept).

## One-Click Full Uninstall

```bash
bash setup.sh --uninstall
```

Removes: (list order is not execution order)

1. Audio AVS configs (`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`, `50-disable-suspend.conf` and `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlinks; PCM index fixes are rolled back via manifest)
2. Keyboard `hwdb` `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` (after
   rollback, `systemd-hwdb update` and a udev trigger regenerate the hwdb
   database)
3. Power tuning (logind settings)
4. EC utilities, the battery-limit service (configured limit, default 90%,
   valid 20-95) and the `c640-ec-sleep.sh` sleep/resume hook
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
   (Debian/Ubuntu: `sudo update-grub` + `sudo update-initramfs -u -k all`;
   Fedora: read the baseline with `sudo less /var/backups/chell/grubby-before.txt` and the per-kernel records under `/var/backups/chell/grubby-before.d/` (never re-save over either), restore only the exact entries/tokens that differ per entry (see the restore details after this list), then `sudo dracut --regenerate-all --force`;
   openSUSE: `sudo grub2-mkconfig -o /boot/grub2/grub.cfg` + `sudo dracut --regenerate-all --force`;
   Arch: `sudo grub-mkconfig -o /boot/grub/grub.cfg` + `sudo mkinitcpio -P`;
   NixOS: restore `boot.kernelParams` / `boot.extraModprobeConfig` in `configuration.nix` + `sudo nixos-rebuild switch`;
   systemd-boot: restore only the selected entry from `/var/backups/chell/systemd-boot/` (UKIs: `bootctl`/native tooling; no backup: no fabricated restore) + the distro initramfs rebuild), verify the active
   boot entry, and reboot only if regeneration and the rebuild both
   succeeded — until then a restored `nomodeset` or modprobe conf may
   not be active. After reboot verify `cat /proc/cmdline` and `cat /sys/module/i915/parameters/enable_psr /sys/module/i915/parameters/enable_fbc /sys/module/i915/parameters/enable_dc`.**
   The fallback cleanup afterwards also removes
   `/usr/local/bin/chell-cdclk-fix.sh` and
   `/etc/systemd/system/chell-cdclk-fix.service` unconditionally, so it can
   delete a pre-existing copy that rollback had just restored, or one
   rollback left intact because no backup was recorded. Check the command
   output: `bash setup.sh --uninstall` does not fail or report an error if the
   graphics step fails.
6. Restores the recorded backups and recorded systemd service states
   (`thermald`, `tlp`, `c640-battery-limit.service`, ...) on a best-effort
   basis (records are consumed even if `systemctl` fails, so verify a
   service manually if it did not come back), and removes
   `plugdev` memberships the installer added (memberships that pre-existed
   are kept).

   Rollback restores only the manifest-recorded file backups; normally a
   reinstall keeps the earliest recorded backup, so rollback restores the
   pre-project version. **Exception:** before re-patching a changed file
   (e.g. audio UCM/PCM files after an `alsa-ucm-conf` or other package
   upgrade, or a package-/user-replaced file) the installer refreshes that
   backup, so rollback then restores the refreshed, newer package version.
   Rollback covers only the recorded targets and recorded service states;
   service-state restoration is best effort: records are consumed even if
   `systemctl` fails, so verify a service manually if it did not come back.
   It is not an unconditional whole-system snapshot, and untracked side
   effects are not covered. For `plugdev`,
   uninstall removes membership only for the invoking user
   (`get_real_user`, preferring `SUDO_USER`), and only if that user is the
   one recorded at install and the installer added the membership (a
   pre-existing membership is kept); it also requires that no other rule in
   `/etc/udev/rules.d/` still references `GROUP="plugdev"`.

Fedora BLS/`grubby` restore (only entries/tokens that differ from the
baseline saved once by QUICKSTART/§9, or from a per-kernel record for a
kernel installed later; the baseline is never overwritten once non-empty):

```bash
sudo less /var/backups/chell/grubby-before.txt
# refresh the current snapshot; stop if it is empty (never diff stale data):
sudo rm -f /var/backups/chell/grubby-current.txt
if sudo test -s /var/backups/chell/grubby-before.txt &&
  sudo sh -c 'grubby --info=ALL > /var/backups/chell/grubby-current.txt.tmp &&
  [ -s /var/backups/chell/grubby-current.txt.tmp ] &&
  mv /var/backups/chell/grubby-current.txt.tmp /var/backups/chell/grubby-current.txt'; then
  sudo diff -u /var/backups/chell/grubby-before.txt /var/backups/chell/grubby-current.txt
  # kernels installed after the baseline: their pre-change records
  # (the directory is mode 700: expand the glob as root inside sudo, not in your shell)
  sudo sh -c 'set -- /var/backups/chell/grubby-before.d/*.txt
    [ -e "$1" ] || { echo "no per-kernel records under /var/backups/chell/grubby-before.d/"; exit 0; }
    grep -H -E "^(kernel|args)=" -- "$@"'
  # per entry, restore only the exact tokens that differ (never use
  # --update-kernel=ALL to restore: it rewrites every entry):
  sudo grubby --info=ALL | grep -E '^(kernel|args)='
  kernel="/boot/vmlinuz-<version>"   # exact kernel= path of that entry
  token="<token>"                   # exact argument to restore or remove
  # Fail closed while a placeholder remains (replace both first):
  case "$kernel" in *'<version>'*) echo "STOP: replace <version> first." >&2; false;; esac &&
  { [ "$token" != '<token>' ] || { echo "STOP: replace <token> first." >&2; false; }; } &&
  # Restore a token (choose ONE of the two commands, comment out the other):
  sudo grubby --update-kernel="$kernel" --args="$token" &&
    sudo grubby --info="$kernel" | grep -E '^(kernel|args)=' &&
    sudo grubby --info="$kernel" | grep -E '^args=' | grep -qw -- "$token" &&
    sudo dracut --regenerate-all --force
  # To remove a token instead:
  # sudo grubby --update-kernel="$kernel" --remove-args="$token" &&
  #   info="$(sudo grubby --info="$kernel")" &&
  #   printf '%s\n' "$info" | grep -Fx "kernel=\"$kernel\"" &&
  #   args_line="$(printf '%s\n' "$info" | grep -E '^args=')" &&
  #   printf '%s\n' "$args_line" &&
  #   ! printf '%s\n' "$args_line" | grep -qw -- "$token" &&
  #   sudo dracut --regenerate-all --force
else
  echo "STOP: baseline missing/empty or snapshot failed - no boot-config changes." >&2
  false
fi
```

The block stops if the baseline is missing or empty, or if
`/var/backups/chell/grubby-current.txt` is missing or empty.
Entries that are not in the baseline (e.g. a kernel installed later):
check `/var/backups/chell/grubby-before.d/vmlinuz-<version>.txt` first -
the repair saves a verified pre-edit record there before first editing
such a kernel and never overwrites it. If a record exists, restore from it
per entry with the exact kernel path; if not, do not guess - compare with
the distro defaults or your own record and edit only what you can justify.
If `/var/backups/chell/grubby-before.txt` itself is missing, nothing was
recorded: do not guess the old arguments; reconstruct them from your own
record or the distro defaults, regenerate, and verify with
`cat /proc/cmdline`.

The documented repair changes one explicit entry only, so it does not
rewrite the shared default command line. If you used
`--update-kernel=ALL` yourself, also compare `/etc/kernel/cmdline`
(Fedora/BLS) and `GRUB_CMDLINE_LINUX` in `/etc/default/grub`
(Debian/GRUB) with your own pre-change record, and restore them if they
changed (the repair procedure leaves a `/etc/default/grub.bak.*` backup);
regenerate the bootloader and initramfs afterwards.

systemd-boot restore (selected entry only; the backup
directory is created by the Troubleshooting §9 procedure):

```bash
entries="$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null || echo /boot)/loader/entries"
entry="$entries/ENTRY_ID"   # same entry you changed
backup="/var/backups/chell/systemd-boot/$(basename "$entry")"   # read-only: never edit it
token="nomodeset"   # the only token this undo touches
op=remove           # this restore only undoes the repair's removal
if ! sudo test -r "$backup" || ! sudo test -r "$entry"; then
  echo "STOP: cannot read $backup or $entry - nothing restored." >&2
  false
elif [ "$(sudo grep -c '^options ' "$backup" || true)" -ne 1 ] ||
     [ "$(sudo grep -c '^options ' "$entry" || true)" -ne 1 ]; then
  echo "STOP: $backup or $entry does not have exactly one options line - fix it by hand." >&2
  false
else
  struct_raw="$(sudo diff -u "$backup" "$entry")"
  struct_rc=$?
  struct_diff="$(printf '%s\n' "$struct_raw" | grep -E '^[+-]' | grep -vE '^(---|\+\+\+|[+-]options )' || true)"
  if [ "$struct_rc" -gt 1 ]; then
    echo "STOP: could not read or diff $backup and $entry - fix it by hand." >&2
    false
  elif [ -n "$struct_diff" ]; then
    echo "STOP: $entry differs from the backup by more than the options line." >&2
    echo "Inspect with: sudo diff -u \"$backup\" \"$entry\"; fix the entry by hand." >&2
    false
  else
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
      sudo sed -i '/^options /s/$/ '"$token"'/' "$entry"
    elif [ "$d" = "+$token" ] && [ "$op" = add ]; then
      sudo sed -i -E '/^options /{s/(^| )'"$token"'( |$)/\1/; s/ +$//}' "$entry"
    elif [ -z "$d" ]; then
      echo "Nothing to undo for $token."
    else
      echo "STOP: entry changed since the backup - reconcile by hand:" >&2
      printf '%s\n' "$d" >&2
      false
    fi &&
      sudo grep -H '^options' "$entry" &&
      sudo bootctl list
  fi
fi
```

Backups are write-once, so never copy a whole entry back: after a kernel
update the backup may be stale and would revert `kernel=`/`initrd=`, not
just `options`. The block above stops unless the only structural difference
is the `options` line, undoes only `nomodeset` (the one token it changed),
and never writes the backup line back or edits the backup, so later
additions such as `resume=` are preserved. If it prints `STOP`, diff the
two files, fix the entry by hand, and only then continue.

In the block, `ENTRY_ID` is the full entry file name shown by
`bootctl list` (e.g. `arch.conf`), including its extension.

The command prefers `bootctl --print-boot-path` (XBOOTLDR-aware), then
falls back to `bootctl --print-esp-path`, then to `/boot`; if `bootctl`
cannot report either and your ESP is mounted at `/efi` or `/boot/efi`,
substitute that path instead.

For UKIs (Type #2 entries) the command line is built into the `.efi`
image: do not edit the entry or the UKI by hand; change
`/etc/kernel/cmdline` (or your ukify/`kernel-install` config) and
regenerate with `kernel-install`/your distro's tooling, verifying with
`bootctl`. If no saved copy of that entry exists in
`/var/backups/chell/systemd-boot/`, do not fabricate a restore: reconstruct
the options from your own record or the distro defaults, regenerate, and
verify with `sudo bootctl list` and `cat /proc/cmdline`.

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
  bash ./audio/install-audio.sh --uninstall
  ```

* **Keyboard only**:

  ```bash
  bash ./keyboard/install-keyboard.sh --uninstall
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
  bash ./power/install-power.sh --uninstall
  ```

  After rollback, run one final successful bootloader regeneration and
  initramfs rebuild per the canonical §9 note in the
  [Troubleshooting & Pitfall Guide](TROUBLESHOOTING.md) (e.g.
  Debian/Ubuntu: `sudo update-grub` + `sudo update-initramfs -u -k all`;
  Fedora: `sudo dracut --regenerate-all --force`; Arch:
  `sudo grub-mkconfig -o /boot/grub/grub.cfg && sudo mkinitcpio -P`),
  verify the active boot entry, and reboot only if regeneration and the
  rebuild both succeeded. Rollback restores only the recorded files: do
  not re-run the install-time kernel-argument changes.

* **EC only** (including the battery-limit service
  `c640-battery-limit.service` (configured limit, default 90%, valid 20-95)
  and `c640-ec-sleep.sh`):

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
  bash ./scripts/fix-graphics.sh --uninstall
  ```

## keyd Rollback (optional F1-F10 layer)

The keyboard installer and `bash setup.sh --uninstall` only handle the `hwdb` file;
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
  *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2; false ;;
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
by `./ec/install-ec.sh --uninstall` or `bash setup.sh --uninstall`.

!!! note
    <!-- markdownlint-disable MD046 -->
    **State after uninstall**: even a tools-only install includes the EC
    control utility; it is independent of the optional battery-limit service.
    For installer-owned records, uninstall first tries to stop and disable the
    battery-limit service, then checks battery charging and automatic fan
    restoration using the installed
    `/usr/local/bin/c640-ec-control` and the fixed targets `battery-full` and
    `fan-auto`, before rolling back installed files and the prior service
    state. A repeated uninstall after a successful restore leaves the
    restored pre-existing service in place: the service is disabled only
    when a service/unit record makes it installer-owned in the manifest —
    a pending restoration alone never disables it — while hardware
    restoration runs only via a manifest-recorded utility or — for a
    still-pending battery/fan mode whose utility record was already
    consumed — via the checkout script (`./scripts/c640-ec-control.sh`,
    never a restored pre-install binary at the installed path), and is
    skipped while an untracked restored daemon is active.

    If disabling the managed service fails, uninstall checks whether the
    service stopped. If it is still running or its state is uncertain,
    uninstall keeps the files and pending battery and fan records. Run
    `sudo systemctl stop c640-battery-limit.service` and retry uninstall.
    A previously pending daemon reload may already have completed.
    If the service stopped, cleanup can continue. If uninstall cannot
    save an outstanding restoration request, it keeps the files and
    ownership records. Repair the manifest storage before retrying.
    <!-- markdownlint-enable MD046 -->

    Uninstall leaves untracked services and tools alone. To disable an
    untracked battery service yourself, run
    `sudo systemctl disable --now c640-battery-limit.service`. To restore
    the hardware modes, use `sudo ./scripts/c640-ec-control.sh battery-full`
    and `sudo ./scripts/c640-ec-control.sh fan-auto`.

    Stop-time restoration is best effort. Rollback restores the files,
    reloads systemd and reinstates the prior service policy. A previously
    active service can apply its own policy again. If still running, it is
    restarted so that it reads the restored files. Uninstall verifies a
    new invocation before dropping that record. Hardware or service
    restoration failures are reported as partial removal. If service restoration
    fails, its manifest record is retained for retry. If the utility is absent
    (for example, on a repeated uninstall) with no restoration pending,
    hardware restoration is skipped; failures recorded from an earlier
    attempt are retained and retried via the checkout script
    (`./scripts/c640-ec-control.sh`).
    New EC battery-service records distinguish runtime-only from persistent
    enablement; legacy boolean-only records cannot, so enabled is treated as
    persistent. Verify afterwards with
    `./scripts/c640-ec-control.sh status` (the installed copy may have been
    removed). After removal, retry only the mode reported as failed, using
    `sudo ./scripts/c640-ec-control.sh battery-full` and/or
    `sudo ./scripts/c640-ec-control.sh fan-auto`. If service disable failed,
    and rollback did not intentionally restore the service's prior state, run
    `sudo systemctl disable --now c640-battery-limit.service` even if it
    appears inactive, since it may still be enabled at boot. Verify it is
    stopped and not enabled with
    `sudo systemctl is-active c640-battery-limit.service` and
    `sudo systemctl is-enabled c640-battery-limit.service` before relying on
    or retrying `battery-full`. Do not override a deliberately restored prior
    service state or retry `battery-full` if the service was restored active;
    it may apply its own policy. `ectool` is optional for sysfs-only
    installations, but `fan-auto` needs it, so it can fail even when no fan
    override was installed. Before retrying `fan-auto`, make sure `ectool` is
    installed and available under `sudo`. The `plugdev` group itself is not
    removed (other components or distro packages may still need it) — only
    the membership of the user recorded at install (the invoking user) is
    removed, and only if the installer added it (a pre-existing membership is
    kept) and no other rule in `/etc/udev/rules.d/` still references
    `GROUP="plugdev"`. `/dev/cros_ec` keeps its `0660` permissions until the
    device is replugged or the system reboots.
