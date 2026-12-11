<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🚀 快速上手指南 (Quick Start Guide)

本指南將在幾分鐘內引導您在 **HP Chromebook 13 G1**（Google `chell`，baseboard `lars` family，Skylake-Y）上啟用 Linux。

---

> **第一個避坑要點**：Ubuntu 安裝程式只會透過 **Ubuntu (safe graphics)**，
> 或在 GRUB 按 `e` 並在 `linux` 行尾加上 `nomodeset`，進入 live／安裝介面。
> 詳見 [PITFALL-01: nomodeset for installer](pitfalls/01-safe-graphics-nomodeset.md)。

## ⚡ 一鍵全自動安裝 (One-Liner Setup)

複製並執行以下指令，全自動安裝鍵盤頂排映射、ALSA UCM2 音效配置（AVS）、電源與 EC 調校及圖形修正：

```bash
git clone https://github.com/samson1357924/hp-chromebook-13-g1-linux.git ~/projects/hp-chromebook-13-g1-linux
cd ~/projects/hp-chromebook-13-g1-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 🧭 常用指令一覽

| 目的 | 指令 |
| :--- | :--- |
| **一鍵全功能安裝（鍵盤＋音訊＋電源＋EC＋圖形修正）** | `./setup.sh --all` |
| **音訊診斷（AVS SSM4567/NAU8825）** | `./setup.sh --audio` 或 `./audio/install-audio.sh` |
| **僅安裝鍵盤頂排映射** | `./setup.sh --keyboard` 或 `./keyboard/install-keyboard.sh` |
| **僅安裝電源管理調校** | `./setup.sh --power` |
| **僅安裝 EC 工具** | `./setup.sh --ec` |
| **啟用電池保護服務（預設 90%；範例 85%）** | `./ec/install-ec.sh --enable-battery-limit 85` |
| **圖形修正（移除 nomodeset）** | `./setup.sh --graphics` 或 `./scripts/fix-graphics.sh` |
| **系統硬體綜合診斷** | `./setup.sh --check` 或 `./scripts/detect-hardware.sh` |
| **預覽所有變更 (Dry-Run)** | `./setup.sh --all --dry-run` |
| **一鍵解除安裝與還原** | `./setup.sh --uninstall` |

---

## 📝 安裝後事項

1. **圖形**：若經由安全圖形模式安裝，請執行 `./scripts/fix-graphics.sh` 後
   `sudo reboot`，以啟用 `i915` 加速（驗證：`lsmod | grep i915`）。
2. **音效**：`aplay -l` 應顯示 `AVS I2S SSM4567`／`AVS I2S NAU8825`／`AVS HDMI`
   （PCM device `0`），`arecord -l` 應顯示 `AVS DMIC`（PCM device `0`）；
   `wpctl status` 應列出 `* Built-in Speakers (SSM4567)` 與
   `Internal Digital Mic (DMIC)`——只剩 `Dummy Output` 表示 UCM PCM 索引修補缺失
   （請執行 `sudo ./audio/install-audio.sh --install`）。快速試聽：
   `speaker-test -D plughw:SSM4567,0 -c2 -l1`。
3. **EC 與電池**：執行 `./setup.sh --all`（或 `./setup.sh --ec`）後，EC 工具會安裝為
   `c640-ec-control`。`c640-ec-control status` 顯示電池、風扇與溫度儀表板；
   `c640-ec-control battery-limit 85` 一次性套用 85% 充電上限（20–95，預設 90）；
   `c640-ec-control fan-silent` 將風扇設為 0 RPM 靜音打字。若要跨重開機／休眠的
   持久保護，請改為啟用服務：`./ec/install-ec.sh --enable-battery-limit 85`
   （不帶參數預設 90）。
4. **鍵盤**：預設 `systemd-hwdb` 會將頂排映射為 ChromeOS/多媒體動作鍵（Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音、音量），本身不產生 F1-F10。需要 F1-F10 時，先執行 `./setup.sh --keyboard`（keyd 設定綁定 hwdb 鍵名），再依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 的正式流程操作（中文版：`keyboard/README.zh-TW.md`）：唯讀檢查、決策關卡（全新安裝時，`chell.conf` 已存在表示停止——不要覆寫它；既有的唯一擁有者設定只能經由暫存副本「更新既有安裝」小節更新；只有萬用字元的 `default.conf` 不衝突）、唯一快照、啟用前驗證、現行 invocation 驗證與完整還原。流程會將選用設定安裝為 `/etc/keyd/chell.conf`，不會取代 `/etc/keyd/default.conf`；遷移時會先備份該檔案，只移除 Chell 的 id 行。按住 Search 時會立即作為 Meta/Super（`overload(meta, capslock)` + `overload_tap_timeout=200`：輕觸 → CapsLock、按住 → Meta 層）；短於 200 ms 且期間未按其他鍵的輕觸也會送出 CapsLock。Search+頂排鍵無論放開順序都會送出 F1-F10；單按頂排鍵仍保留其多媒體/動作鍵。在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（單按 Backspace 仍為 Backspace）；左側 Alt+Backspace → `Delete` 是選用、預設註解未啟用的綁定；需取消兩行（`# [alt:A]` 與 `# backspace = delete`）的註解才會啟用 — 全新正式安裝時在 repo `cros.conf` 中取消註解，既有安裝時則在暫存的擁有者設定中取消註解（若該已安裝檔案早於註解區塊，依「更新既有安裝」小節新增／合併 `[alt:A]` 區塊；絕不直接編輯 `/etc/keyd/` 下的生效中檔案，也絕不將 repo `cros.conf` 複製覆寫既有或已客製化的設定）。它可與 Search 綁定共存（終端機刪除前一個字的取捨見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分；USB/藍牙外接鍵盤有不同 id，會保有自己的設定（任何宣稱 `0001:0001` 的其他 AT 鍵盤，例如 PS/2 或 uinput，也會符合）。

---

## 📖 下一步閱讀

* 遇到任何疑難雜症？請參閱 [疑難排解與避坑 FAQ (TROUBLESHOOTING.md)](TROUBLESHOOTING.md)。
* 想了解 MrChromebox 刷機與硬體寫入保護解除？請參閱 [韌體刷機與還原指南 (FIRMWARE.md)](FIRMWARE.md)。
* 特定發行版專屬指南？請參閱 [Ubuntu/Debian](distros/ubuntu-debian.md)、
  [Fedora](distros/fedora.md)、[Arch](distros/arch-linux.md)、
  [NixOS](distros/nixos.md)、[openSUSE](distros/opensuse.md)。
