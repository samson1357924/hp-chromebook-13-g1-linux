<!-- markdownlint-disable MD013 -->

# ✅ Verification Matrix (HP Chromebook 13 G1 - chell)

## Test Environment

| Item | Value |
| :--- | :--- |
| **Device** | HP Chromebook 13 G1 (board `chell`, SKU 10467908) |
| **Board** | `chell` 1.0, MrChromebox 2606.1, m7-6Y75 |
| **OS** | Ubuntu 26.04.1 LTS, Wayland, kernel 7.0.0-44-generic (2026-12-08 keyboard), 7.0.0-38-generic (2026-10-19 audio), 7.0.0-30-generic (2026-08-29), 7.0.0-14-generic (2026-08-15 baseline) |
| **Graphics** | `i915` active (CDCLK 450MHz, FIFO near-zero — 0 in last 3 boots, occasional single `FIFO`/`Atomic` in 9 boots), `nomodeset` removed via `scripts/fix-graphics.sh` |
| **Audio** | AVS SSM4567/NAU8825/DMIC, PipeWire 1.6.2 / WirePlumber 0.5.13, alsa-ucm-conf 1.2.15.3-1ubuntu1.7 |
| **Network** | 7265 AC, wlp1s0 |
| **EC** | `/dev/cros_ec` + `/dev/cros_pd` present, `chell_v1.9.425` |

## Verified (2026-12-08)

* **Keyboard top row** - EVIOCGKEYCODE keycode-table check on this Chell unit (Ubuntu 26.04.1 LTS, kernel `7.0.0-44-generic`, DMI Google/Chell; root required for EVIOCGKEYCODE). The checker lives in the separate C640 project ([hp-pro-c640-chromebook-linux](https://github.com/samson1357924/hp-pro-c640-chromebook-linux), pinned commit `8806261099aaa040114d91d876ceb30698d445dc`, file `keyboard/tests/check-top-row-hwdb.py`). Run from this repo root:

  ```bash
  sudo python3 <c640-repo>/keyboard/tests/check-top-row-hwdb.py \
    --device /dev/input/by-path/platform-i8042-serio-0-event-kbd \
    --fixture keyboard/tests/hwdb-top-row-scancodes-chell.tsv
  ```

  The pinned C640 checker's failure hint references the C640 installer (`--with-keyd`); on Chell use `./setup.sh --keyboard` instead.

  Outcome: all ten rows of `keyboard/tests/hwdb-top-row-scancodes-chell.tsv` OK (`0xea`→`KEY_BACK`, `0xe9`→`KEY_FORWARD`, `0xe7`→`KEY_REFRESH`, `0x91`→`KEY_F11`, `0x92`→`KEY_SCALE`, `0xee`→`KEY_BRIGHTNESSDOWN`, `0xef`→`KEY_BRIGHTNESSUP`, `0xa0`→`KEY_MUTE`, `0xae`→`KEY_VOLUMEDOWN`, `0xb0`→`KEY_VOLUMEUP`) - `MAPPING_CHECK=PASS`, `RESULT=PASS`, exit 0. `udevadm info /dev/input/by-path/platform-i8042-serio-0-event-kbd | grep KEYBOARD_KEY` shows all ten hwdb properties applied: `KEYBOARD_KEY_91=f11`, `KEYBOARD_KEY_92=scale`, `KEYBOARD_KEY_a0=mute`, `KEYBOARD_KEY_ae=volumedown`, `KEYBOARD_KEY_b0=volumeup`, `KEYBOARD_KEY_e7=refresh`, `KEYBOARD_KEY_e9=forward`, `KEYBOARD_KEY_ea=back`, `KEYBOARD_KEY_ee=brightnessdown`, `KEYBOARD_KEY_ef=brightnessup`.

  What this does and does not prove: it checks the kernel/udev translation table, not `evtest`, and it is not a physical keypress capture - it does not prove what the firmware emits on a real press. Seven of the eleven top-row/Search entries already equal the kernel `atkbd` defaults (`0xea`, `0xe9`, `0xe7`, `0xa0`, `0xae`, `0xb0`, and `0xdb`→`KEY_LEFTMETA`); the hwdb-dependent mappings are `0x91`, `0x92`, `0xee` and `0xef`. `0xdb` (Search) comes from the kernel `atkbd` default table, not this repository's hwdb (EVIOCGKEYCODE reads `0xdb`→keycode 125 = `KEY_LEFTMETA`). For raw `MSC_SCAN` (what the firmware actually emits), stop `keyd` and use the checker's `--scan` mode (or plain `evtest` without `--grab`).
* **keyd F1-F10 + Search+Backspace Delete** - Search is `overload(meta, capslock)` with `[global] overload_tap_timeout=200` (tap → CapsLock, hold → Meta layer). In that `[meta:M]` layer, hold Search/Meta + Backspace → `Delete` (plain Backspace stays Backspace); the optional Left Alt+Backspace → `Delete` `[alt:A]` block is commented out and inactive by default (enable by uncommenting both lines, `# [alt:A]` and `# backspace = delete`; it can coexist with the Search binding; Right Alt/AltGr (`rightalt`/`altgr` layer) is unchanged and not enabled; enabling it overrides terminal word-delete Left Alt+Backspace on the internal keyboard — see [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md)). Static config test (`bash tests/keyboard-keyd-test.sh`, 230 checks passed) plus the keyd v2.6.0 `test-io` behavior fixtures in `tests/keyd/` — test-io covers the F1-F10 layer and the Delete chords (`search-backspace-delete`, `search-backspace-delete-fast`, `search-backspace-delete-search-released-first`, `search-backspace-delete-no-stuck-modifier`, `backspace-alone`, `alt-backspace-passthrough` (the last proves the inactive default: Left Alt passthrough, no `Delete`); default behavior suite 20 passed (keyd v2.6.0 in CI; the same expanded matrix was also verified locally on v2.5.0 on 2026-12-09), plus a separate labelled enabled-Left-Alt temp-config suite in `tests/keyd-alt-enabled/` with 5 passed (+2 coexistence re-runs), never merged into the 20); Delete is additionally static-tested. No `evtest` capture, physical-keypress, or live-daemon verification is claimed for Delete, and still no keyd daemon or physical-key test for the F1-F10 layer.

## Verified (2026-10-19)

* **Audio (speakers + microphone)** - after `audio/install-audio.sh` patched the distro UCM (PCM indices `,1`/`,2` -> `,0` for the kernel >= 6.16 AVS renumbering): `wpctl status` sink `* Built-in Speakers (SSM4567)` (vol 0.50) + source `* Internal Digital Mic (DMIC)` (vol 0.55); `pw-link -io` shows `avs_ssm4567 ...HiFi__Speaker__sink:playback_FL/FR` and `avs_dmic ...HiFi__Mic__source:capture_FL/FR`; `pw-dump` active profiles `HiFi: Speaker: sink` / `HiFi: Mic: source`; `aplay -D hw:SSM4567,1` fails ENOENT (this ENOENT happens on both fixed and unfixed systems because kernel >= 6.16 exposes only device 0, so it is not the discriminator; check `wpctl status` and the UCM `hw:\\${CardId},` lines instead); DMIC `pw-record` capture non-silent (`max_volume` ≈ -15 dB, 2026-10-19 session; ambient-dependent); speakers user-confirmed audible; `aplay -l` shows `AVS I2S SSM4567` / `AVS I2S NAU8825` / `AVS HDMI` (PCM device `0` only for the first two; HDMI keeps devices 0-2) and `arecord -l` shows `AVS DMIC` (PCM device `0`)
* **Audio caveat** - `alsa-ucm-conf` package updates overwrite the patched HiFi files and reintroduce the `Dummy Output` failure; re-run `sudo ./audio/install-audio.sh --install`. Headphone-jack auto-switch not fully re-verified

## Verified (2026-08-29)

* **EC** `/dev/cros_ec` + `/dev/cros_pd` present (`cros_ec_lpcs` mec1322)
* **Audio** 3 cards via `aplay -l`, wpctl sinks/sources OK
* **Wi-Fi/BT** iwlwifi/btusb bound, connected
* **Display** `i915` driver bound (`/sys/class/drm/card1/device/driver -> i915`, `glxinfo` `Mesa HD 515`, `direct rendering: Yes`, `xrandr` `3200x1800@60 361.31MHz`, `i915.enable_psr=0 fbc=0 dc=0`, `journalctl -k` FIFO near-zero — 0 in last 3 boots, occasional single `FIFO`/`Atomic` in 9 boots, no longer continuous black-screen)
* **Keyboard backlight** `/sys/class/leds/chromeos::kbd_backlight` (`cros_kbd_led_backlight`, max 100) — sysfs `echo 0/100 > brightness` and GNOME `org.gnome.SettingsDaemon.Power.Keyboard` `StepUp/StepDown/Toggle` both verified; `systemd-backlight@leds:chromeos::kbd_backlight.service` active and `c640-ec-control kblight [PCT]` + udev `61-chromeos-kbd-backlight.rules` (`TAG+="uaccess"` + `GROUP plugdev MODE="0660"`) deployed
* **Backlight (display)** `/sys/class/backlight/intel_backlight` present (max 187) via `i915`
* **Fingerprint** - N/A (no hardware)
* **Battery 85% protection (90% default)** — `c640-ec-control` + `c640-battery-limit.service` verified (`inhibit-charge` 0 mA bypass + suspend wake hook, `BATTERY_LIMIT=85` on this machine)

## Untested / Needs Fix

* **SSM4567 BootSequence gain patch (#90, pending full on-hardware verification)** - the `2026-10-19` audio verification above covers the PCM-index fix plus mic/speaker output only. The top-level `Intel/avs/avs_ssm4567/Hewlett_Packard-Chell-1.0.conf` `BootSequence` `255` -> `191` gain patch (added `2026-12-22`, hardened in PR #91) is covered by hermetic tests, and driver-keyed `avs_ssm4567` card-ID resolution is now implemented; partial on-hardware checks (`alsactl init 3` [card index `3` is session-specific] and `--check`/`diagnose-audio.sh`) are tracked in a PR #91 comment while full cold-reboot, normal reboot with saved state, re-login / WirePlumber restart, real-machine `obsolete_card_names=1` verification (card ID and gain patch), and listening verification remain pending. `alsa-ucm-conf` package updates may also revert `BootSequence` Master back to `255` (+24 dB) — re-run `sudo ./audio/install-audio.sh --install` after updates.
* **Touchpad gestures**, **suspend resume ([s2idle] default)**, **Type-C DP** (driver bound, functional test pending)
* **Fingerprint** - N/A (no hardware)

See VERIFICATION for evidence vs claims.
