<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

# HP Chromebook 13 G1 (Chell) Linux

<div class="mdx-hero" markdown>

<div class="mdx-hero__content" markdown>

## 避坑全指南與硬體啟用方案

為 **HP Chromebook 13 G1**（Board: `chell` / Baseboard: `lars` / Intel 6th Gen Skylake-Y m7-6Y75）提供完整 Linux 支援 — 驅動補丁、跨發行版自動化與誠實的已驗證/未驗證文件。

[快速開始 :material-rocket-launch:](QUICKSTART.md){ .md-button .md-button--primary }
[實測驗證 :material-shield-check:](verification.md){ .md-button }
[在 GitHub 上查看 :fontawesome-brands-github:](https://github.com/samson1357924/hp-chromebook-13-g1-linux){ .md-button }

</div>

</div>

---

## 💻 設備硬體規格

| 項目 | 詳細 |
| :--- | :--- |
| **裝置型號** | [HP Chromebook 13 G1](https://support.hp.com/hk-zh/document/c04912702) |
| **主機板代號** | Google `chell`（Baseboard: `lars`） |
| **處理器** | Intel 6th Gen Skylake-Y m7-6Y75 (1.2GHz / 3.1GHz, HD Graphics 515) |
| **指紋識別器** | 無（本機無指紋硬體） |
| **音訊系統** | Intel AVS (`snd_soc_avs`) + SSM4567 (喇叭) + NAU8825 (耳機) + DMIC + HDMI |
| **韌體** | MrChromebox UEFI Full ROM / Coreboot |

---

## 📊 硬體運作狀態一覽

> **誠實為本** — 🟢 = 已在實機 HP Chromebook 13 G1 驗證（Ubuntu 26.04 / kernel 7.0.0-30 / 2026-08-29），⚠️ = 驅動已綁定但功能測試未納入證據，❌ = 未量測。詳見 [實測驗證矩陣](verification.md)。

| 硬體組件 | 運作狀態 | 驅動 / 解決方案 | 說明與支援度 |
| :--- | :---: | :--- | :--- |
| **指紋辨識** | ❌ **無硬體** | — | 本機無指紋硬體（Chell / Lars 無 `18d1:5002` FPMCU）— 見 [COMPATIBILITY.md](COMPATIBILITY.md)。 |
| **立體聲喇叭 & 麥克風** | 🟢 **喇叭與麥克風正常** | Intel AVS + ALSA UCM2 / PipeWire | 喇叭 (`hw:SSM4567`)、耳機 (`hw:NAU8825`)、DMIC (`hw:DMIC`) 分流正常（卡號為動態，請用 ALSA ID）。**耳機插拔自動切換未納入證據** — 見 [verification.md](verification.md)。 |
| ** Wi-Fi 5 & 藍牙 5.0** | ⚠️ **驅動已綁定** | Intel 7265 (`iwlwifi` / `btusb`) | 驅動開箱即綁定；**WPA3/吞吐量尚未量測**（見 [verification.md](verification.md)）。 |
| **觸控螢幕 & 觸控板** | ⚠️ **驅動已綁定** | `i2c_hid` / `elan_i2c` | 模組存在；**手勢/防掌觸未納入證據**（見 [verification.md](verification.md)）。 |
| **Intel UHD 顯示與硬解** | 🟢 **已驗證 (2026-08-29)** | `i915` (`psr=0 fbc=0 dc=0`) | `i915` 已綁定 `card1`、`Mesa HD 515` `direct rendering: Yes`、FIFO 近零（近 3 次啟動 0 次，9 boots 內偶發單次）、CDCLK 450MHz — 見 [verification.md](verification.md)。 |
| **鍵盤背光 & 頂排功能鍵** | 🟢 **背光已驗證 (2026-08-29)；頂排 keycode 已檢查 (2026-12-08)** | `cros_ec` + `udev hwdb` / `keyd` + `leds_cros_ec` / `ec/61-chromeos-kbd-backlight.rules` | 預設頂排由 `90-chromebook-keyboard.hwdb` 映射為 ChromeOS/多媒體動作鍵（不是 F1-F10）；選用 `keyd` 後按住 Search/Meta 再按頂排，`overloadt2` 判定為長按（Meta 層）才會產生 F1-F10 — keyd 設定僅經靜態測試（`tests/keyboard-keyd-test.sh`），未經 evtest 驗證。頂排 scancode→keycode 表已於 2026-12-08 在 Chell 以 EVIOCGKEYCODE 檢查（11/11 scancode 通過，未擷取實體按鍵）。鍵盤背光 `/sys/class/leds/chromeos::kbd_backlight` (max 100) 經 sysfs 與 GNOME `Power.Keyboard` `StepUp/Down/Toggle` 已實測，支援 `c640-ec-control kblight` — 見 [verification.md](verification.md)。 |
| **EC 電池保護與風扇控制** | 🟢 **正常運作** | ChromeOS EC LPC (`c640-ec-control` + `c640-battery-limit`, `BATTERY_LIMIT=85` 本機/預設 90%) | 85% 上限守護服務、0 mA AC 旁路、休眠喚醒鉤子、風扇靜音模式。 |
| **待機休眠** | ⚠️ **驅動已綁定** | ACPI `[s2idle] deep`（s2idle 預設，deep 可用，無硬體 S0ix） | `s2idle` 預設，`deep` 可用；上蓋週期待完整驗證 — 見 [verification.md](verification.md)。 |
| **雙 Type-C 輸出與快充** | ⚠️ **充電正常** | USB-PD + DP 1.2 Alt Mode | PD 充電正常；**Type-C 外接螢幕未驗證**（見 [verification.md](verification.md)）。 |

!!! note "最後驗證"
    完整驗證 **2026-08-29** 於 Ubuntu 26.04 LTS（kernel `7.0.0-30-generic` / `7.0.0-14` baseline、PipeWire `1.6.2`、MrChromebox `2606.1`）：`i915` 已修復（FIFO 近零、CDCLK 450MHz）、鍵盤背光 `chromeos::kbd_backlight`（max 100）經 GNOME 與 sysfs 實測、EC 守護服務。鍵盤頂排 keycode 表另於 **2026-12-08** 檢查（EVIOCGKEYCODE，11/11 scancode 通過，未擷取實體按鍵；keyd F1-F10 靜態測試 34 項通過）— 見 [verification.md](verification.md) 的重現步驟。

---

## 🚀 快速開始

### 一鍵安裝

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git ~/projects/hp-chromebook-13-g1-linux
cd ~/projects/hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

### 常用指令

| 需求 | 指令 |
| :--- | :--- |
| **完整安裝（鍵盤 + 音效 + 電源 + EC）** | `./setup.sh --all` |
| **僅安裝音訊 UCM 設定** | `./setup.sh --audio` (或 `./audio/install-audio.sh`) |
| **僅安裝頂排鍵盤映射** | `./setup.sh --keyboard` |
| **執行系統硬體綜合診斷** | `./setup.sh --check` |
| **預覽模式（不改動系統檔案）** | `./setup.sh --all --dry-run` |
| **一鍵解除安裝與復原** | `./setup.sh --uninstall` |

---

## 📚 文件地圖

<div class="grid cards" markdown>

- :material-rocket-launch: **開始使用**

    ---

    初次使用此設備？從此開始了解安裝、相容性與韌體。

    [:octicons-arrow-right-24: 快速開始](QUICKSTART.md)
    [:octicons-arrow-right-24: 硬體相容性](COMPATIBILITY.md)
    [:octicons-arrow-right-24: 韌體刷機](FIRMWARE.md)

- :material-shield-check: **驗證與協助**

    ---

    誠實的已測/未測矩陣、疑難排解與復原。

    [:octicons-arrow-right-24: 實測驗證矩陣](verification.md) — **請優先閱讀**
    [:octicons-arrow-right-24: 疑難排解（15 坑）](TROUBLESHOOTING.md)
    [:octicons-arrow-right-24: 解除安裝與還原](UNINSTALL.md)

- :material-microscope: **深度解析**

    ---

    音訊、顯示與電源的協議級剖析。

    [:octicons-arrow-right-24: AVS 音訊 (Chell)](deep-dive/intel-avs-audio.md)
    [:octicons-arrow-right-24: 顯示 CDCLK 修正](deep-dive/i915-graphics-cdclk.md)
    [:octicons-arrow-right-24: 電源與休眠](deep-dive/power-and-suspend.md)

- :material-linux: **發行版指南**

    ---

    各發行版專屬步驟與打包說明。

    [:octicons-arrow-right-24: Ubuntu / Debian](distros/ubuntu-debian.md)
    [:octicons-arrow-right-24: Fedora](distros/fedora.md)
    [:octicons-arrow-right-24: Arch Linux](distros/arch-linux.md)
    [:octicons-arrow-right-24: openSUSE](distros/opensuse.md)
    [:octicons-arrow-right-24: NixOS](distros/nixos.md)

</div>

---

## 🧩 模組亮點

### 🔊 音訊 (`audio/`)

Skylake AVS (`avs_ssm4567` / `avs_nau8825` / `avs_dmic`) 經 ALSA UCM2：

- 喇叭 PCM 0 (`avs_ssm4567`)、耳機 PCM 0 (`avs_nau8825`，插拔切換未完全驗證)、DMIC PCM 0 分流
- WirePlumber 優先權 2000/1500/500 修復 HDMI 搶佔 — 見 [AVS 音訊深度解析](deep-dive/intel-avs-audio.md)

### ⌨️ 鍵盤 (`keyboard/`)

- **方案 A（預設）**：`systemd-hwdb` 零開銷，TTY/X11/Wayland 通用；頂排為 Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音與音量鍵，本身不產生 F1-F10
- **方案 B（選用）**：`keyd` 雙模 `Search`（`overloadt2(meta, capslock, 200)` — 200 ms；短按 → CapsLock、長按 → Super/Meta）；**按住 Search/Meta 時按頂排，`overloadt2` 判定為長按（Meta 層）→ F1-F10**，單按頂排仍是原動作鍵，且僅作用於內建 Chell 鍵盤（`k:0001:0001`）— 見 [keyboard/keyd/cros.conf](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/keyd/cros.conf)

---

## 🙏 致謝

特別感謝 **[MrChromebox](https://mrchromebox.tech/) / [Chrultrabook](https://chrultrabook.com/)**、**[WeirdTreeThing](https://github.com/WeirdTreeThing)** 與 **[ChromiumOS EC Team](https://chromium.googlesource.com/chromiumos/platform/ec/)** — 見 [CREDITS](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/CREDITS.md)。

---

## 📜 授權與合規

本專案遵循 [REUSE 3.0](https://reuse.software/) 與 SPDX：

| 組件模組 | 適用路徑 | 授權條款 |
| :--- | :--- | :--- |
| 主控腳本與工具 | `setup.sh`, `scripts/`, `lib/`, `power/`, `ec/` | **MIT** |
| 音訊 WirePlumber | `audio/wireplumber/` | **MIT** |
| 鍵盤 hwdb 與文件 | `keyboard/90-*.hwdb`, `docs/` | **CC0-1.0 / MIT** |

見 [LICENSE](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/LICENSE)、[LICENSES/](https://github.com/samson1357924/hp-chromebook-13-g1-linux/tree/main/LICENSES) 與 [CREDITS](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/CREDITS.md)。
