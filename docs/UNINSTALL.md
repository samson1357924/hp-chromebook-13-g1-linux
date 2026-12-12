<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

# 🔄 Uninstallation & Rollback Guide (chell)

All files installed via `setup.sh` are backed up to `/var/backups/cros-enablement/`
(by default) with manifest.

## One-Click Full Uninstall

```bash
./setup.sh --uninstall
```

Removes:
1. Keyboard `hwdb` `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb`
2. Audio AVS configs (`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`, `50-disable-suspend.conf` and `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlinks; PCM index fixes are rolled back via manifest)
3. Power/EC tweaks, `c640-battery-limit`-style daemon
4. Graphics fix (GRUB `nomodeset` removal is rolled back, the CDCLK fix service/script are removed, and the shared modprobe file is kept while power still owns it — see below; in the full sequence power uninstalls before graphics, so graphics is then the last owner and restores/removes it)
5. Restores the recorded backups (see the force-refresh baseline note below;
   records whose backup is missing fail loudly and are kept)

## Per-Module

* **Keyboard only**: `./keyboard/install-keyboard.sh --uninstall`
* **Audio only**: `./audio/install-audio.sh --uninstall`
* **Power/EC only**: `./power/install-power.sh --uninstall` / `./ec/install-ec.sh --uninstall`
* **Graphics only**: `./scripts/fix-graphics.sh --uninstall`

## Shared files, upgrades, and downgrades

Two files are deployed by more than one module and are reference-counted
via the manifest `components` list in
`/var/lib/cros-enablement/install-manifest.json`:

* `/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf` — owned by **audio** and **power**
* `/etc/modprobe.d/99-hp-chell-power.conf` — owned by **power** and **graphics**

Uninstalling a single module that is not the last owner leaves the shared
file in place and logs `[KEPT SHARED FILE]`; only the last owner's
uninstall restores the recorded backup (or removes the file if it did not
exist before install). This is order-independent, and a full
`./setup.sh --uninstall` restores/removes each shared file exactly once.
To see every owner, check the `components` field of the target record in
the manifest file above — `scripts/backup-restore.sh --list` prints only
the legacy first `component`, not all owners.

The baseline restored by the last owner is normally the first-install
backup, but a force-refresh rebaseline replaces it (for example when a
package upgrade reverted a file and the installer refreshed its backup,
as the audio installer does for UCM files), so rollback then restores the
refreshed baseline instead of the first-install original.

**Upgrading from a pre-shared-ownership install**: legacy manifest
records list a single owner even when both modules deployed the file.
Before any single-module uninstall, re-run each previously installed
shared-deploying module installer for real (not `--dry-run`):
`./setup.sh --audio`, `./setup.sh --power`, and `./setup.sh --graphics`
(equivalently `./scripts/fix-graphics.sh`), as applicable. Re-running for
real registers every owner without changing the baseline backup;
`--dry-run` registers nothing. The new rollback also lazily materializes
a co-owner from other manifest evidence of the counterpart module (its
other records/services/groups) and logs `[MATERIALIZED CO-OWNER]` —
still re-run the counterpart installer afterwards to confirm ownership.
A full uninstall needs no reconciliation.

**Downgrading**: run the full `./setup.sh --uninstall` with the new code
before downgrading to an older checkout. Old code reads only the first
owner (`component`): only a single-module uninstall by that
first/legacy-recorded owner destructively removes/restores a shared file
still owned by other modules — a non-first owner's uninstall is a no-op
for that record under the old matching — and old `manifest_add_entry`
replaces rather than merges any record it writes (e.g. on
force-refresh/direct-add paths), losing co-owners and baselines there;
ordinary non-force reruns under the old aware early-return preserve the
record. If you have already downgraded with modules still installed,
return to the new code and run the full uninstall there; from old code,
only a full (`all`) uninstall is a safe end state.

`scripts/backup-restore.sh` is the manifest rollback tool:
`./scripts/backup-restore.sh --list` lists records and backups, and
`./scripts/backup-restore.sh --rollback [COMP]` rolls back one component
(`all` if omitted). As noted above, its `--list` output shows only the
legacy first `component`; check the manifest `components` field for all
owners of a shared file.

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
  (otherwise a `~/.config` fallback with a warning); uninstall restores by
  the record's owner. If the backup or manifest record fails, the legacy
  file is left in place instead of being removed.
* **ALSA mixer state**: install snapshots `/var/lib/alsa/asound.state` before
  it changes any mixer state. If the file did not exist before install, the
  record notes that, and uninstall removes the file that `alsactl` created.
* **Default sink pin**: before pinning the SSM4567 sink as the default,
  install captures the previous `wpctl` default sink (id, node name and
  friendly description) in a sidecar file under the backup directory. If the
  previous default cannot be captured (for example, no active PipeWire
  session at install), the SSM4567 pin is skipped and uninstall will not
  change the default sink on account of that run (an earlier captured
  default may still be restored).

Uninstall restores, for the records tracked in the manifest:

* the system WirePlumber/UCM configs (files co-owned with other components,
  e.g. `50-disable-suspend.conf` shared with power, are only released by
  this uninstall and left in place);
* the invoking (real) user's removed legacy WirePlumber overrides listed
  above (restored by the record's owner; see the legacy-overrides limit
  below);
* the pre-install `/var/lib/alsa/asound.state` snapshot (or removal of the
  `alsactl`-created file if none existed before install); and
* the previous `wpctl` default sink, when it was captured and can still be
  resolved by name (node name first, then friendly description; legacy
  name-less sidecars fall back to the stored id, unverified).

Limits and best-effort steps:

* **Legacy overrides (install-time migration scope)**: only the invoking
  user's home is migrated at install; uninstall restores tracked legacy
  records by their recorded owner (whoever runs it); untracked files of
  other users are not touched — remove them manually if needed. (When no
  non-root real user is detected, legacy cleanup is skipped entirely.)
* **Live ALSA reload is best-effort**: uninstall reapplies the restored
  `asound.state` with `alsactl restore` only when the file existed before
  install. If that fails, the restored file applies at next boot/login; if the
  file did not exist before install, the live mixer state is unchanged until
  reboot.
* **Live `wpctl` restore needs an active session**: if the previous default
  sink no longer exists at uninstall, the current default is left unchanged
  (the stored session-scoped id is not reused for a named sink). The sidecar
  is kept for retry: log in and re-run `./audio/install-audio.sh --uninstall`
  to restore the previous default. If the manifest rollback itself fails, the
  ALSA/`wpctl` restores are deferred until a re-run succeeds.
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
