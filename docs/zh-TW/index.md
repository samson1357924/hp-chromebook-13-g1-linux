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
| **鍵盤背光 & 頂排功能鍵** | 🟢 / ⚠️ **背光已驗證；頂排表已檢查；keyd 僅經測試套件** | `cros_ec` + `udev hwdb` / `keyd` + `leds_cros_ec` / `ec/61-chromeos-kbd-backlight.rules` | 預設頂排由 `90-chromebook-keyboard.hwdb` 映射為 ChromeOS/多媒體動作鍵（不是 F1-F10）；選用 `keyd` 後，按住 Search/Meta 期間會立即作為 Meta/Super，Search+頂排無論放開順序都會產生 F1-F10；短於 200 ms 且按住 Search 期間未按其他鍵的輕觸才送出 CapsLock（≥200 ms 或期間按過其他鍵則不會），單按頂排鍵仍保留其多媒體/動作鍵；在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace 會產生 `Delete`（單按 Backspace 仍為 Backspace），左側 Alt+Backspace → `Delete` 則是選用、預設註解未啟用的 `[alt:A]` 區塊（取消兩行 `# [alt:A]` 與 `# backspace = delete` 的註解即可啟用；可與 Search 綁定共存）— 見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分：USB/藍牙外接鍵盤會保有自己的設定，任何宣稱 `0001:0001` 的其他 AT 鍵盤（PS/2、uinput 等）也會符合。keyd F1-F10/Delete 僅經測試套件驗證（`tests/keyboard-keyd-test.sh`，230 項檢查，加上 `tests/keyd/` 中 keyd v2.6.0 `test-io` 行為測試套件 — test-io 涵蓋 F1-F10 層與 Delete 和弦（`search-backspace-delete`、`search-backspace-delete-fast`、`search-backspace-delete-search-released-first`、`search-backspace-delete-no-stuck-modifier`、`backspace-alone`、`alt-backspace-passthrough`（預設未啟用的穿透證明）；預設 test-io fixture 20 項通過（v2.6.0 於 CI；v2.5.0 已於本機驗證，2026-12-09）+ 單獨標示的 5 項啟用左側 Alt 暫存設定 suite（`tests/keyd-alt-enabled/`，另加 2 項共存重跑，不併入該 20 項））；Delete 另外經靜態測試，不主張 Delete 經 `evtest` 擷取、實體按鍵或即時 daemon 驗證），未經 keyd daemon 或實體按鍵驗證。頂排 scancode→keycode 表已於 2026-12-08 在 Chell 以 EVIOCGKEYCODE 檢查（10/10 fixture 列通過，未擷取實體按鍵；依賴 hwdb 的列為 `0x91`/`0x92`/`0xee`/`0xef`，`0xdb` 則為 kernel `atkbd` 預設）。鍵盤背光 `/sys/class/leds/chromeos::kbd_backlight` (max 100) 經 sysfs 與 GNOME `Power.Keyboard` `StepUp/Down/Toggle` 已實測，支援 `c640-ec-control kblight` — 見 [verification.md](verification.md)。 |
| **EC 電池保護與風扇控制** | 🟢 **正常運作** | ChromeOS EC LPC (`c640-ec-control` + `c640-battery-limit`, `BATTERY_LIMIT=85` 本機/預設 90%) | 85% 上限守護服務、0 mA AC 旁路、休眠喚醒鉤子、風扇靜音模式。 |
| **待機休眠** | ⚠️ **驅動已綁定** | ACPI `[s2idle] deep`（s2idle 預設，deep 可用，無硬體 S0ix） | `s2idle` 預設，`deep` 可用；上蓋週期待完整驗證 — 見 [verification.md](verification.md)。 |
| **雙 Type-C 輸出與快充** | ⚠️ **充電正常** | USB-PD + DP 1.2 Alt Mode | PD 充電正常；**Type-C 外接螢幕未驗證**（見 [verification.md](verification.md)）。 |

!!! note "最後驗證"
    完整驗證 **2026-08-29** 於 Ubuntu 26.04 LTS（kernel `7.0.0-30-generic` / `7.0.0-14` baseline、PipeWire `1.6.2`、MrChromebox `2606.1`）：`i915` 已修復（FIFO 近零、CDCLK 450MHz）、鍵盤背光 `chromeos::kbd_backlight`（max 100）經 GNOME 與 sysfs 實測、EC 守護服務。鍵盤頂排 keycode 表另於 **2026-12-08** 檢查（EVIOCGKEYCODE，10/10 fixture 列通過，未擷取實體按鍵；依賴 hwdb 的列 `0x91`/`0x92`/`0xee`/`0xef`，`0xdb` 為 kernel 預設；keyd F1-F10/Delete 僅經測試套件（test-io 涵蓋 F1-F10 層與 Delete 和弦 — `search-backspace-delete`、`search-backspace-delete-fast`、`search-backspace-delete-search-released-first`、`search-backspace-delete-no-stuck-modifier`、`backspace-alone`、`alt-backspace-passthrough`（預設未啟用的穿透證明）；預設 test-io fixture 20 項通過（v2.6.0 於 CI；v2.5.0 已於本機驗證，2026-12-09）+ 單獨標示的 5 項啟用左側 Alt 暫存設定 suite（`tests/keyd-alt-enabled/`，另加 2 項共存重跑，不併入該 20 項）；Delete 另外經靜態測試，230 項檢查；不主張 Delete 經 `evtest` 擷取、實體按鍵或即時 daemon 驗證）— 見 [verification.md](verification.md) 的重現步驟。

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
- **方案 B（選用）**：`keyd` 讓 Search 在按住期間立即作為 Meta/Super（`overload(meta, capslock)` + `overload_tap_timeout=200`）；短於 200 ms 且按住 Search 期間未按其他鍵的輕觸才送出 CapsLock（≥200 ms 或期間按過其他鍵則不會），Search+頂排無論放開順序都會產生 F1-F10，單按頂排鍵則保留其多媒體/動作鍵。在同一 Meta 層中，按住 Search/Meta + Backspace 也會產生 `Delete`（單按 Backspace 仍為 Backspace）；左側 Alt+Backspace → `Delete` 是選用且預設註解未啟用的 `[alt:A]` 區塊（取消兩行 `# [alt:A]` 與 `# backspace = delete` 的註解即可啟用；可與 Search 綁定共存；右側 Alt／AltGr（`rightalt`／`altgr` 層）維持不變，未啟用；啟用後會在內建鍵盤上取代終端機刪除前一個字的左側 Alt+Backspace）— 見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分：USB/藍牙外接鍵盤會保有自己的設定，任何宣稱 `0001:0001` 的其他 AT 鍵盤（PS/2、uinput 等）也會符合。keyd F1-F10/Delete 僅經測試套件驗證（`tests/keyboard-keyd-test.sh`，230 項檢查，加上 `tests/keyd/` 中 keyd v2.6.0 `test-io` 行為測試 fixture — test-io 涵蓋 F1-F10 層與 Delete 和弦（`search-backspace-delete`、`search-backspace-delete-fast`、`search-backspace-delete-search-released-first`、`search-backspace-delete-no-stuck-modifier`、`backspace-alone`、`alt-backspace-passthrough`（預設未啟用的穿透證明）；預設 test-io fixture 20 項通過（v2.6.0 於 CI；v2.5.0 已於本機驗證，2026-12-09）+ 單獨標示的 5 項啟用左側 Alt 暫存設定 suite（`tests/keyd-alt-enabled/`，另加 2 項共存重跑，不併入該 20 項））；Delete 另外經靜態測試，不主張 Delete 經 `evtest` 擷取、實體按鍵或即時 daemon 驗證）— 見 [keyboard/keyd/cros.conf](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/keyd/cros.conf)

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
