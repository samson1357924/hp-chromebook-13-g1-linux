<!-- markdownlint-disable MD013 MD033 MD041 -->
[English](README.md) | **繁體中文** · 📚 [線上文件 (GitHub Pages)](https://samson1357924.github.io/hp-chromebook-13-g1-linux/zh-TW/) · [English Docs](https://samson1357924.github.io/hp-chromebook-13-g1-linux/)

# HP Chromebook 13 G1 (Google Chell) Linux — 完整硬體啟用

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![REUSE 3.0](https://img.shields.io/badge/REUSE-3.0-green.svg)](https://reuse.software/)
[![平台: Chell / Skylake-Y](https://img.shields.io/badge/平台-Chell%20(Skylake--Y)-orange.svg)](docs/zh-TW/COMPATIBILITY.md)
[![文件: Pages](https://img.shields.io/badge/文件-GitHub%20Pages-blue.svg)](https://samson1357924.github.io/hp-chromebook-13-g1-linux/zh-TW/)

> **一句話簡介** — 為 **HP Chromebook 13 G1**（主機板 `chell` / Baseboard `lars`，Intel 6th Gen Skylake-Y `m7-6Y75 / m5-6Y57 / m3-6Y30`，HD Graphics 515 `[8086:191e]`）提供完整 Linux 支援：一鍵安裝、誠實的已驗證/未驗證硬體矩陣與地雷指南。**主要語言：English（`README.md`）**；本檔為繁體中文對等版本。

---

## ✨ 專案功能

將已刷 MrChromebox UEFI `2606.1` / Coreboot 的 HP Chromebook 13 G1 變為可日常使用的 Linux 筆電：

- **顯示** — 修復 `i915` 黑屏陷阱（`CDCLK 337.5 → 450 MHz`，`FIFO underrun` 近零）`i915.enable_psr=0 fbc=0 dc=0` + `chell-cdclk-fix.service`
- **音訊** — Intel AVS（`snd_soc_avs`）三卡分流：`SSM4567` 喇叭 + `NAU8825` 耳機 + `DMIC`；安裝器就地修補發行版 UCM（PCM 索引 `,1`／`,2` → `,0` + `conf.d` fallback）+ WirePlumber `50-avs-chell.conf`
- **鍵盤** — AT 鍵盤頂排透過 `atkbd` + `systemd-hwdb` `90-chromebook-keyboard.hwdb`（預設為多媒體/動作鍵，不含 F1-F10）與選用 `keyd` `cros.conf`（按住 Search/Meta + 頂排 → F1-F10）；背光 `chromeos::kbd_backlight`（max 100）經 `61-chromeos-kbd-backlight.rules`（`cros_ec` 是鍵盤控制器/背光路徑，不是頂排）
- **電源與 EC** — TLP `99-hp-chell.conf`、`cros_ec` 電池上限 `85%`（本機）/ `90%`（預設）`c640-battery-limit.service`、風扇 `c640-ec-control`、`[s2idle] deep` 休眠
- **自動化與安全** — `setup.sh --all/--dry-run/--uninstall` 含備份/manifest、`detect-hardware.sh` / `diagnose-audio.sh` / `sysreport.sh`

> **誠實狀態** — 最近一次完整驗證 `2026-08-29`（`Ubuntu 26.04.1 / 7.0.0-30 / PipeWire 1.6.2 / Wayland`）；音訊已於 `2026-10-19`（kernel `7.0.0-38`）重新驗證。見[實測驗證](docs/zh-TW/verification.md)的 `## 已驗證（2026-10-19）`／`## 已驗證（2026-08-29）`與[相容性矩陣](docs/zh-TW/COMPATIBILITY.md)的 🟢/⚠️/⛔ 證據。

---

## 📊 硬體狀態（精簡）

> 完整矩陣：[docs/zh-TW/COMPATIBILITY.md](docs/zh-TW/COMPATIBILITY.md) · 16 列 · 最後驗證 `2026-08-29`（音訊 `2026-10-19` 重新驗證） · 見[實測驗證](docs/zh-TW/verification.md)

| 元件 | 狀態 | 驅動 / 方案 | 備註 |
| :--- | :---: | :--- | :--- |
| **顯示 / GPU** | 🟢 已驗證 | `i915` `psr=0 fbc=0 dc=0` | `3200x1800@60 361.31 MHz` CDCLK 450 MHz，FIFO 近零 — [深度解析](docs/zh-TW/deep-dive/i915-graphics-cdclk.md) |
| **喇叭 / 麥克風 / 耳機** | 🟢 正常 | `avs_ssm4567` / `avs_nau8825` / `avs_dmic` | Sink `Built-in Speakers (SSM4567)` + source `Internal Digital Mic (DMIC)`，麥克風已驗證 2026-10-19；`alsa-ucm-conf` 更新後請重跑 `audio/install-audio.sh` — [AVS 深度解析](docs/zh-TW/deep-dive/intel-avs-audio.md) |
| **鍵盤頂排 + 背光** | 🟢 / ⚠️ | `hwdb` / `keyd` + `cros_ec` | 背光已驗證；頂排表已檢查；keyd F1-F10 僅經測試套件 |
| **電源 / EC / 電池 85%** | 🟢 正常 | `cros_ec` + `c640-battery-limit` | `BATTERY_LIMIT=85` 本機，AC 旁路 |
| **休眠** | ⚠️ 驅動已綁定 | `[s2idle] deep` | `s2idle` 預設，`deep` 可用；上蓋週期待完整驗證 — [實測驗證](docs/zh-TW/verification.md) |
| **Wi-Fi 7265 AC / 藍牙** | ⚠️ 驅動已綁定 | `iwlwifi` / `btusb` | `wlp1s0` 存在、已連線 — 吞吐量測試有限 |
| **觸控板 / 相機 / 儲存** | ⚠️ 驅動已綁定 | `elan_i2c` / `uvcvideo` | 驅動已綁定，手勢未驗證 |
| **指紋辨識** | ⛔ 無硬體 | — | G1 無指紋感測器 |

---

## 🐧 系統需求

- **裝置**：HP Chromebook 13 G1（`chell`，`lars` 家族）— SKU `10467908` 已驗證
- **韌體**：MrChromebox UEFI Full ROM `2606.1`（2026-07-14）— [韌體刷機](docs/zh-TW/FIRMWARE.md)
- **核心**：`>=5.15` 建議 `>=6.5`（`7.0.0-30` 已驗證 `2026-08-29`，`7.0.0-14` 基線可用）
- **發行版**：Ubuntu 26.04 / Debian、Fedora、Arch、openSUSE、NixOS — [發行版指南](docs/zh-TW/distros/ubuntu-debian.md)
- **音訊**：PipeWire `1.6.2` + `snd_soc_avs`（無需 SOF UCM）；kernel >= 6.16 需 UCM PCM 索引修補——`alsa-ucm-conf` 更新後請重跑 `audio/install-audio.sh`

---

## 🚀 快速開始

> 首次安裝必須使用 **Ubuntu (safe graphics)** 或 GRUB `nomodeset` — 見[地雷-01](docs/zh-TW/pitfalls/01-safe-graphics-nomodeset.md)。

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git ~/projects/hp-chromebook-13-g1-linux
cd ~/projects/hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

| 需求 | 指令 |
| :--- | :--- |
| 完整安裝（鍵盤 + 音訊 + 電源 + EC + 顯示） | `./setup.sh --all` |
| 僅音訊 | `./setup.sh --audio` 或 `./audio/install-audio.sh` |
| 僅鍵盤 | `./setup.sh --keyboard` |
| 電源與 EC | `./setup.sh --power` / `./setup.sh --ec` |
| 顯示修復（移除 nomodeset） | `./setup.sh --graphics` 或 `./scripts/fix-graphics.sh` |
| 硬體檢測 | `./setup.sh --check` |
| 預覽模式 | `./setup.sh --all --dry-run` |
| 解除安裝與還原 | `./setup.sh --uninstall` |

安裝後：`aplay -l` → `AVS I2S SSM4567` / `AVS I2S NAU8825` / `AVS HDMI`（PCM device `0`）；`arecord -l` → `AVS DMIC`（PCM device `0`）；`wpctl status` → `* Built-in Speakers (SSM4567)` + `Internal Digital Mic (DMIC)`，`lsmod | grep i915` → 已載入，`cat /sys/kernel/debug/dri/1/i915_display_info | grep CDCLK` → `450000`。

> **鍵盤**：預設 `hwdb` 讓頂排維持 ChromeOS/多媒體鍵。需要 F1-F10 時，將選用的 `keyd` 設定安裝為 `/etc/keyd/chell.conf` — 絕不覆寫 `/etc/keyd/default.conf`：
>
> 1. 先執行 `./setup.sh --keyboard`（keyd 設定綁定 hwdb 鍵名）。
> 2. 安裝前檢查（唯讀）：`ls -l /etc/keyd/` 與 `sudo grep -rn --include='*.conf' -e '0001' -e '^\s*\*' /etc/keyd/ 2>/dev/null || true`；逐一檢視每個相符項，並檢查 `include <file>` 指示（可能從 `/etc/keyd` 以外的檔案載入 `[ids]`）。keyd 每個裝置只套用「一份」設定（不合併）；不同檔案中的明確 id 地位相同，由 readdir 順序決定誰生效，`keyd check` 無法偵測。
> 3. 修改任何內容前先快照整個目錄：`sudo rm -rf /etc/keyd.bak && sudo cp -a /etc/keyd /etc/keyd.bak`（會刷新／覆蓋先前的快照）。
> 4. 啟用前先明確解決衝突：若內建鍵盤被其他檔案明確匹配（例如 `default.conf` 含 `k:0001:0001`），以 `sudo mv /etc/keyd/default.conf /etc/keyd/default.conf.bak` 移開，或將仍需要的綁定合併進 `chell.conf`。
> 5. 驗證：Debian/Ubuntu 套件使用 `keyd.rvaiya check keyboard/keyd/cros.conf`（服務仍名為 `keyd`），原始碼編譯（`/usr/local/bin/keyd`）或其他發行版使用 `keyd check keyboard/keyd/cros.conf`（皆需 keyd >= 2.6）。keyd 2.5.0（Ubuntu 26.04）會印出用法並以 0 結束，但不會驗證任何內容。
> 6. 安裝並啟用：`sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf && sudo systemctl enable keyd && sudo systemctl restart keyd`。
> 7. 驗證：`journalctl -b -u keyd | grep -E 'DEVICE: (match|ignoring)'` 應顯示 `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`；若日誌顯示其他檔案匹配 `0001:0001`，將該檔案移出 `/etc/keyd/` 並 `sudo systemctl restart keyd`。
> 8. 還原：`sudo rm -f /etc/keyd/chell.conf`；若本程序曾將 `default.conf` 移開，以 `if [ -e /etc/keyd.bak/default.conf ] && [ ! -e /etc/keyd/default.conf ]; then sudo cp -a /etc/keyd.bak/default.conf /etc/keyd/default.conf; fi` 還原；再 `sudo systemctl restart keyd`（精確還原的替代方案為 `sudo rsync -a --delete /etc/keyd.bak/ /etc/keyd/`，會刪除快照後新增的檔案；見 [docs/UNINSTALL.md](docs/UNINSTALL.md)）。
>
> 按住 Search 時會立即作為 Meta/Super；短於 200 ms 且期間未按其他鍵的輕觸也會送出 CapsLock。Search+頂排鍵無論放開順序都會送出 F1-F10；單按頂排鍵仍保留其多媒體/動作鍵。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤）— 這不是 Chell 的 DMI 身分；USB/藍牙外接鍵盤有不同 id，會保有自己的設定（任何宣稱 `0001:0001` 的其他 AT 鍵盤，例如 PS/2 或 uinput，也會符合）。詳見 [keyboard/README.md](keyboard/README.md)。

---

## ⚠️ 地雷 — 安裝時黑屏（Chell + i915 + QHD+）

> **現象**：`Try or Install Ubuntu` → 黑屏但 `simpledrm`（`journalctl -k -b -6 -5:1` `FIFO underrun` 6/6 啟動），SSH 存活。**原因**：`Pixel 361.31 > CDCLK 337.5 MHz` + 2015 VBT `PC 14.34` + `PSR/FBC/DC` 衝突 — [根因精簡 → 深度解析](docs/zh-TW/deep-dive/i915-graphics-cdclk.md)。

- **暫時解**（二選一）：`Ubuntu (safe graphics)` **或** GRUB 按 `e` → 在 `quiet splash` 後加 `nomodeset` → `Ctrl+x`
- **修復**：`sudo ./scripts/fix-graphics.sh && sudo reboot`（移除 `nomodeset`、設定 `i915.enable_*=0`、安裝 `chell-cdclk-fix.service` 冷開機 fastboot 防護）。詳見[地雷-01](docs/zh-TW/pitfalls/01-safe-graphics-nomodeset.md) · [iGPU 替代方案](docs/zh-TW/pitfalls/02-igpu-install-alternatives.md) · [顯示深度解析](docs/zh-TW/deep-dive/i915-graphics-cdclk.md)。

---

## 🗂️ 倉庫結構

```text
setup.sh                # 總管 (--all/--audio/--keyboard/--power/--ec/--graphics/--check/--uninstall)
lib/{logger,distro,backup,syscheck}.sh
audio/{install-audio.sh,diagnose-audio.sh,wireplumber/50-avs-chell.conf}
keyboard/{install-keyboard.sh,90-chromebook-keyboard.hwdb,keyd/cros.conf}
power/{install-power.sh,tlp/99-hp-chell.conf,kbd-follow-idle.sh}
ec/{install-ec.sh,systemd/c640-battery-limit.service} + scripts/c640-ec-control.sh
scripts/{fix-graphics.sh,detect-hardware.sh,sysreport.sh}
docs/{QUICKSTART.md,COMPATIBILITY.md,verification.md,TROUBLESHOOTING.md,UNINSTALL.md,pitfalls/*,deep-dive/*,distros/*}
```

---

## 📚 文件導覽

| 分類 | 連結 |
| :--- | :--- |
| **開始使用** | [快速開始](docs/zh-TW/QUICKSTART.md) · [相容性](docs/zh-TW/COMPATIBILITY.md) · [韌體刷機](docs/zh-TW/FIRMWARE.md) |
| **驗證與協助** | [實測驗證矩陣](docs/zh-TW/verification.md) · [疑難排解](docs/zh-TW/TROUBLESHOOTING.md) · [解除安裝](docs/zh-TW/UNINSTALL.md) |
| **地雷** | [安全顯示 / nomodeset](docs/zh-TW/pitfalls/01-safe-graphics-nomodeset.md) · [iGPU 替代方案](docs/zh-TW/pitfalls/02-igpu-install-alternatives.md) |
| **深度解析** | [AVS 音訊](docs/zh-TW/deep-dive/intel-avs-audio.md) · [顯示 CDCLK](docs/zh-TW/deep-dive/i915-graphics-cdclk.md) · [電源與休眠](docs/zh-TW/deep-dive/power-and-suspend.md) |
| **發行版** | [Ubuntu/Debian](docs/zh-TW/distros/ubuntu-debian.md) · [Fedora](docs/zh-TW/distros/fedora.md) · [Arch](docs/zh-TW/distros/arch-linux.md) · [openSUSE](docs/zh-TW/distros/opensuse.md) · [NixOS](docs/zh-TW/distros/nixos.md) |
| **線上** | [GitHub Pages](https://samson1357924.github.io/hp-chromebook-13-g1-linux/zh-TW/) · [English](https://samson1357924.github.io/hp-chromebook-13-g1-linux/) |

---

## 🔧 疑難排解與解除安裝

- **安裝後黑屏** → [地雷-01](docs/zh-TW/pitfalls/01-safe-graphics-nomodeset.md) 或 `journalctl -k | grep -E "FIFO|Atomic"`；GRUB 臨時 `nomodeset` 可恢復
- **無聲音 / 只剩 `Dummy Output`** → `./audio/diagnose-audio.sh`；若 sink 消失，重跑 `sudo ./audio/install-audio.sh --install` — `audio/docs/root-cause.md` + `audio/docs/diagnostics.md`
- **上蓋休眠失效** → `scripts/check-s0ix.sh` + `docs/zh-TW/deep-dive/power-and-suspend.md`
- **還原** → `./setup.sh --uninstall`（manifest + backup）或 `scripts/backup-restore.sh` — [解除安裝](docs/zh-TW/UNINSTALL.md)

---

## 🤝 貢獻

見 [CONTRIBUTING.md](CONTRIBUTING.md) 的 `mkdocs serve`、`markdownlint-cli2`、`lychee`、`reuse lint` 與 PR 流程。請保持 `docs/index.md`（EN）與 `docs/zh-TW/index.md`（ZH）對稱。

---

## 🙏 致謝

感謝 [MrChromebox](https://mrchromebox.tech/) / [Chrultrabook](https://chrultrabook.com/)、[WeirdTreeThing](https://github.com/WeirdTreeThing)、[ChromiumOS EC Team](https://chromium.googlesource.com/chromiumos/platform/ec/) — 見 [CREDITS.md](CREDITS.md)。

---

## 📜 授權與合規

`REUSE 3.0` + SPDX：

| 模組 | 路徑 | 授權 |
| :--- | :--- | :--- |
| 主控與工具 | `setup.sh`、`scripts/`、`lib/`、`power/`、`ec/` | **MIT** |
| 音訊 WirePlumber | `audio/wireplumber/` | **MIT** |
| 鍵盤 hwdb 與文件 | `keyboard/90-*.hwdb`、`docs/` | **CC0-1.0 / MIT** |

見 [LICENSE](LICENSE)、[LICENSES/](LICENSES) 與 [CREDITS.md](CREDITS.md)。

---

*模板參考：[hp-pro-c640-chromebook-linux](https://github.com/samson1357924/hp-pro-c640-chromebook-linux) — 已為 Chell/Skylake-Y 調整。*
