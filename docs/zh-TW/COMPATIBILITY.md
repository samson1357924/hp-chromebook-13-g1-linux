<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 MD038 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 📊 硬體相容性矩陣 (Hardware Compatibility Matrix)

**HP Chromebook 13 G1**（開發代號：**Google `chell`**，Baseboard：**`lars` family**，Intel 第 6 代 Skylake-Y）在 Linux 下的硬體組件支援狀況如下：

---

## 💻 組件狀態總覽（本機：chell / m7-6Y75 / HD 515）

| 硬體組件 | 晶片型號 / 規格 | Linux 核心驅動 | 支援狀態 | 備註 / 解決方案 |
| :--- | :--- | :--- | :---: | :--- |
| **處理器** | Intel Core m7-6Y75（另有 m3-6Y30/m5-6Y57）Skylake-Y 4.5W | `intel_pstate` | 🟢 **正常** | 4 threads, 1.2-3.1GHz, `lscpu` 已驗證 |
| **GPU / 顯示** | Intel HD Graphics 515 (GT2, 24EU) [8086:191e] | `i915` | 🟢 **正常 (2026-08-29)** | `i915` 綁定 `card1`，`Mesa HD 515` `direct rendering: Yes`，`3200x1800@60 361.31MHz` CDCLK 450MHz FIFO 近零，`i915.enable_psr=0 fbc=0 dc=0`（經 `scripts/fix-graphics.sh`；近 3 次啟動 0 次，9 boots 內偶發單次不再連發）。DRM 物理 3200x1800，`xrandr` 3840x2160 為 XWayland 縮放。 |
| **鍵盤背光** | ChromeOS EC `chromeos::kbd_backlight` max 100 | `cros_kbd_led_backlight` / `leds_cros_ec` + `61-chromeos-kbd-backlight.rules` | 🟢 **正常 (2026-08-29)** | `/sys/class/leds/chromeos::kbd_backlight` + GNOME `Power.Keyboard` `StepUp/Down/Toggle`（+5/級）+ `c640-ec-control kblight [PCT]` + `systemd-backlight` 已驗證；uaccess/plugdev 已部署。 |
| **立體聲喇叭** | SSM4567 I2S Amp (AVS) | `avs_ssm4567` | 🟢 **正常** | `hw:SSM4567,0`；PipeWire sink `Built-in Speakers (SSM4567)` 已驗證 2026-10-19（僅涵蓋 PCM 索引修正與麥克風／喇叭輸出；kernel >= 6.16 需經 `audio/install-audio.sh` 修補 UCM `,1`→`,0` PCM 索引；頂層 `Hewlett_Packard-Chell-1.0.conf` 中 SSM4567 BootSequence Master `255`→`191` 修補 #90 目前僅有 hermetic 測試、尚待實機驗證，且與 kernel／編號模式無關——舊編號 + 原廠 `,1`／`,2` 保留 PCM 索引並修補增益，舊編號 + `,0` 於 PCM 步驟中止；`alsa-ucm-conf` 更新後請重跑） |
| **3.5mm 耳機孔** | Nuvoton NAU8825 (I2C) | `avs_nau8825` | 🟢 **正常** | `hw:NAU8825,0`，耳機播放+錄音正常（插拔自動切換未納入證據） |
| **內建數位麥克風** | Digital Mic | `avs_dmic` | 🟢 **正常** | `hw:DMIC,0`；擷取已驗證 2026-10-19（`pw-record` 峰值 ≈ -15 dB、人聲；隨環境而異）；kernel >= 6.16 需 UCM `,2`→`,0` PCM 索引修正 |
| **Wi-Fi** | Intel 7265 AC [8086:095a] | `iwlwifi` | ⚠️ **驅動已綁定** | `wlp1s0` 存在、已連線 — 吞吐量測試有限 |
| **藍牙** | Intel 7265 BT `8087:0a2a` | `btusb` | ⚠️ **驅動已綁定** | 藍牙裝置存在 — 測試有限 |
| **觸控板** | ELAN0000:00 I2C | `elan_i2c` / `i2c_hid` | ⚠️ **驅動已綁定** | `ELAN0000:00` + `Synopsys DesignWare` I2C 正常，手勢未驗證 |
| **視訊鏡頭** | Quanta HP Truevision HD `0408:5060` | `uvcvideo` | 🟢 **存在** | `PipeWire` v4l2 節點 41/48 存在 |
| **儲存** | eMMC 32GB + HFS256G39 via JMS567 USB | `sdhci` / `xhci` | 🟢 **正常** | SD `9d2b`, 外接 238GB 正常 |
| **鍵盤頂排** | AT 鍵盤頂排 | `atkbd` + `hwdb`/`keyd`（背光：`cros_ec` / `leds_cros_ec`） | 🟢 / ⚠️ **hwdb 表已檢查；keyd 僅經測試套件** | 預設頂排映射來自 `90-chromebook-keyboard.hwdb`（ChromeOS/多媒體動作鍵，不含 F1-F10）。2026-12-08 於 Chell 的 EVIOCGKEYCODE 表檢查通過 10/10 fixture 列（未擷取實體按鍵；依賴 hwdb 的列 `0x91`/`0x92`/`0xee`/`0xef`，`0xdb` 為 kernel `atkbd` 預設）。選用 `keyd` 後，按住 Search/Meta 期間會立即作為 Meta/Super（經 `overload(meta, capslock)` + `overload_tap_timeout=200`），Search+頂排無論放開順序都會產生 F1-F10；短於 200 ms 且按住 Search 期間未按其他鍵的輕觸才送出 CapsLock（≥200 ms 或期間按過其他鍵則不會），單按頂排鍵仍保留其多媒體/動作鍵；在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace 會產生 `Delete`（單按 Backspace 仍為 Backspace）；選用的左側 Alt+Backspace → `Delete` 是預設註解未啟用的 `[alt:A]` 區塊（取消兩行 `# [alt:A]` 與 `# backspace = delete` 的註解即可啟用），可與 Search 綁定共存 — 啟用後會在內建鍵盤上取代終端機刪除前一個字的左側 Alt+Backspace，見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分：USB/藍牙外接鍵盤會保有自己的設定，任何宣稱 `0001:0001` 的其他 AT 鍵盤（PS/2、uinput 等）也會符合。keyd F1-F10/Delete 僅經測試套件驗證（`tests/keyboard-keyd-test.sh`，230 項檢查，加上 `tests/keyd/` 中 keyd v2.6.0 `test-io` 行為測試套件 — test-io 涵蓋 F1-F10 層與 Delete 和弦（`search-backspace-delete`、`search-backspace-delete-fast`、`search-backspace-delete-search-released-first`、`search-backspace-delete-no-stuck-modifier`、`backspace-alone`、`alt-backspace-passthrough`（預設未啟用的穿透證明）；預設 test-io fixture 20 項通過（v2.6.0 於 CI；v2.5.0 已於本機驗證，2026-12-09）+ 單獨標示的 5 項啟用左側 Alt 暫存設定 suite（`tests/keyd-alt-enabled/`，另加 2 項共存重跑，不併入該 20 項））；Delete 另外經靜態測試，不主張 Delete 經 `evtest` 擷取、實體按鍵或即時 daemon 驗證），未經硬體/daemon 驗證。`cros_ec`/`leds_cros_ec` 是背光路徑，不是頂排。 |
| **螢幕背光** | `intel_backlight` max 187 | `i915` | 🟢 **存在** | `/sys/class/backlight/intel_backlight` 經 `i915` eDP-1 |
| **EC / PD** | ChromeOS EC LPC + PD | `cros_ec` / `cros_pd` | 🟢 **存在** | `/dev/cros_ec` + `/dev/cros_pd` 正常 |
| **待機休眠** | `[s2idle] deep`（s2idle 預設，deep 可用） | `s2idle` | ⚠️ **驅動已綁定** | `s2idle` 預設，`deep` 可用 — 上蓋週期待完整驗證（見[實測驗證](verification.md)） |
| **指紋辨識** | — | — | ⛔ **無硬體** | G1 無指紋感測器 |

---

## 🐧 核心與發行版需求

* **核心**：`>=5.15` 建議 `>=6.5`（Ubuntu 26.04 `7.0.0-30` 已驗證 2026-08-29，`7.0.0-14` baseline 正常；i915 經 `psr=0 fbc=0 dc=0` 修正）
* **音訊**：PipeWire 1.6.2 + AVS 驅動（`snd_soc_avs`）；無需 SOF UCM（與 c640 不同）。kernel >= 6.16 需 UCM PCM 索引修補；SSM4567 BootSequence `255`→`191` 修補與 kernel／編號模式無關（舊編號 + 原廠 `,1`／`,2` 保留 PCM 索引並修補增益；舊編號 + `,0` 於 PCM 步驟中止）（`audio/install-audio.sh`），`alsa-ucm-conf` 更新後請重跑
* **已測試**：Ubuntu 26.04.1 LTS, kernel 7.0.0-30-generic（Wayland，`i915` + `kbd_backlight` 已驗證 2026-08-29），15Gi RAM
* **復原映像**：`chell`（透過 `chromeos-recovery` 工具）
