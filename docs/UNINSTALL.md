<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

# 🔄 Uninstallation & Rollback Guide (chell)

All files installed via `setup.sh` are backed up to `/var/backups/cros-enablement/` with manifest.

## One-Click Full Uninstall

```bash
./setup.sh --uninstall
```

Removes:
1. Keyboard `hwdb` `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb`
2. Audio AVS configs (`/etc/wireplumber/wireplumber.conf.d/50-avs-chell.conf`, `50-disable-suspend.conf` and `/usr/share/alsa/ucm2/conf.d/avs_*` fallback symlinks; PCM index fixes are rolled back via manifest)
3. Power/EC tweaks, `c640-battery-limit`-style daemon
4. Restores original backups

## Per-Module

* **Keyboard only**: `./keyboard/install-keyboard.sh --uninstall`
* **Audio only**: `./audio/install-audio.sh --uninstall`
* **Power/EC only**: `./power/install-power.sh --uninstall` / `./ec/install-ec.sh --uninstall`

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

# Restore chell.conf from the snapshot; append every file the procedure
# edited to the list (e.g. /etc/keyd/default.conf)
for f in /etc/keyd/chell.conf; do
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
      echo "SKIP $f: outside the snapshot; restore its .pre-* copy" >&2
      ;;
  esac
done
sudo rm -f /etc/keyd/chell.conf.staged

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

Do not delete an older snapshot. `sudo rsync -a --delete --exclude='/.complete' "${snap:?set snapshot path}/" /etc/keyd/`
is a last resort only: it deletes files created after the snapshot, so review
it first (it is not required).

Without a snapshot, do **not** delete anything: remove `/etc/keyd/chell.conf`
only if you created it, and restore the manual copies from the migration
(`default.conf.pre-chell`, `chell.conf.pre-migration`) by hand.

If a bad config makes typing unusable, keyd's panic sequence (hold
`Backspace` + `Escape` + `Enter`) is an **emergency stop only**: it does not
restore files, and while the service stays enabled the bad config returns on
the next start or boot. Keep a root shell or a second TTY open. X11 users may
need to reapply `setxkbmap` after restarting keyd.
