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
| **未驗證硬體（閘門 #42）** | 具系統變更的安裝僅接受精確層級的 Chell DMI（`product_name` 為 Chell（任何廠商）；或 HP 家族廠商＋`chromebook 13 g1` product 序列（包含完整字串 `HP Chromebook 13 G1`；HP 家族包含 HP Inc 等前綴變體）；或 product 為空／泛用值時以 board Chell 判斷），否則拒絕；`--check`／`--uninstall` 仍可使用。如需刻意覆寫，請使用 `./setup.sh --all --allow-unverified` 或 `CROS_ENABLEMENT_ALLOW_UNVERIFIED=1 ./setup.sh --all`。只安裝鍵盤時，僅當 `sys_vendor`＋`product_name` 符合已出貨 hwdb 規則（Google 的 Chell／Glados／Lars／Dratini／Hatch；HP／Hewlett-Packard 的 Chell、`HP Chromebook 13 G1`、c640）才不需 opt-in——僅憑 board／family 判斷為 Lars／Glados 並不符合資格；原始 `sys_vendor`／`product_name` 的大小寫與連字號也必須符合已出貨 hwdb 規則（例如 `Lars` 而非 `lars`、`Hewlett-Packard` 須含連字號），其他拼法需 `--allow-unverified`。`CROS_DMI_DIR` 測試替身視為模擬來源，同樣需要 opt-in 才能執行真實安裝；dry-run 預覽則可免。 |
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

> 注意：`battery-limit 85` 僅為一次性設定，不會寫入 `/etc/default/c640-battery-limit`，執行中的 daemon 與重新開機後的上限都不受影響；要持久化，請寫入該檔案並重啟服務（`sudo systemctl restart c640-battery-limit`），或執行 `./ec/install-ec.sh --enable-battery-limit 85`。

---

## ⌨️ 鍵盤頂排與 Search 鍵

預設 `systemd-hwdb` 會將頂排映射為 ChromeOS/多媒體動作鍵（Back、Forward、Refresh、Fullscreen/F11、Overview/Scale、亮度、靜音、音量），本身不產生 F1-F10。需要 F1-F10 時，先執行 `./setup.sh --keyboard`（keyd 設定綁定 hwdb 鍵名），再依 [keyboard/README.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.md) 的正式流程操作（中文版：`keyboard/README.zh-TW.md`）：唯讀檢查、決策關卡（全新安裝時，`chell.conf` 已存在表示停止——不要覆寫它；既有的唯一擁有者設定只能經由暫存副本「更新既有安裝」小節更新；只有萬用字元的 `default.conf` 不衝突）、唯一快照、啟用前驗證、現行 invocation 驗證與完整還原。流程會將選用設定安裝為 `/etc/keyd/chell.conf`，不會取代 `/etc/keyd/default.conf`；遷移時會先備份該檔案，只移除 Chell 的 id 行。按住 Search 時會立即作為 Meta/Super（`overload(meta, capslock)` + `overload_tap_timeout=200`：輕觸 → CapsLock、按住 → Meta 層）；短於 200 ms 且期間未按其他鍵的輕觸也會送出 CapsLock。Search+頂排鍵無論放開順序都會送出 F1-F10；單按頂排鍵仍保留其多媒體/動作鍵。在同一 `[meta:M]` 層中，按住 Search/Meta + Backspace → `Delete`（單按 Backspace 仍為 Backspace）；左側 Alt+Backspace → `Delete` 是選用、預設註解未啟用的綁定；需取消兩行（`# [alt:A]` 與 `# backspace = delete`）的註解才會啟用 — 全新正式安裝時在 repo `cros.conf` 中取消註解，既有安裝時則在暫存的擁有者設定中取消註解（若該已安裝檔案早於註解區塊，依「更新既有安裝」小節新增／合併 `[alt:A]` 區塊；絕不直接編輯 `/etc/keyd/` 下的生效中檔案，也絕不將 repo `cros.conf` 複製覆寫既有或已客製化的設定）。它可與 Search 綁定共存（終端機刪除前一個字的取捨見 [keyboard/README.zh-TW.md](https://github.com/samson1357924/hp-chromebook-13-g1-linux/blob/main/keyboard/README.zh-TW.md)）。`k:0001:0001` 將 keyd 限定在 AT 鍵盤的 vendor/product 對（Chell 的內建鍵盤），不是 Chell 的 DMI 身分；USB/藍牙外接鍵盤有不同 id，會保有自己的設定（任何宣稱 `0001:0001` 的其他 AT 鍵盤，例如 PS/2 或 uinput，也會符合）。

---

## 📖 下一步閱讀

* 遇到任何疑難雜症？請參閱 [疑難排解與避坑 FAQ (TROUBLESHOOTING.md)](TROUBLESHOOTING.md)。
* 想了解 MrChromebox 刷機與硬體寫入保護解除？請參閱 [韌體刷機與還原指南 (FIRMWARE.md)](FIRMWARE.md)。
* 特定發行版 (Fedora/Arch/NixOS)？請參閱 [發行版專屬指南 (distros/)](distros/ubuntu-debian.md)。
