<!-- markdownlint-disable MD013 -->

# Keyboard Top-Row Mapping (HP Chromebook 13 G1)

ChromeOS devices feature dedicated top-row action keys instead of traditional
F1-F12 keys. Under standard Linux, these keys can be mapped either at the
kernel/hardware level using `systemd-hwdb` or at the input daemon level using
`keyd`. The default `systemd-hwdb` mapping emits ChromeOS/media actions only —
it does not emit F1-F10 by itself; those come from the optional `keyd` config.

---

## 🎹 Top-Row Key Mapping Reference

| Physical Position | ChromeOS Icon | AT Scancode | Linux hwdb Keycode | Single press (default) | Hold Search/Meta (`keyd`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Top 1** | ◀ (Back) | `KEYBOARD_KEY_ea` | `KEY_BACK` | Back | `F1` |
| **Top 2** | ▶ (Forward) | `KEYBOARD_KEY_e9` | `KEY_FORWARD` | Forward | `F2` |
| **Top 3** | ⟳ (Refresh) | `KEYBOARD_KEY_e7` | `KEY_REFRESH` | Refresh | `F3` |
| **Top 4** | ⛶ (Fullscreen) | `KEYBOARD_KEY_91` | `KEY_F11` | Fullscreen (`F11`) | `F4` |
| **Top 5** | ⧉ (Overview) | `KEYBOARD_KEY_92` | `KEY_SCALE` | Overview / Scale | `F5` |
| **Top 6** | 🔅 (Brightness Down) | `KEYBOARD_KEY_ee` | `KEY_BRIGHTNESSDOWN` | Brightness Down | `F6` |
| **Top 7** | 🔆 (Brightness Up) | `KEYBOARD_KEY_ef` | `KEY_BRIGHTNESSUP` | Brightness Up | `F7` |
| **Top 8** | 🔇 (Mute) | `KEYBOARD_KEY_a0` | `KEY_MUTE` | Mute | `F8` |
| **Top 9** | 🔉 (Volume Down) | `KEYBOARD_KEY_ae` | `KEY_VOLUMEDOWN` | Volume Down | `F9` |
| **Top 10** | 🔊 (Volume Up) | `KEYBOARD_KEY_b0` | `KEY_VOLUMEUP` | Volume Up | `F10` |
| **Search / Launcher** | 🔍 (Search) | `KEYBOARD_KEY_db`¹ | `KEY_LEFTMETA`¹ | Super/Meta | — (the modifier itself) |

¹ Kernel `atkbd` default (`db` → `KEY_LEFTMETA`); the repo hwdb has no `db` entry.

The "Single press (default)" column is the `hwdb` action without `keyd`:
top-row keys stay ChromeOS/media actions and Search is plain Super/Meta.
The optional `keyd` config makes Search Meta/Super immediately from key-down
while it is held, so Search+top-row emits F1-F10 in either release order (fast
chords included) with no CapsLock and no media key. A Search tap shorter than
200 ms with no other key pressed while Search is down also emits CapsLock; at
200 ms or longer, or after any other key press, it does not. Such a tap still
emits a transient Super/Meta press+release before CapsLock, so keyd wraps the
Meta release in a Ctrl press/release (modifier guard: Ctrl down → Meta up →
Ctrl up) which reduces the chance a desktop treats it as a bare Super tap; the guard cannot apply
if Ctrl is already held, but the tap still emits CapsLock.
A top-row key pressed alone keeps its media/action key.

---

## 🛠️ Implementation Options

### Option 1: systemd-hwdb (Recommended & Default)

Zero daemon overhead, low latency, native kernel input mapping. This is the
default mapping: Back, Forward, Refresh, Fullscreen (`KEY_F11`), Overview/Scale,
Brightness Down/Up, Mute and Volume Down/Up — no F1-F10 are emitted by `hwdb`
alone.

```bash
chmod +x keyboard/install-keyboard.sh
./keyboard/install-keyboard.sh
```

**Options**:

* `./keyboard/install-keyboard.sh --check` : Check if hwdb is deployed.
* `./keyboard/install-keyboard.sh --dry-run` : Preview operations.
* `./keyboard/install-keyboard.sh --uninstall` : Revert hwdb changes.

---

### Option 2: `keyd` Daemon (optional — F1-F10 via Search/Meta hold)

`keyboard/keyd/cros.conf` makes the **Search key** act as **CapsLock on tap**
and **Super/Meta on hold**. Search is Meta/Super immediately from key-down
while held, and Search+top-row produces `F1-F10` as listed in the table above
in either release order (fast chords included), with no CapsLock and no media
key. A tap shorter than 200 ms with no other key pressed while Search is down
also emits CapsLock; at 200 ms or longer, or after any other key press, it
does not. The tap's transient Super/Meta press+release has its Meta release
wrapped in a Ctrl press/release (modifier guard: Ctrl down → Meta up → Ctrl up)
which reduces the chance a desktop treats it as a bare Super tap; the guard cannot apply if Ctrl is
already held, but the tap still emits CapsLock. F11 is outside
this F1-F10 implementation: a single press keeps the Fullscreen action (hwdb
reports `KEY_F11`), and the same key yields `F4` only while Search/Meta is held.

`k:0001:0001` in `[ids]` scopes keyd to the AT keyboard vendor/product pair
(the internal keyboard on Chell). It is not a Chell DMI identity: USB/Bluetooth
external keyboards have different ids and keep their own config. Any other AT
keyboard advertising `0001:0001` (PS/2, uinput, ...) would also match. Because the hwdb maps
scancode `0x91` to `KEY_F11`, keyd sees the Fullscreen key as `f11` — hence
`f11 = f4` in the `[meta:M]` section instead of a name like `fullscreen`.

0. Prerequisites: install `keyd`, apply the hwdb top-row mapping first (the
   keyd config binds hwdb key names), and run every command from the repo root:

   ```bash
   # Ubuntu / Debian
   sudo apt install -y keyd  # or build from https://github.com/rvaiya/keyd
   # Arch Linux
   sudo pacman -S keyd
   # Fedora / other distros: no official keyd package - check your distro
   # repo or build from source: https://github.com/rvaiya/keyd

   ./setup.sh --keyboard   # or ./keyboard/install-keyboard.sh
   ```

   Run these blocks in a subshell (`( ... )`) or a dedicated root shell: an
   `exit 1` (for example after a failed check) closes the shell it runs in.

1. Record the prior service state - rollback (step 7) needs it:

   ```bash
   was_enabled=$(systemctl is-enabled keyd 2>/dev/null || true)
   was_active=$(systemctl is-active keyd 2>/dev/null || true)
   printf 'was_enabled=%s was_active=%s\n' "$was_enabled" "$was_active"
   # one of: enabled+active, enabled+inactive, disabled+active, disabled+inactive
   # in a fresh shell, re-enter the printed values before the rollback
   ```

2. Read-only inspection:

   ```bash
   ls -l /etc/keyd/
   sudo grep -rn --include='*.conf' -e '\[ids\]' -e '0001' -e '^[[:space:]]*\*' /etc/keyd/ || true
   sudo grep -rn '^[[:space:]]*include ' /etc/keyd/ || true
   ```

   Inspect every match:

   * keyd applies exactly **one** config per device (there is no merging
     across files).
   * Explicit device ids in different files have equal rank: readdir order
     decides the winner. `keyd check` cannot detect this.
   * A wildcard-only `default.conf` (an `[ids]` entry of `*`) does **not**
     conflict: an explicit id (rank 2) beats a wildcard (rank 1) - leave it in
     place.
   * `include <file>` directives can pull `[ids]` from files outside
     `/etc/keyd`. If an included file explicitly matches `0001:0001`, prefer
     editing that included file (remove only the matching id line). An override
     such as `-0001:0001` in the including config only wins if it appears
     BEFORE the `include` line (keyd returns on the first match); do not delete
     the included file.

3. Snapshot the whole directory BEFORE any modification: both the simple and
   the migration path need it for rollback. Use a unique directory and abort if
   it fails:

   ```bash
   snap=$(sudo mktemp -d /etc/keyd.bak.XXXXXXXX) || { echo "snapshot dir failed; nothing changed" >&2; exit 1; }
   sudo cp -aT /etc/keyd "$snap" || { sudo rm -rf "$snap"; echo "snapshot failed; nothing changed" >&2; exit 1; }
   sudo touch "$snap/.complete"
   echo "Snapshot: $snap"   # record this path for rollback
   ```

   `mktemp` guarantees a unique path; a timestamp can repeat within the same
   second, and `cp -a` would then nest a second copy. Never `rm -rf` an older
   snapshot. The `.complete` marker is written only after a successful copy;
   rollback refuses a snapshot without it.

4. Decision gate:

   * `/etc/keyd/chell.conf` already exists -> **STOP**, do not overwrite it.
     Compare it first:

     ```bash
     diff keyboard/keyd/cros.conf /etc/keyd/chell.conf
     ```

     No output means it is already installed; any output means it is
     customized: keep the customization and merge deliberately (step 5b).
   * No other file explicitly matches the internal keyboard (`0001:0001`) ->
     simple install (step 5a).
   * Another file explicitly matches `0001:0001` (or a shorter prefix such as
     `0001`) -> deliberate migration (step 5b).

5. Install:

   a. Simple install (no existing `chell.conf`, no other explicit match):

      ```bash
      [ ! -e /etc/keyd/chell.conf ] || { echo "chell.conf exists; use the migration path" >&2; exit 1; }

      # fail if any other config explicitly matches the internal keyboard
      if sudo grep -rlE --include='*.conf' '^[[:space:]]*(k:)?0001(:0001)?([[:space:]]|$)' /etc/keyd/ 2>/dev/null | grep -v '/chell\.conf$' | grep -q .; then
        echo "another file explicitly matches the internal keyboard; use the migration path" >&2; exit 1
      fi

      # package binary on Debian/Ubuntu (the service is still `keyd`), else a source build
      if command -v keyd.rvaiya >/dev/null; then
        keyd.rvaiya check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      elif command -v keyd >/dev/null; then
        keyd check keyboard/keyd/cros.conf || { echo "check failed; not installing" >&2; exit 1; }
      else
        echo "keyd not found" >&2; exit 1
      fi

      sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf && sudo systemctl enable keyd && sudo systemctl restart keyd
      ```

      `keyd check` is syntax-only: it cannot detect duplicate or equal-rank ids
      across files (step 2), so the journal check in step 6 is still required.
      Both forms require keyd >= 2.6. `keyd.rvaiya` is the Debian/Ubuntu
      **package** binary; a source build installs `keyd`
      (`/usr/local/bin/keyd`), so `keyd check ...` applies there. Ubuntu 26.04
      ships keyd 2.5.0: there the command prints usage and exits 0 **without
      validating anything** - see the fallback in step 8.

   b. Deliberate migration (another keyd config explicitly matches the
      internal keyboard):

   **1) Preserve the other devices**: back up the matching file, then remove
   or comment out ONLY the Chell-matching id line (for example `k:0001:0001`,
   or the shorter prefix `k:0001`). Never delete the whole `[ids]` section or
   the file: keep every other id and binding. Record every file you edit for
   rollback:

   ```bash
   changed=(/etc/keyd/default.conf)   # append every other file you edit
   [ ! -e /etc/keyd/default.conf.pre-chell ] || { echo "default.conf.pre-chell exists; move it away first" >&2; exit 1; }
   sudo cp -a /etc/keyd/default.conf /etc/keyd/default.conf.pre-chell || { echo "backup failed" >&2; exit 1; }
   sudoedit /etc/keyd/default.conf   # remove ONLY the 0001:0001 line
   ```

   **2) Stage the Chell config**: if `/etc/keyd/chell.conf` already exists
   (for example customized), preserve it first and merge the still-needed old
   bindings into the STAGED file - never into the live one:

   ```bash
   if [ -e /etc/keyd/chell.conf ]; then
     [ ! -e /etc/keyd/chell.conf.pre-migration ] || { echo "chell.conf.pre-migration exists; move it away first" >&2; exit 1; }
     sudo cp -a /etc/keyd/chell.conf /etc/keyd/chell.conf.pre-migration || { echo "backup failed" >&2; exit 1; }
   fi
   sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf.staged
   sudoedit /etc/keyd/chell.conf.staged   # merge the needed old bindings here
   ```

   If `chell.conf` did not exist, stage the repo config the same way:
   `sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf.staged`.

   **3) Validate the EXACT staged candidate and activate only if it passes**:

   ```bash
   if command -v keyd.rvaiya >/dev/null; then
     keyd.rvaiya check /etc/keyd/chell.conf.staged || { echo "check failed; not activating" >&2; exit 1; }
   elif command -v keyd >/dev/null; then
     keyd check /etc/keyd/chell.conf.staged || { echo "check failed; not activating" >&2; exit 1; }
   else
     echo "keyd not found; not activating" >&2; exit 1
   fi
   sudo mv /etc/keyd/chell.conf.staged /etc/keyd/chell.conf && sudo systemctl enable keyd && sudo systemctl restart keyd
   ```

   A failed check aborts here: the live `chell.conf` is untouched and nothing
   is activated.

6. Verify the CURRENT invocation (not an old journal match):

   ```bash
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)" | grep -E 'DEVICE: (match|ignoring)|[Ee]rror|failed'
   ```

   Expect `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`.
   If another file matched, inspect it and remove only the conflicting match
   (the same migration approach as step 5b); do not move whole files blindly.

7. Rollback - restore the files and the service state recorded earlier:

   a. Require the snapshot and restore every changed file (a file that did not
      exist then is removed again). Without a snapshot, refuse to delete
      anything:

      ```bash
      snap=/etc/keyd.bak.XXXXXXXX   # the path printed in step 3
      [ -d "$snap" ] && sudo test -e "$snap/.complete" || { echo "snapshot missing or incomplete: $snap; restore the .pre-* copies by hand" >&2; exit 1; }

      # In a fresh shell set the files you edited, e.g.:
      #   changed=(/etc/keyd/default.conf)
      restore_files=(/etc/keyd/chell.conf ${changed[@]+"${changed[@]}"})
      for f in "${restore_files[@]}"; do
        case "$f" in
          /etc/keyd/*)
            rel=${f#/etc/keyd/}
            if sudo test -e "$snap/$rel"; then
              sudo cp -a "$snap/$rel" "$f"
            else
              sudo rm -f "$f"
            fi
            ;;
          *)
            echo "SKIP $f: outside the snapshot; restore its .pre-* copy" >&2
            ;;
        esac
      done
      sudo rm -f /etc/keyd/chell.conf.staged
      ```

      If there is no snapshot at all (for example the procedure was interrupted
      before step 3), do **not** delete anything: restore the manual backups
      from step 5b (`default.conf.pre-chell`, `chell.conf.pre-migration`) and
      the service state by hand.

   b. Restore the service state recorded in step 1 (all four cases):

      ```bash
      : "${was_enabled:?record it in step 1}"   # from `systemctl is-enabled keyd`
      : "${was_active:?record it in step 1}"    # from `systemctl is-active keyd`
      case "${was_enabled}-${was_active}" in
        enabled-active)    sudo systemctl enable keyd && sudo systemctl restart keyd ;;
        enabled-inactive)  sudo systemctl enable keyd && sudo systemctl stop keyd ;;
        disabled-active)   sudo systemctl disable keyd && sudo systemctl restart keyd ;;
        disabled-inactive) sudo systemctl stop keyd && sudo systemctl disable keyd ;;
        *) echo "unexpected state ${was_enabled}-${was_active}; fix manually" >&2 ;;
      esac
      ```

   c. Do not delete an older snapshot. `sudo rsync -a --delete --exclude='/.complete' "${snap:?set snapshot path}/" /etc/keyd/` gives exact state as a last resort only: it deletes files created after the snapshot, so review it first (it is not required). See [docs/UNINSTALL.md](../docs/UNINSTALL.md) for the rollback section.

8. keyd < 2.6 fallback (`check` is unavailable or does not validate): install
   or stage as above, restart, and immediately inspect the current-invocation
   journal for parse warnings plus the match line. This fallback is mandatory
   on keyd 2.5: `check` exits 0 without validating, and in the migration path
   (step 5b) the candidate has already been moved into place, so the check
   gate cannot protect you there:

   ```bash
   # a staged file is never read by keyd: move the candidate into place first
   if [ -e /etc/keyd/chell.conf.staged ]; then
     if [ -e /etc/keyd/chell.conf ]; then
       [ ! -e /etc/keyd/chell.conf.pre-fallback ] || { echo "chell.conf.pre-fallback exists; move it away first" >&2; exit 1; }
       sudo cp -a /etc/keyd/chell.conf /etc/keyd/chell.conf.pre-fallback || { echo "backup failed; not moving staged file" >&2; exit 1; }
     fi
     sudo mv /etc/keyd/chell.conf.staged /etc/keyd/chell.conf
   fi
   sudo systemctl restart keyd
   journalctl -b _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value keyd)"
   ```

   Roll back immediately on any error (step 7). Keep a second TTY/root shell
   open. keyd's panic sequence (hold `Backspace` + `Escape` + `Enter`) is an
   **emergency stop only**: it does not restore files, and while the service
   stays enabled the bad config returns on the next start or boot.

9. Device discovery with a stopped daemon (only if the device id is unclear):

   ```bash
   sudo systemctl stop keyd
   sudo keyd.rvaiya monitor   # Debian/Ubuntu package
   # or: sudo keyd monitor    # source build or other distros
   # press Search and a top-row key; note the FULL printed device id
   ```

   Exit `monitor` with Ctrl-C, then start the service again in a SEPARATE block
   (Ctrl-C can discard the rest of a pasted block):

   ```bash
   sudo systemctl start keyd
   ```

   Use the full id in `[ids]` only if strictly needed - it is
   hardware/kernel-specific.

X11 users may need to reapply `setxkbmap` after restarting `keyd`.

---

## 💡 Keyboard Backlight (Verified 2026-08-29)

Driver `cros_kbd_led_backlight` (via `cros_ec_lpcs` / `GOOG0002:00`) exposes:

```text
/sys/class/leds/chromeos::kbd_backlight/{brightness,max_brightness,trigger}
  max_brightness=100, trigger=[none] ...
```

* **Manual**: `echo 50 | sudo tee /sys/class/leds/chromeos::kbd_backlight/brightness` or `c640-ec-control kblight 50`
* **GNOME (Wayland)**: `busctl --user get-property org.gnome.SettingsDaemon.Power /org/gnome/SettingsDaemon/Power org.gnome.SettingsDaemon.Power.Keyboard Brightness` and `StepUp/StepDown/Toggle` (+5/step, Toggle=0). Quick Settings slider appears automatically.
* **Persistence**: `systemd-backlight@leds:chromeos::kbd_backlight.service` saves to `/var/lib/systemd/backlight/...:leds:chromeos::kbd_backlight`
* **Permissions**: `ec/61-chromeos-kbd-backlight.rules` (`TAG+="uaccess"` + `GROUP plugdev MODE="0660"`) deployed via `./ec/install-ec.sh`; script falls back to `sudo tee` if not writable.

Verify:

```bash
ls -l /sys/class/leds/chromeos::kbd_backlight/  # should exist
cat /sys/class/leds/chromeos::kbd_backlight/max_brightness  # 100
cat /sys/class/leds/chromeos::kbd_backlight/brightness
c640-ec-control status | grep -A2 "Keyboard Backlight"
busctl --user call org.gnome.SettingsDaemon.Power /org/gnome/SettingsDaemon/Power org.gnome.SettingsDaemon.Power.Keyboard StepUp
```

## 🧪 Verification & Testing

The default `hwdb` mapping and the optional `keyd` F1-F10 layer appear on
different input devices, so verify them separately.

**1. Default `hwdb` top-row keycodes** — stop `keyd`, then use `evtest` on the
physical keyboard:

```bash
sudo systemctl stop keyd 2>/dev/null || true
sudo evtest
# Select "AT Translated Set 2 keyboard" and press the top-row keys:
# KEY_BACK / KEY_FORWARD / KEY_REFRESH / KEY_F11 / KEY_SCALE / brightness / mute / volume.
```

This confirms only the default ChromeOS/media mapping: `hwdb` alone does not
emit F1-F10. The `2>/dev/null || true` suffix makes the stop harmless when
`keyd` was never installed.

**2. Optional `keyd` F1-F10** — start `keyd` and observe its virtual keyboard
while Search/Meta is held:

```bash
sudo systemctl start keyd
sudo evtest
# Select "keyd virtual keyboard", hold Search/Meta and press a top-row key → F1-F10.
# Alternatively:
#   keyd.rvaiya monitor   # Debian/Ubuntu package
#   keyd monitor         # source build or other distros
```

Once `keyd` grabs the internal keyboard, those events no longer appear on
`AT Translated Set 2 keyboard`. Search is Meta/Super immediately from key-down
while held, and Search+top-row produces F1-F10 in either release order (fast
chords included), with no CapsLock and no media key.
