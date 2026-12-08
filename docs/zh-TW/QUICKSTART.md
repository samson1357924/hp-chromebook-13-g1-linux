<!-- markdownlint-disable MD013 MD022 MD031 MD032 MD037 -->

[English](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/README.zh-TW.md)

# 🚀 快速上手指南 (Quick Start Guide)

本指南將在幾分鐘內引導您在 **HP Chromebook 13 G1** (Google `chell` / `lars`) 上完成所有硬體驅動配置。

---

## ⚡ 一鍵全自動安裝 (One-Liner Setup)

複製並執行以下指令，全自動安裝頂排鍵盤映射、ALSA UCM2 音效配置（AVS）：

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
| **一鍵全功能安裝** | `./setup.sh --all` |
| **僅安裝音訊 UCM 配置** | `./setup.sh --audio` 或 `./audio/install-audio.sh` |
| **僅安裝鍵盤頂排映射** | `./setup.sh --keyboard` 或 `./keyboard/install-keyboard.sh` |
| **僅安裝電源管理調校** | `./power/install-power.sh` |
| **啟用電池保護服務（預設 90%，本機 85%）** | `./ec/install-ec.sh --enable-battery-limit 85` |
| **系統硬體綜合診斷** | `./setup.sh --check` 或 `./scripts/detect-hardware.sh` |
| **預覽所有變更 (Dry-Run)** | `./setup.sh --all --dry-run` |
| **一鍵解除安裝與還原** | `./setup.sh --uninstall` |

---

## 🔊 音效即時測試

```bash
# 測試立體聲喇叭輸出
speaker-test -c 2 -t wav

# 查看當前音效設備狀態
wpctl status
```

> 正常應見 `* Built-in Speakers (SSM4567)` 與 `Internal Digital Mic (DMIC)`；若只剩 `Dummy Output`，代表 UCM PCM 索引修補未生效，請重跑 `sudo ./audio/install-audio.sh --install`。

---

## 🔋 EC 與電池保護測試

```bash
# 查看完整 EC 健康度儀表板（電池、風扇、全板溫度）
c640-ec-control status

# 設定 85% 充電上限保護（預設 90%，具備自動 AC 旁路）
c640-ec-control battery-limit 85

# 打字靜音模式（風扇 0 RPM）
c640-ec-control fan-silent
```

---

## ⌨️ 鍵盤頂排與 Search 鍵

預設 `systemd-hwdb` 會將頂排映射為 ChromeOS/多媒體動作鍵（Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音、音量），本身不產生 F1-F10。需要 F1-F10 時，安裝選用的 `keyd` 設定為 `/etc/keyd/chell.conf`，絕不覆寫 `/etc/keyd/default.conf`：先執行 `./setup.sh --keyboard`（keyd 設定綁定 hwdb 鍵名）；以 `ls -l /etc/keyd/` 與 `sudo grep -rn --include='*.conf' -e '0001' -e '^\s*\*' /etc/keyd/ 2>/dev/null || true` 預檢（逐一檢視相符項與 `include <file>` 指示；keyd 每個裝置只套用一份設定，明確 id 地位相同、由 readdir 順序決定，`keyd check` 無法偵測）；以 `sudo rm -rf /etc/keyd.bak && sudo cp -a /etc/keyd /etc/keyd.bak` 快照（會刷新先前的快照）；啟用前先解決衝突（例如 `default.conf` 匹配內建鍵盤時執行 `sudo mv /etc/keyd/default.conf /etc/keyd/default.conf.bak`，或將需要的綁定合併進 `chell.conf`）；Debian/Ubuntu 套件以 `keyd.rvaiya check keyboard/keyd/cros.conf` 驗證（服務仍名為 `keyd`），原始碼編譯（`/usr/local/bin/keyd`）或其他發行版用 `keyd check keyboard/keyd/cros.conf`（需 keyd >= 2.6；2.5.0 例如 Ubuntu 26.04 會印出用法並以 0 結束，不會驗證）；接著 `sudo install -Dm644 keyboard/keyd/cros.conf /etc/keyd/chell.conf`、`sudo systemctl enable keyd` 與 `sudo systemctl restart keyd`。以 `journalctl -b -u keyd | grep -E 'DEVICE: (match|ignoring)'` 驗證（應顯示 `match 0001:0001:... /etc/keyd/chell.conf (AT Translated Set 2 keyboard)`；若顯示其他檔案匹配，將它移出 `/etc/keyd/` 並重啟 keyd）；還原時執行 `sudo rm -f /etc/keyd/chell.conf`；若本程序曾將 `default.conf` 移開，以 `if [ -e /etc/keyd.bak/default.conf ] && [ ! -e /etc/keyd/default.conf ]; then sudo cp -a /etc/keyd.bak/default.conf /etc/keyd/default.conf; fi` 還原；再 `sudo systemctl restart keyd`（精確還原的替代方案為 `sudo rsync -a --delete /etc/keyd.bak/ /etc/keyd/`，會刪除快照後新增的檔案）（見 [UNINSTALL.md](UNINSTALL.md)）。按住 Search 時會立即作為 Meta/Super；短於 200 ms 且期間未按其他鍵的輕觸也會送出 CapsLock。Search+頂排鍵無論放開順序都會送出 F1-F10；單按頂排鍵仍保留其多媒體/動作鍵。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分；USB/藍牙外接鍵盤有不同 id，會保有自己的設定（任何宣稱 `0001:0001` 的其他 AT 鍵盤，例如 PS/2 或 uinput，也會符合）。

---

## 📖 下一步閱讀

* 遇到任何疑難雜症？請參閱 [疑難排解與避坑 FAQ (TROUBLESHOOTING.md)](TROUBLESHOOTING.md)。
* 想了解 MrChromebox 刷機與硬體寫入保護解除？請參閱 [韌體刷機與還原指南 (FIRMWARE.md)](FIRMWARE.md)。
* 特定發行版 (Fedora/Arch/NixOS)？請參閱 [發行版專屬指南 (distros/)](distros/ubuntu-debian.md)。
