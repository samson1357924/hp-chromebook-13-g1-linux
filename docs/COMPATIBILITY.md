<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# 📊 Hardware Compatibility Matrix

Hardware support under Linux for **HP Chromebook 13 G1** (Google **`chell`**, baseboard `lars` family, Intel 6th Gen Skylake-Y):

---

## 💻 Component Status Overview (this unit: chell / m7-6Y75 / HD 515)

| Hardware Component | Chip Model / Spec | Linux Kernel Driver | Support Status | Notes |
| :--- | :--- | :--- | :---: | :--- |
| **CPU** | Intel Core m7-6Y75 (m3-6Y30/m5-6Y57 options) Skylake-Y 4.5W | `intel_pstate` | 🟢 **Working** | 4 threads, 1.2-3.1GHz, `lscpu` OK |
| **GPU / Display** | Intel HD Graphics 515 (GT2, 24EU) [8086:191e] | `i915` | 🟢 **Working (2026-08-29)** | `i915` bound to `card1`, `Mesa HD 515` `direct rendering: Yes`, `3200x1800@60 361.31MHz` CDCLK 450MHz FIFO near-zero with `i915.enable_psr=0 fbc=0 dc=0` (via `scripts/fix-graphics.sh`; 0 in last 3 boots, occasional single `FIFO`/`Atomic` in 9 boots, no longer continuous). DRM physical 3200x1800, `xrandr` 3840x2160 is XWayland scaled framebuffer under `scale-monitor-framebuffer`. |
| **Keyboard Backlight** | ChromeOS EC `chromeos::kbd_backlight` max 100 | `cros_kbd_led_backlight` / `leds_cros_ec` + `61-chromeos-kbd-backlight.rules` | 🟢 **Working (2026-08-29)** | `/sys/class/leds/chromeos::kbd_backlight` + GNOME `Power.Keyboard` `StepUp/Down/Toggle` (+5/step) + `c640-ec-control kblight [PCT]` + `systemd-backlight` verified; uaccess/plugdev deployed. |
| **Speakers** | SSM4567 I2S Amp (AVS) | `avs_ssm4567` | 🟢 **Working** | `hw:SSM4567,0`; PipeWire sink `Built-in Speakers (SSM4567)` verified 2026-10-19 (PCM-index + mic/speaker output only; kernel >= 6.16 needs the UCM `,1`→`,0` PCM index patch; the SSM4567 BootSequence Master `255`→`191` patch #90 in the top-level `Hewlett_Packard-Chell-1.0.conf` is currently hermetic-test-only, pending on-hardware verification, and independent of kernel/numbering — legacy + stock `,1`/`,2` leaves PCM indices untouched and patches gain, legacy + `,0` aborts at the PCM step; via `audio/install-audio.sh`; re-run after `alsa-ucm-conf` updates) |
| **Headset Jack** | Nuvoton NAU8825 (I2C) | `avs_nau8825` | 🟢 **Working** | `hw:NAU8825,0`, headset playback+capture OK (jack auto-switch not fully evidenced) |
| **DMIC Array** | Digital Mic | `avs_dmic` | 🟢 **Working** | `hw:DMIC,0`; capture verified 2026-10-19 (`pw-record` peak ≈ -15 dB, speech; ambient-dependent); needs the UCM `,2`→`,0` PCM index fix on kernel >= 6.16 |
| **Wi-Fi** | Intel 7265 AC [8086:095a] | `iwlwifi` | ⚠️ **Driver bound** | `wlp1s0` present, connected — limited throughput test |
| **Bluetooth** | Intel 7265 BT `8087:0a2a` | `btusb` | ⚠️ **Driver bound** | BT device present — limited test |
| **Touchpad** | ELAN0000:00 I2C | `elan_i2c` / `i2c_hid` | ⚠️ **Driver bound** | `ELAN0000:00` + `Synopsys DesignWare` I2C OK, gestures not verified |
| **Camera** | Quanta HP Truevision HD `0408:5060` | `uvcvideo` | 🟢 **Present** | `PipeWire` v4l2 nodes 41/48 present |
| **Storage** | eMMC 32GB + HFS256G39 via JMS567 USB | `sdhci` / `xhci` | 🟢 **Working** | SD `9d2b`, external 238GB OK |
| **Keyboard Top-Row** | AT keyboard top row | `atkbd` + `hwdb`/`keyd` (backlight: `cros_ec` / `leds_cros_ec`) | 🟢 / ⚠️ **hwdb table-checked; keyd harness-tested only** | Default top-row mapping comes from `90-chromebook-keyboard.hwdb` (ChromeOS/media actions, no F1-F10). The EVIOCGKEYCODE table check on Chell 2026-12-08 passes 10/10 fixture rows (no physical keypress capture; hwdb-dependent rows `0x91`/`0x92`/`0xee`/`0xef`, `0xdb` is a kernel `atkbd` default). Optional `keyd` adds F1-F10 while Search/Meta is held (Search is Meta/Super immediately while held via `overload(meta, capslock)` + `overload_tap_timeout=200`; a tap <200 ms with no other key pressed while Search is down gives CapsLock (none at ≥200 ms or after another key press); Search+top-row gives F1-F10 in either release order; a top-row key alone keeps its media/action key; hold Search/Meta + Backspace gives `Delete` in the same `[meta:M]` layer, plain Backspace stays Backspace; optional Left Alt+Backspace → `Delete` is a commented-out `[alt:A]` block (uncomment both lines, `# [alt:A]` and `# backspace = delete`, to enable), inactive by default; it can coexist with the Search binding, but enabling it overrides terminal word-delete Left Alt+Backspace on the internal keyboard, see [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md)). `k:0001:0001` scopes keyd to the AT keyboard vendor/product pair (the internal keyboard on Chell), not a Chell DMI identity: USB/Bluetooth externals keep their own config, and any other AT keyboard advertising `0001:0001` (PS/2, uinput, ...) would also match. keyd F1-F10/Delete is harness-tested only (`tests/keyboard-keyd-test.sh`, 230 checks, + the keyd v2.6.0 `test-io` behavior suite in `tests/keyd/` — test-io covers the F1-F10 layer and the Delete chords (`search-backspace-delete`, `search-backspace-delete-fast`, `search-backspace-delete-search-released-first`, `search-backspace-delete-no-stuck-modifier`, `backspace-alone`, `alt-backspace-passthrough` (inactive-default passthrough proof); 20 default test-io fixtures passed (v2.6.0 in CI; v2.5.0 verified locally 2026-12-09) + separate 5-fixture enabled-Left-Alt temp-config suite in `tests/keyd-alt-enabled/` (+2 coexistence re-runs, labelled separately, not merged into the 20)); Delete is additionally static-tested, with no `evtest` capture, physical-keypress, or live-daemon verification claimed for Delete), not hardware/daemon verified. `cros_ec`/`leds_cros_ec` is the backlight path, not the top row. |
| **Display Backlight** | `intel_backlight` max 187 | `i915` | 🟢 **Present** | `/sys/class/backlight/intel_backlight` via `i915` eDP-1 |
| **EC / PD** | ChromeOS EC LPC + PD | `cros_ec` / `cros_pd` | 🟢 **Present** | `/dev/cros_ec` + `/dev/cros_pd` OK |
| **Sleep** | `[s2idle] deep` (s2idle default, deep available) | `s2idle` | ⚠️ **Driver bound** | `s2idle` default, `deep` available via `mem_sleep_default=deep` — lid cycle pending full verification (see [Verification](verification.md)) |
| **Fingerprint** | — | — | ⛔ **N/A** | G1 has no fingerprint sensor |

---

## 🐧 Kernel & Distro Requirements

* **Kernel**: `>=5.15` recommended `>=6.5` (Ubuntu 26.04 `7.0.0-30` verified 2026-08-29, `7.0.0-14` baseline OK; i915 fixed via `psr=0 fbc=0 dc=0`)
* **Audio**: PipeWire 1.6.2 + AVS driver (`snd_soc_avs`); no SOF UCM needed unlike c640. Kernel >= 6.16 needs the UCM PCM index patch; the SSM4567 BootSequence `255`→`191` patch is independent of kernel/numbering (legacy + stock `,1`/`,2` leaves PCM indices untouched and patches gain; legacy + `,0` aborts at the PCM step) (`audio/install-audio.sh`) — re-run it after `alsa-ucm-conf` updates
* **Tested**: Ubuntu 26.04.1 LTS, kernel 7.0.0-30-generic (Wayland, `i915` + `kbd_backlight` verified 2026-08-29), 15Gi RAM
* **Recovery image**: `chell` (via `chromeos-recovery` tool)
