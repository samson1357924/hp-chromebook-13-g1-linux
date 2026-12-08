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
Ctrl up) to keep desktops from seeing a bare Super tap; the guard cannot apply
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
so desktops do not see a bare Super tap; the guard cannot apply if Ctrl is
already held, but the tap still emits CapsLock. F11 is outside
this F1-F10 implementation: a single press keeps the Fullscreen action (hwdb
reports `KEY_F11`), and the same key yields `F4` only while Search/Meta is held.

`k:0001:0001` in `[ids]` scopes keyd to the AT keyboard vendor/product pair
(the internal keyboard on Chell). It is not a Chell DMI identity: USB/Bluetooth
external keyboards have different ids and keep their own config. Any other AT
keyboard advertising `0001:0001` (PS/2, uinput, ...) would also match. Because the hwdb maps
scancode `0x91` to `KEY_F11`, keyd sees the Fullscreen key as `f11` — hence
`f11 = f4` in the `[meta:M]` section instead of a name like `fullscreen`.

1. Install `keyd`:

   ```bash
   # Ubuntu / Debian
   sudo apt install -y keyd  # or build from https://github.com/rvaiya/keyd
   # Fedora
   sudo dnf install -y keyd
   # Arch Linux
   sudo pacman -S keyd
   ```

2. Install and apply the hwdb top-row mapping first: the keyd config binds
   hwdb key names.

   ```bash
   ./setup.sh --keyboard
   # or
   ./keyboard/install-keyboard.sh
   ```

3. Pre-flight conflict check (read-only):

   ```bash
   ls -l /etc/keyd/
   sudo grep -rn --include='*.conf' -e '0001' -e '^\s*\*' /etc/keyd/ 2>/dev/null || true
   ```

   Inspect every match. keyd applies exactly **one** config per device (there is
   no merging across files), and explicit device ids from different files have
   equal rank: the winner depends on readdir order. `keyd check` cannot detect
   this. Also inspect `include <file>` directives, which can pull `[ids]` from
   files outside `/etc/keyd`.

4. Snapshot the whole directory before modifying anything:

   ```bash
   sudo rm -rf /etc/keyd.bak && sudo cp -a /etc/keyd /etc/keyd.bak
   ```

   This refreshes/overwrites any earlier snapshot.

5. Resolve conflicts explicitly before activation. If the pre-flight grep shows
   the internal keyboard is explicitly matched by another file (for example
   `/etc/keyd/default.conf` containing `k:0001:0001`):

   ```bash
   sudo mv /etc/keyd/default.conf /etc/keyd/default.conf.bak
   # or merge the bindings you still need into /etc/keyd/chell.conf
   ```

6. Validate **before** activating:

   ```bash
   # Debian/Ubuntu package (the service is still `keyd`):
   keyd.rvaiya check keyboard/keyd/cros.conf
   # source build or other distros:
   keyd check keyboard/keyd/cros.conf
   ```

   Both forms require keyd >= 2.6. `keyd.rvaiya` is the Debian/Ubuntu **package**
   binary; a source build installs `keyd` (`/usr/local/bin/keyd`), so
   `keyd check ...` applies there. Ubuntu 26.04 ships keyd 2.5.0: there the
   command prints usage and exits 0 **without validating anything** — watch the
   service log instead (step 8).

7. Install and activate:

   ```bash
   sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf
   sudo systemctl enable keyd
   sudo systemctl restart keyd
   ```

8. Verify that keyd matched the internal keyboard:

   ```bash
   journalctl -b -u keyd | grep -E 'DEVICE: (match|ignoring)'
   ```

   Expected: `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`.
   If the journal shows another file matched `0001:0001`, move that file out of
   `/etc/keyd/` and `sudo systemctl restart keyd`.

9. Roll back if needed:

   ```bash
   sudo rm -f /etc/keyd/chell.conf
   # only if this procedure moved default.conf aside:
   if [ -e /etc/keyd.bak/default.conf ] && [ ! -e /etc/keyd/default.conf ]; then
     sudo cp -a /etc/keyd.bak/default.conf /etc/keyd/default.conf
   fi
   sudo systemctl restart keyd
   # optional exact-state alternative (deletes files created after the snapshot):
   # sudo rsync -a --delete /etc/keyd.bak/ /etc/keyd/
   # or stop and disable keyd entirely:
   sudo systemctl disable --now keyd
   ```

   See [docs/UNINSTALL.md](../docs/UNINSTALL.md) for the rollback section.

X11 users may need to reapply `setxkbmap` after restarting `keyd`. If a bad
config makes typing unusable, keyd's panic sequence (hold `Backspace` +
`Escape` + `Enter`) is an **emergency stop only**: it does not restore files,
and while the service stays enabled the bad config returns on the next start
or boot. Keep a root shell or a second TTY open before activating.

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
