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
emits a transient Super/Meta press+release before CapsLock, so keyd interposes
a Ctrl tap (modifier guard) to keep desktops from seeing a bare Super tap; the
guard cannot apply if Ctrl is already held, but the tap still emits CapsLock.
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
does not. The tap's transient Super/Meta press+release is followed by a Ctrl
tap (modifier guard) so desktops do not see a bare Super tap; the guard cannot
apply if Ctrl is already held, but the tap still emits CapsLock. F11 is outside
this F1-F10 implementation: a single press keeps the Fullscreen action (hwdb
reports `KEY_F11`), and the same key yields `F4` only while Search/Meta is held.

The config is scoped to the internal Chell keyboard (`k:0001:0001` in `[ids]`);
external keyboards are not remapped. Because the hwdb maps scancode `0x91` to
`KEY_F11`, keyd sees the Fullscreen key as `f11` — hence `f11 = f4` in the
`[meta:M]` section instead of a name like `fullscreen`.

1. Install `keyd`:

   ```bash
   # Ubuntu / Debian
   sudo apt install -y keyd  # or build from https://github.com/rvaiya/keyd
   # Fedora
   sudo dnf install -y keyd
   # Arch Linux
   sudo pacman -S keyd
   ```

2. Copy and enable the configuration:

   ```bash
   sudo cp keyboard/keyd/cros.conf /etc/keyd/default.conf
   sudo systemctl enable keyd
   sudo systemctl restart keyd
   ```

3. Check the configuration with `keyd check` (only available in `keyd >= 2.6`).
   X11 users may need to reapply `setxkbmap` after restarting `keyd`. If a bad
   config makes typing unusable, keyd's panic sequence (hold
   `Backspace` + `Escape` + `Enter`) terminates keyd so the file can be fixed.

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
# Alternatively: sudo keyd monitor
```

Once `keyd` grabs the internal keyboard, those events no longer appear on
`AT Translated Set 2 keyboard`. Search is Meta/Super immediately from key-down
while held, and Search+top-row produces F1-F10 in either release order (fast
chords included), with no CapsLock and no media key.
