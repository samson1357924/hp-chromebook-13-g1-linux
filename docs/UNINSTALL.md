<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

# 🔄 Uninstallation & Rollback Guide (chell)

`bash setup.sh --uninstall` removes the components this project installed.
Files changed by the installers are backed up to
`/var/backups/cros-enablement/` with a manifest (`install-manifest.json` in
`/var/lib/cros-enablement/`). Rollback restores the recorded file backups
and recorded systemd service states (see the qualified notes below); it is
not a whole-system snapshot. Successful service-state records are consumed;
a failed `systemctl` action keeps that service record in the manifest for
retry and rollback exits nonzero, so verify a service manually if it did not
come back.

Before uninstalling, inspect what is recorded:

```bash
bash ./scripts/backup-restore.sh --list
```

`--list` prints the full `components` owner list when non-empty, alongside the
legacy `component`; records with `components` absent or `[]` remain listable and use the legacy
`component` as the sole owner. A list whose first owner differs from `component` is labeled
untrusted because the legacy field controls rollback attribution. A malformed
`components` value (not a list of non-empty strings) makes `--list` fail with
no partial listing. The `--list` output is a human-readable diagnostic, not a
machine-readable format; the manifest JSON is authoritative. See [Shared Files, Upgrades, and
Downgrades](#shared-files-upgrades-and-downgrades) for details.

Run uninstall as your normal user (the scripts use `sudo` internally) or
with `sudo bash setup.sh --uninstall` from the same account you installed
from. The scripts resolve the invoking user via `get_real_user()`, which
prefers `SUDO_USER` but ignores it when it is `root`, so `sudo -i` from
your account still counts as you. In a **root** shell with `SUDO_USER`
unset (e.g. `su -` or console root), the invoking user is `root`: the
user-session block still runs (as `root`) instead of being skipped, and
`plugdev` removal is skipped for `root` (membership is kept).

## Recovering a corrupt manifest or interrupted restore

If rollback reports a corrupt or unreadable manifest, stop other installs and
uninstalls. Preserve a copy of `/var/lib/cros-enablement/install-manifest.json`
and the backup tree before investigating. Restore a known-good manifest or
repair it using verified records, then retry the uninstall. Valid JSON alone
is not proof that the records or ownership are correct. Deleting the manifest
forfeits automatic rollback coverage for its recorded files and services. It
does not restore them. Backups remain under
`/var/backups/cros-enablement/<timestamp><target>` by default. Inspect and verify them for manual recovery. If custom paths were used, use the manifest
and backup directories configured at installation.

When a system restore replaces an existing entry and either the backup or the
existing entry is a directory, it requires Linux `renameat2` with
`RENAME_EXCHANGE` support in the C library, kernel, and target filesystem. If
exchange is unavailable or fails, rollback reports an error and retains the
manifest record for retry. Inspect the destination and restore manually if
necessary. One combination is deliberately not exchanged: a directory
backup over an existing non-directory entry (a regular file, symlink, or
other non-directory entry) is reported as a conflict, the entry is left
untouched and the record is kept. Remove the conflicting entry and re-run
the uninstall to restore the directory; exchanging instead would delete
the displaced entry and consume the record that the retry depends on.

An interrupted system restore can leave `.rollback-*` directories in the
restored target's parent. On retry, rollback removes only safely identifiable,
private, inactive marked builds for that target, and only when the parent is
owned by the restoring user and is not group- or world-writable. It deliberately retains
unmarked or ambiguous stages, whether the interruption occurred before or
after the exchange: one may contain displaced data. Stop concurrent operations
and inspect their contents before moving or removing them. Never sweep all
matching names blindly.

## One-Click Full Uninstall

```bash
bash setup.sh --uninstall
```

Removes: (list order is not execution order)

1. Audio AVS configs (`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`, `50-disable-suspend.conf` and `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlinks; PCM index fixes are rolled back via manifest, as is the SSM4567 BootSequence `255` -> `191` patch in the top-level `/usr/share/alsa/ucm2/Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf`). See [Audio Rollback](#audio-rollback) for mixer state, legacy overrides and configured defaults.
2. Keyboard `hwdb` `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` (after
   rollback, `systemd-hwdb update` and a udev trigger regenerate the hwdb
   database)
3. Power tuning (logind settings)
4. EC utilities, the battery-limit service (configured limit, default 90%,
   valid 20-95) and the `c640-ec-sleep.sh` sleep/resume hook
5. Graphics fix (nomodeset removal): rolls back the manifest-recorded
   graphics files (including a recorded `/etc/default/grub`), restores the
   recorded systemd state of `chell-cdclk-fix.service`, and restores or
   removes the shared modprobe conf only when graphics is its last owner (the
   full sequence uninstalls power before graphics, so graphics is last).
   **Limitation: graphics uninstall restores/removes only the
   manifest-recorded files; power uninstall likewise rolls
   back only recorded files (including the shared modprobe conf while power
   owns a share); neither regenerates the bootloader configuration or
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
   Tracked `/usr/local/bin/chell-cdclk-fix.sh` and
   `/etc/systemd/system/chell-cdclk-fix.service` files are restored/removed
   by rollback. An older manifest with a confirmed single-owner
   installer-created unit file (`was_existing: false`) but no matching
   service-state record triggers checked disable/stop of
   `chell-cdclk-fix.service` before rollback removes the files; if teardown
   fails, or the manifest/service state is malformed,
   duplicated, unreadable, or ambiguous, the files, records, and pending
   marker are retained and uninstall exits nonzero. Pre-existing recorded
   unit files are restored from backup without directly changing unit state,
   and an untracked leftover in a present install manifest is kept (it may
   be a restored original). Only a genuine legacy leftover (no manifest,
   untracked, not protected by a pre-existing marker) also uses checked
   disable/stop before fallback removal; a teardown failure retains the
   files. Failures are reported: `bash setup.sh --uninstall` exits nonzero
   and logs `One or more components failed to uninstall; check log.` if the
   graphics step fails.
6. Restores the recorded backups and recorded systemd service states
   (`thermald`, `tlp`, `c640-battery-limit.service`, ...). Successful
   service-state records are consumed; a failed `systemctl` action keeps that
   service record in the manifest for retry and makes rollback exit nonzero
   (verify a service manually if it did not come back). It also removes
   `plugdev` memberships the installer added (memberships that pre-existed
   are kept).

   Rollback restores only the manifest-recorded file backups. A non-force
   reinstall keeps the recorded backup, so rollback restores the version
   recorded when that target was first tracked. **Exception:** before
   re-patching a changed file (e.g. audio UCM/PCM files — including the
   SSM4567 top-level BootSequence conf — or symlink targets
   after an `alsa-ucm-conf` or other package upgrade, or a package-/user-
   replaced file) the installer refreshes that backup (force-refresh), so
   rollback then restores the refreshed, newer package version rather than
   the first-install original. For the SSM4567 BootSequence conf, this
   also applies when an external update ships native-`191` content —
   including byte-identical upgrades detected via `bootsequence_pkg_id`
   manifest provenance — and you re-run `--install`. The per-file
   tri-state shipped-content check
   (`ssm4567_bootsequence_pkg_matches_shipped`: `dpkg md5sums`/`rpm -Vf`/
   `pacman -Qkk`) runs for both pre-provenance legacy manifest records
   lacking `bootsequence_pkg_id` and package version transitions
   (`rec_pkg != cur_pkg`), so a version-only bump or kept-old conffile
   will not overwrite the existing backup baseline; an `expected_fp`
   fingerprint guard aborts without refreshing or stamping provenance if
   the file changes between content verification and the baseline refresh
   or provenance stamp, and `force=1` clears `bootsequence_pkg_id`
   atomically. If shipped content mismatches or is indeterminate on
   `rec_pkg != cur_pkg`, is indeterminate on a pre-provenance record, or
   if current package ownership is unowned (`cur_pkg_rc=1`) or
   indeterminate (`cur_pkg_rc=2`) on either tracked or pre-provenance
   records, the installer logs distinct warnings, keeps the existing
   backup baseline and provenance unchanged, and advises **do NOT run
   `--uninstall` directly** until you verify file origin / package
   integrity or reinstall `alsa-ucm-conf` (pre-provenance `cur_pkg_rc=0`
   with `ship_rc=1` silently records `bootsequence_pkg_id = cur_pkg`).
   Manual/non-packaged byte-identical copies cannot be distinguished,
   running `--uninstall` without re-running `--install` first still
   restores the previously recorded baseline, and an unchanged
   installer-patched file at the same package version is a no-op keeping
   the original `255` backup; atomic replacement via `mv -fT` does not
   preserve xattrs, ACLs, or hardlinks. For a shared file, the last
   owner restores
   that recorded/refreshed baseline. Rollback covers only the recorded
   targets and recorded service states; successful service-state records are
   consumed, while a failed `systemctl` action keeps that service record for
   retry and makes rollback exit nonzero (verify a service manually if it did
   not come back). It is not an unconditional whole-system snapshot, and
   untracked side effects are not covered. For `plugdev`,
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

Some files are shared between components and are reference-counted through
the manifest `components` owner list: a non-last owner's single-module
uninstall leaves the shared file in place (`[KEPT SHARED FILE]`), and only
the last owner restores or removes it. See [Shared Files, Upgrades, and
Downgrades](#shared-files-upgrades-and-downgrades) for the shared files,
upgrades from legacy single-owner manifests, downgrades, and graphics
service/leftover behavior.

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
  reboot only if both succeeded; the shared modprobe conf is kept while
  power is still an owner and restored/removed only when graphics is the
  last owner — if power later removes/restores it, run the regeneration and
  rebuild again after that and reboot only if both succeeded; Fedora
  BLS/`grubby` edits are not in the manifest — restore only your own saved
  changes per §9; see [Graphics service state, leftovers, and failed
  installs](#graphics-service-state-leftovers-and-failed-installs) for
  recorded service-state restore, kept leftovers, and fail-fast retry):

  ```bash
  bash ./scripts/fix-graphics.sh --uninstall
  ```

## Shared Files, Upgrades, and Downgrades

Two files are deployed by more than one module and are reference-counted
through the manifest `components` owner list in
`/var/lib/cros-enablement/install-manifest.json`:

* `/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf` — owned by
  **audio** and **power**
* `/etc/modprobe.d/99-hp-chell-power.conf` — owned by **power** and
  **graphics**

Uninstalling one module when it is not the last owner leaves the shared file
in place and logs `[KEPT SHARED FILE]` (for example
`[KEPT SHARED FILE] <target>: still owned by <owners> after releasing
<component>; leaving file in place.`). Only the last owner's uninstall
restores the recorded backup, or removes the file when it did not exist
before install. This is order-independent, and the full
`bash ./setup.sh --uninstall` restores/removes each shared file exactly once
(its sequence runs power before graphics, so graphics is the last owner of
the modprobe conf). To see all owners, inspect the `components` list of the
target's record in the manifest file;
`bash ./scripts/backup-restore.sh --list` prints the full `components` owner
list when non-empty. A first-owner mismatch is labeled untrusted; malformed list
shape aborts the listing without partial output.

The baseline restored by the last owner is the record's recorded backup
(originally the first-install backup), but a force-refresh rebaseline
replaces the recorded baseline (the audio installer does this for UCM files
and replaced symlink targets after a package upgrade, for example) — so
rollback then restores the refreshed baseline, not necessarily the
first-install original.

`scripts/backup-restore.sh` is the lower-level manifest tool:
`bash ./scripts/backup-restore.sh --list` lists records and backups, and
`bash ./scripts/backup-restore.sh --rollback [COMP]` rolls back one component
(`all` when omitted). As noted above, `--list` shows the `components` owner list when non-empty;
records with `components` absent or `[]` remain listable with the legacy
`component` as the sole owner. A
first-owner mismatch is labeled untrusted, while malformed list shape aborts
with no partial listing.

**Duplicate or corrupt records are not auto-merged**: two valid records for
one target are corrupt state. Target lookup, validation, and writers refuse
duplicate records for a target; `bash ./scripts/backup-restore.sh --list`
still lists them rather than refusing them. When rollback selects the
duplicate target it keeps all duplicate copies, fails that rollback, and
persists a `_rollback_quarantine` marker on the selected copy or copies (a
single-component rollback marks only the copies selected for that component;
copies belonging to other components are untouched until their rollback;
drifted records are quarantined the same way). If a pre-shared-ownership
manifest contains duplicate
shared-file records, repair it by hand — back up the manifest, keep one
valid record with the intended `components` owners and baseline, remove the
duplicate, and only then remove `_rollback_quarantine` and `_canonical_key`
(as the rollback message instructs) — then retry; do not expect automatic
grouping or merging.

A non-empty `components` owner list must start with the legacy `component`
field; `components` absent or `[]` remains legacy-compatible. A record whose
first owner contradicts `component` is malformed/corrupt state: validation,
readers, writers, and the global service/group/remove preflights reject it
(`backup-restore.sh --list` labels it untrusted because the first owner differs from the legacy field),
rollback isolates it per record (attributed by its legacy `component` or
`all`, or kept untouched without failing an unrelated component's rollback),
and evidence extraction falls back to the legacy `component` rather than
trusting the contradictory list. Repair it manually by making
`components[0] == component` or removing the malformed list.

Dry-run rollback preview is read-only and mirrors the real per-record
partial-rollback policy: structural manifest corruption keeps the fatal
"fail without modifying any files" warning, while malformed per-record
fields (for example invalid `was_existing`, invalid `_canonical_key`, or a
created file with a backup path), malformed service entries, and groups are
reported per record with attribution/partial-rollback or neutral
untouched-group wording. Valid siblings may still be processed and persisted
in a real run; if the preview cannot determine an outcome it says so
explicitly instead of promising no changes, and the preview never mutates
anything.

### Upgrading from a pre-shared-ownership install

Manifests written before shared ownership list a single owner in `component`
and have no `components` list even when both modules deployed the shared
file. Before any single-module uninstall, re-run each previously installed
shared-deploying module installer for real (not `--dry-run`):

```bash
bash ./setup.sh --audio
bash ./setup.sh --power
bash ./scripts/fix-graphics.sh   # equivalently: bash ./setup.sh --graphics
```

Run only the modules you have installed; `--dry-run` registers nothing.
Re-running for real registers each shared-record co-owner in `components`
without changing that record's recorded baseline backup (shared-record
co-owner registration is non-force). However, an audio rerun can still
force-refresh the baseline of a changed UCM/PCM or symlink target — see the
force-refresh note in the One-Click Full Uninstall list above — so rollback
then restores that refreshed baseline, not the original. An
ownership-neutral rerun by the legacy-recorded owner alone keeps the record
in its legacy single-owner shape (it does not add `components`), so the
counterpart installer still has to be re-run and the lazy materialization
backstop remains available until then. Rollback of
a legacy shared record lazily materializes a co-owner from other manifest
evidence of the counterpart module (its other records, services, or groups)
and logs `[MATERIALIZED CO-OWNER]`; it still asks you to re-run the
counterpart installer to confirm ownership. A full `bash ./setup.sh --uninstall`
needs no reconciliation.

### Downgrading

Run the full `bash ./setup.sh --uninstall` with the new code before downgrading
to an older checkout. Old code reads only the first owner (`component`):
only a single-module uninstall by that legacy-recorded/first owner
destructively removes or restores a shared file still owned by other
modules — a non-first owner's uninstall is a no-op for that record under the
old matching — and the old `manifest_add_entry` replaces rather than merges
any record it writes (for example force-refresh or direct-add paths), losing
co-owners and baselines there, while ordinary non-force reruns under the old
aware early-return preserve the record. If you have already downgraded with
modules still installed, return to the new code and run the full uninstall
there; from old code, only a full (`all`) uninstall is a safe end state.

### Graphics service state, leftovers, and failed installs

Graphics uninstall rolls back manifest-recorded files (the GRUB `nomodeset`
edit, the shared modprobe conf, and the tracked CDCLK script/service) and
restores recorded systemd service states (`was_enabled`/`was_active`) through
the manifest services pass, including `chell-cdclk-fix.service`. No direct
teardown runs for tracked pre-existing originals, valid recorded baselines,
marker-protected restored originals/legacy leftovers, shared/other-owner
records, or unknown trackedness. Instead, checked disable/stop applies in
two cases: (1) an older manifest with a confirmed installer-created
single-owner unit file (`was_existing: false`) but no matching service record,
where separate `systemctl disable` and `systemctl stop` run before rollback
consumes the file records unless strict queries already confirm
disabled/absent and inactive/absent, and success requires those strict
queries to confirm disabled/absent and inactive/absent (failure, unknown state, or
malformed/duplicate/ambiguous service or record state retains files,
records, and the marker and exits nonzero); and (2) a genuine legacy leftover
(no manifest, untracked, not protected by a pre-existing marker), which uses
the same checked teardown before fallback removal and fails without deleting
files if teardown cannot be confirmed. A script or unit file that is
untracked while an install manifest exists is kept in place like a tracked
leftover (it may be a restored original), and repeated `--uninstall` runs are
idempotent. Pending-marker updates are written to a unique temporary file in
the same directory, mode 0644, and atomically renamed over the marker only
after a successful write; a failed or interrupted rewrite leaves the previous
marker intact, and a non-regular or symlink marker path is rejected before
rollback. A failed attempt retains the pending-uninstall marker
(`/var/lib/cros-enablement/graphics-uninstall-pending`) so a retry leaves
restored originals in place. If the manifest is missing, a non-empty marker
continues protecting these files across repeated uninstalls. Each retry exits
nonzero because the marker cannot prove that restoration finished. Recover
the manifest before retrying.

Both legacy teardown paths check the manager’s effective `UnitPath`, the
unit’s `FragmentPath`, and the standard systemd unit directories.
If a same-name unit exists there or the check fails, uninstall leaves the
unit and files untouched. Check the original service policy and recover its
recorded baseline before retrying. A failed stop or disable of a tracked
CDCLK service also keeps the unit and worker for retry. Graphics uninstall
returns an error if any file still has a graphics owner after rollback
(for example, a symlink outside the allowed scope) or if the final
`systemctl daemon-reload` fails. Correct the path or systemd error and
rerun `bash ./scripts/fix-graphics.sh --uninstall`. A shared file that now
belongs only to another component counts as successfully released.

`bash ./scripts/fix-graphics.sh` refuses to enable the
`chell-cdclk-fix.service` without a verified service-state baseline: it runs
`systemctl daemon-reload` after writing the unit, captures the unit's prior
state, and confirms a usable matching service-state record exists in the
install manifest before calling `systemctl enable`. Before writing either service file,
the installer checks new baselines for plain `enabled`, `disabled`, or confirmed
absence. It rejects other policies, including `enabled-runtime`, because
boolean records cannot restore them. Existing records remain unchanged. It fails fast when the
reload fails; when `manifest_add_service` fails — for example when the
manifest's global validation rejects an unrelated malformed `components`
record, a matching malformed or duplicate service record exists, a systemd
state query is unclassifiable, or the service-record write fails (it logs
`Could not record chell-cdclk-fix.service state in the install manifest ...`;
an unreadable manifest can abort earlier during manifest access with its own
error); when the post-capture check finds the matching record missing or
unusable; or when `systemctl enable` fails or cannot see the installed unit
(`Failed to enable chell-cdclk-fix.service ...`). `systemctl` stderr is
preserved for reload and enable failures. The script exits nonzero without
its success line. This is deliberate application policy, not a systemd-wide
transactional guarantee: the installer does not call `systemctl enable`
without a saved baseline so rollback can restore the prior state, but a
failed `systemctl enable` may have partially changed enablement; reruns keep
the first saved baseline and retry safely. Failures after the script/unit
files have been written (reload, service-state capture, record verification,
or enable) leave them tracked, so a plain rerun first is the normal recovery;
preflight failures before those writes do not. Fix the reported
manifest/unit/systemd error and rerun `bash ./scripts/fix-graphics.sh` (a
plain rerun re-enters the service step when the unit file, service-state
record, or enabled state is missing) or
`bash ./scripts/fix-graphics.sh --install-service`. Offline/chroot
environments vary: state queries or `daemon-reload` may be unavailable so
capture typically fails fast, while filesystem-based enablement may still
succeed depending on the environment; the installer aborts rather than
enabling without a captured baseline, so complete the service step on first
boot with working systemd and do not manually enable the unit before the
installer records its baseline. The #42 hardware gate still applies to
graphics install paths (not to `--uninstall` or runtime `--cycle-dpms*`
paths); overriding it requires the explicit `--allow-unverified` flag or
`CROS_ENABLEMENT_ALLOW_UNVERIFIED=1`.

## Audio Rollback

`./audio/install-audio.sh --uninstall` restores the audio changes tracked in
the install manifest, subject to the limits below. Audio user state that
install changes (and that uninstall therefore has to restore) is:

* **Legacy per-user WirePlumber overrides**: install backs up, then removes,
  the invoking (real) user's legacy overrides that shadow the system config
  (`50-avs-rules.conf` and `50-avs-chell.conf` under
  `wireplumber/wireplumber.conf.d/` in `~/.config`, or that user's
  `$XDG_CONFIG_HOME` equivalent when set). `$XDG_CONFIG_HOME` is honored
  only when queryable from the real user's session and inside their home
  directory. When the user's runtime directory is confirmed absent,
  installation proceeds offline and leaves per-user overrides untouched.
  Rerun `--install` after login to migrate them. The installer uses
  `~/.config` only when the session query confirms the variable is unset.
  A failed query or rejected path leaves per-user overrides untouched,
  warns and returns a nonzero exit status. Uninstall restores files by the record's owner. If the backup or manifest record fails, the legacy
  file is left in place instead of being removed. If the owner cannot
  read a security attribute needed to verify the backup, migration also
  leaves the original in place and reports incomplete recovery.
  User recovery supports regular files and symlinks. If a directory now
  occupies a file path, inspect its contents and move it aside before
  retrying. Recovery stages the file in a private directory under the
  verified parent and publishes it with a single rename. Install commits
  `removed=false` together with the baseline backup record, before the
  legacy file is removed, and marks it removed only after the removal
  is verified — so a crash or failed commit mid-transaction never loses
  track of the backup. At uninstall, such an unconfirmed removal is
  reconciled against the current file: a present file is preserved
  (including later edits), an absent file is restored from the recorded
  backup (or simply dropped when it never existed before install), and
  an absent file with no usable backup fails loudly with the record
  kept for manual recovery.
* **ALSA mixer state**: before install changes any mixer state, it captures
  BOTH the persisted baseline and the live controls. Existing baselines must be nonempty regular files. Inspect and move aside any empty file before installing. The persisted
  `/var/lib/alsa/asound.state` snapshot is required; if the file did not
  exist before install, the record notes that, and uninstall removes the
  file that `alsactl` created. The live controls are captured best-effort
  (`alsactl -f <live-snapshot> store`); if that capture fails for an
  install cycle, a live-capture-unavailable record is stored for that
  cycle and uninstall falls back to restoring only the persisted
  baseline — never controls captured after install already mutated
  them, and a later reinstall does not recapture them either. If
  neither a live snapshot nor a persisted baseline exists, uninstall
  warns that no original ALSA baseline is available to reapply and
  leaves the live mixer unchanged until reboot/login.
  Without a live snapshot, a verified empty file, symlink or directory
  from an older backup can only be restored on disk. Uninstall skips
  mixer replay, reports incomplete recovery and continues with other files.
* **Default sink pin**: before pinning the SSM4567 sink as the default,
  install captures the previous **configured** `wpctl` default policy —
  the persisted WirePlumber Audio/Sink selection, recorded before install
  changes anything, as state plus node name (or a successfully observed
  unset policy) — not the effective sink that automatic priority selection
  may have picked. If the configured default cannot be captured (for
  example, no active PipeWire session at install), the SSM4567 pin is
  skipped entirely and uninstall will not change the default sink on
  account of that run (an earlier captured default may still be restored).

Uninstall restores, for the records tracked in the manifest:

* the system WirePlumber/UCM configs (including the SSM4567 top-level
  `Hewlett_Packard-Chell-1.0.conf` BootSequence `255` -> `191` patch,
  restored from backup; files co-owned with other components,
  e.g. `50-disable-suspend.conf` shared with power, are only released by
  this uninstall and left in place);
* the invoking (real) user's legacy WirePlumber overrides listed above
  (restored by the record's owner when install actually removed them; if
  install could not remove one, uninstall preserves the current file
  instead of overwriting it with the recorded backup — see the
  legacy-overrides limit below);
* the pre-install ALSA state: the live mixer snapshot captured before
  install when it exists (preferred — unless this cycle's live capture
  was recorded unavailable, in which case the persisted baseline is
  used and any leftover live snapshot is never applied), otherwise the
  persisted `/var/lib/alsa/asound.state` baseline (or removal of the
  `alsactl`-created file if none existed before install and no live
  snapshot was captured); and
* the previous `wpctl` **configured** default policy, when it was
  captured: a configured sink is pinned again only if it resolves uniquely
  by node name, and a captured unset policy clears install's pin with
  `wpctl clear-default 0` — the Audio/Sink Settings index, never the
  bare form — regardless of whether the currently configured sink
  still exists. Before restoring it, uninstall restarts
  PipeWire/WirePlumber in each sidecar owner's session (see the
  `wpctl` limit below). For every recorded override owner, uninstall
  keeps an `audio-restart-<user>.pending` marker in the backup
  directory until that user's restart succeeds or the user's runtime
  directory is confirmed absent. A failed restart or an unresolvable
  owner leaves the marker and makes uninstall report incomplete recovery.
  A valid restart marker is an empty directory. If a file, symlink or
  nonempty directory occupies that path, have an administrator inspect it, move it aside
  and recreate the empty directory as root before retrying `--uninstall`.
  While the marker remains, uninstall defers that owner’s policy restore
  and retains their wpctl snapshot. Even after the marker clears, an
  offline owner with a saved wpctl policy needs to log in before recovery
  can finish. Uninstall reports incomplete recovery until then.
  Repair the user's session or account lookup and rerun `--uninstall`.
  Friendly descriptions are never used as
  identity. Legacy pre-upgrade sidecars restore by node name when they
  carry one; id-only legacy sidecars fail closed (the stored
  session-scoped id is never reused) and are kept for manual recovery
  (`wpctl set-default <live-node-id>` to pin a sink, or
  `wpctl clear-default 0` to clear the configured Audio/Sink default).

Limits and best-effort steps:

* **Legacy overrides (install-time migration scope)**: only the invoking
  user's home is migrated at install; uninstall restores tracked legacy
  records by their recorded owner (whoever runs it); untracked files of
  other users are not touched — remove them manually if needed. (When no
  non-root real user is detected, legacy cleanup is skipped entirely.) When
  install could not remove a legacy override (it changed during backup or
  removal failed), the record stays unconfirmed (`removed=false`, committed
  together with the baseline backup before any removal is attempted), and
  uninstall reconciles it against the current file: a present file is
  preserved instead of overwritten with the recorded backup, so later
  edits survive; an absent file is restored from the recorded backup
  (when it never existed before install, the record is simply dropped);
  an absent file with no usable backup fails nonzero with the record
  kept for manual recovery — restore your copy of the file, then re-run
  uninstall. If other components still co-own the record, this uninstall
  only releases its share and the last owner performs that reconciliation.
* **Live ALSA reload**: uninstall reapplies the pre-install state to the
  running cards with `alsactl -I -f <file> restore` (no-init-fallback: a
  failed reload never initializes the cards), preferring the live snapshot
  captured before install and otherwise the restored persisted file. Live
  capture is best-effort: if it failed at install, a
  live-capture-unavailable record is kept for that install cycle, only
  the persisted baseline is restored (a leftover live snapshot from
  after install is never applied, and a reinstall never recaptures the
  already-mutated live controls), and live controls that were never
  saved to that file and were not captured cannot be recovered. When
  the original live capture was unavailable and no persisted baseline
  exists either, uninstall warns explicitly that there is no original
  ALSA baseline to reapply (that warning means exactly that — what
  install discarded is unrecoverable) and leaves the live mixer
  unchanged until reboot/login. A failed reload is
  reported as a failure (not an init fallback) and stays pending via a
  pending-reapply marker; the restored persisted file (when one was
  restored) also applies at next boot/login. The marker is persisted
  before any rollback runs. The installer and uninstaller retry failed
  sync checks when reusing recovery files. These checks do not guarantee
  atomic recovery across power loss. After a storage error, verify the
  original against a trusted copy before retrying. If the marker cannot
  be written (for example the
  backup directory is not writable), uninstall aborts before rolling
  back anything, leaving the manifest records intact — fix the
  backup-directory permissions and re-run `--uninstall`. When the
  manifest is corrupt and ALSA ownership of `asound.state` cannot be
  proven from an attributable audio record or a captured live
  snapshot, no marker is written and the mixer is left untouched:
  repair the install manifest and re-run `--uninstall`; after the
  repair, nothing is reloaded from the current (post-install) state.
  If uninstall is deferred (a
  sibling record failed or a shared owner still holds the record), the
  marker is kept and re-running uninstall — after the sibling is fixed, or
  once the last owner rolls back — completes the reload. If the persisted
  file did not exist before install and no live snapshot was captured, the
  live mixer state is unchanged until reboot.
* **Live `wpctl` restore needs an active session**: the restored value is
  the pre-install **configured** default (persisted WirePlumber policy),
  not the effective sink automatic priority selection picked. Before
  restoring, uninstall restarts PipeWire/WirePlumber in the session of
  each user who owns a pending `wpctl` sidecar (sidecar owners with an
  invalid user name are skipped with a warning, and no other session is
  touched for them); when audio manifest records also roll back, the
  invoking user's session is restarted as well — once, if that user
  already owns a sidecar. Restarts happen in each owner's own session
  only, never in the invoking user's session on another user's behalf,
  and the restore waits briefly for each owner's session to answer
  before resolving. A configured
  sink is restored only when its node name resolves uniquely; if it no
  longer exists or is ambiguous, that step fails, the current default is
  left unchanged, and the snapshot is kept for retry/manual recovery (log
  in and re-run `./audio/install-audio.sh --uninstall`). If nothing was
  configured before install, uninstall clears install's pin with
  `wpctl clear-default 0` — the Audio/Sink Settings index, never the
  bare form — and the currently configured sink need not still exist;
  an unavailable session or unreadable Settings still fails closed with
  the snapshot kept. Legacy named
  sidecars restore by node name; legacy id-only sidecars fail closed with
  manual-recovery instructions — the stored session-scoped id is never
  reused, and friendly descriptions are never used as identity. If the
  manifest rollback itself fails, the ALSA/`wpctl` restores are deferred
  until a re-run succeeds. Configured `node.name` values may embed card
  indexes that change across sessions (observed `.7` vs `.22` on
  Chell-class hardware), so a configured sink can fail to resolve
  uniquely at uninstall even though it is unchanged — that restore then
  fails closed and keeps the snapshot (the unset clear-by-index path
  above is unaffected by card indexes).
* **Ownership (brief)**: restored files keep their original owner/group,
  including non-primary groups and intentional root ownership (entry
  modes themselves are preserved via the backup). Only administrators can write to
  the backup store and its staging directories. When running with sudo, the store and each parent must be root-owned and must deny group and other writes. A path under a regular user’s home fails this check. This protects directory
  entries from replacement. All new snapshots use root-owned
  timestamp directories with mode `0700`. This prevents the original user
  from editing the saved copy while `cp -a` preserves its owner, group and
  mode for restoration. The installer reads the backup as root and compares
  its digest with the live override as the session user before removal.
  Each new record stores its source
  ancestors' `uid`/`gid`/`mode` as metadata, and parent directories
  recreated during restore get that recorded owner, group, and mode;
  pre-existing parents are never touched. Legacy records written before
  this metadata existed fall back to the backup counterpart's owner for
  recreated parents (their modes are not restored).
* **Upgrading older snapshots.** Reinstall and rollback refuse exposed
  user-owned or writable originals and unsafe backup ancestors. Preparing
  the store cannot establish whether an existing copy was edited. Stop
  other writers, verify the snapshot against a trusted original and check
  that the store and dedicated timestamp directory are real, root-owned
  directories with no writable path components for other users. Protect
  that timestamp directory alone with `sudo chmod 0700 -- /path/to/timestamp`,
  then retry. Leave saved entries and their ownership intact. If the path
  or contents cannot be verified, recover the snapshot from trusted media.
* **Audio CLI access**. The invoking account needs read and search
  permissions on the backup directory and search access through its
  parents to discover recovery files. The CLI uses sudo to hold a private
  `.audio.lock` file (mode `0600`) during install and uninstall. The lock
  helper uses `sudo -n`, so authenticate with `sudo -v` in the same terminal
  first if your sudo policy requires a password. A root-owned
  directory with mode `0700` requires running the CLI as root or asking
  an administrator to grant the invoking account read and search access.
  Keep write access restricted to administrators. The CLI never widens
  existing permissions.
* **Scope failures are failures**: if an attributable user-scoped record's
  home has moved (or NSS scope no longer matches), uninstall of that
  component reports failure (nonzero), keeps the record, and does not
  claim success — fix the scope/NSS and re-run uninstall.
* **Backups**: recorded backups live under the backup directory
  (`/var/backups/cros-enablement` by default; override:
  `CROS_ENABLEMENT_BACKUP_DIR` — must match the value used at install, or
  recorded paths are rejected), and uninstall only restores from backups
  under that directory. If backups were moved or deleted, the affected
  records fail loudly and their manifest records are kept for manual
  recovery; uninstall does not silently succeed for them. Then either:
  (A) put the backup file back — find the target's record in
  `/var/lib/cros-enablement/install-manifest.json` and read its
  `backup_path`. If the record has a `backup_path`, first create its
  parent chain with `sudo mkdir -p "$(dirname "$backup_path")"`, then
  copy your copy back with `sudo cp -a <your-copy> "$backup_path"`
  (`cp -a` preserves symlinks/modes), and re-run uninstall. If no
  `backup_path` is recorded (legacy record), rollback falls back to
  the oldest `<backup-dir>/*<target>` glob match, so put the copy at
  `<backup-dir>/<timestamp><target>` (reusing a sibling backup's
  timestamp; create the parent chain first), or use option B.
  Re-running this component's uninstall on a shared record only
  releases your component; the last remaining owner restores (or
  removes) the file; or (B) restore the target file yourself from any
  copy, then edit `/var/lib/cros-enablement/install-manifest.json`:
  back up `install-manifest.json` before editing and validate the
  result with `python3 -m json.tool install-manifest.json > /dev/null`
  (corrupt JSON aborts rollback loudly with the manifest preserved).
  If the record lists multiple `components`, remove only your
  component from the `components` list and set `component` to the
  first remaining owner; remove the whole record only if you are the
  sole owner. Then re-run uninstall. Removing the record (or your
  component from it) without restoring the target abandons rollback
  for that file (the installed file stays).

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

Avoid editing `/etc/default/c640-battery-limit` while changing the limit.
The installer checks for concurrent edits before replacing this file, but an
edit in the small interval between that check and the replacement can be
overwritten. Check the file after the command if another editor was active.

!!! note
    EC uninstall restores tracked keyboard idle files and user service state.
    It leaves untracked keyboard files alone. If rollback
    skips an EC file outside the allowed paths, uninstall reports failure and
    keeps its record. Check the reported path and any symlinks before retrying
    `./ec/install-ec.sh --uninstall`.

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

### Recovering an interrupted keyboard idle installation

The opt-in service requires a username matching `^[a-z_][a-z0-9_-]*$` and a
home directory whose final name matches that username. Log in as the same
user and check that the user systemd manager is available.

A file marked `deploy_pending` has an unconfirmed deployment. Uninstall
keeps the record if the file existed before installation or a new target
still exists. Retrying uninstall alone cannot resolve this. Check the target
and original backup, save local edits, fix the reported error, then rerun
`./ec/install-ec.sh --enable-kbd-follow-idle` with the same options before
retrying `./ec/install-ec.sh --uninstall`.

For manual recovery, stop concurrent installers and copy the manifest and
backups first. Only remove `deploy_pending` from matching records after
verifying each deployed file against the installer version, confirming
any original backup is intact and checking the service belongs to that
user and unit. Preserve all baseline fields. If unsure, keep the markers.

Older untracked units are backed up as existing files. Uninstall may
restore an enabled `kbd-backlight-follow-idle.service` while removing
a newly installed helper. Check `systemctl --user cat kbd-backlight-follow-idle.service`
and its `ExecStart` path. If the helper is missing, restore it or run
`systemctl --user disable --now kbd-backlight-follow-idle.service`.
