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
[keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md), `/etc/keyd.bak` is the snapshot
taken before installation:

```bash
# Remove the Chell config
sudo rm -f /etc/keyd/chell.conf

# Restore default.conf only if this procedure moved it aside and it is
# still missing; if it was edited afterwards, merge instead of overwriting:
if [ -e /etc/keyd.bak/default.conf ] && [ ! -e /etc/keyd/default.conf ]; then
  sudo cp -a /etc/keyd.bak/default.conf /etc/keyd/default.conf
fi

# Apply the rollback
sudo systemctl restart keyd
# or stop and disable keyd entirely:
sudo systemctl disable --now keyd

# Optional exact-state alternative: this also deletes files created after
# the snapshot, so review it first.
# sudo rsync -a --delete /etc/keyd.bak/ /etc/keyd/
```

If no snapshot exists (e.g. keyd was installed by another procedure), remove
`/etc/keyd/chell.conf` and restart `keyd`; if you moved `default.conf` aside,
move it back with `sudo mv /etc/keyd/default.conf.bak /etc/keyd/default.conf`.

If a bad config makes typing unusable, keyd's panic sequence (hold
`Backspace` + `Escape` + `Enter`) is an **emergency stop only**: it does not
restore files, and while the service stays enabled the bad config returns on
the next start or boot. Keep a root shell or a second TTY open. X11 users may
need to reapply `setxkbmap` after restarting keyd.
